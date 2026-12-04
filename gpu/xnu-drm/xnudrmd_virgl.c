// SPDX-License-Identifier: GPL-2.0-only
/*
 * Backend for a render node that is not virtio-gpu: the clients' virtio-gpu ioctls are served by libvirglrenderer
 * (Venus on the host's Vulkan driver). A client is a context, a GEM handle a resource id, an out fence a context fence.
 * Needs virglrenderer 1.2+ with -Dvenus=true and its virgl_render_server.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>
#include <drm/drm.h>
#include <drm/virtgpu_drm.h>
#include <virglrenderer.h>
#include "xnudrm_proto.h"
#include "xnudrmd.h"

#define CAPSET_VENUS 4	/* VIRTGPU_DRM_CAPSET_VENUS; older kernel headers do not name it */
#define VG_CLIENTS 256
#define VG_RES 65536
#define VG_FENCES 65536
#define XNUDRM_PA_ATTR_MASK 3ULL
#define XNUDRM_PA_ATTR_WC 1ULL
#define XNUDRM_PA_ATTR_DEV 2ULL

/*
 * libvirglrenderer is not internally thread-safe: vg_mu serializes all virgl_renderer_* calls as well as
 * clients[], res[], and fences[] mutations. Slow operations (fence_wait ppoll/sleep/spin, xnudrmd_pin,
 * xnudrmd_unpin, xnudrmd_ranges) release vg_mu so other clients (such as WindowServer) are never blocked.
 */
static pthread_mutex_t vg_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t vg_cond;
static int vg_cond_monotonic;
static int probe_dmabuf;
static uint32_t probe_dmabuf_count;
static int coherent_uma_dmabuf;
static uint8_t *venus_capset_v0;
static uint32_t venus_capset_v0_size;
static uint64_t vg_slow_ms = 500;
static struct vg_client {
	uint8_t state;		/* 0 free, 1 open, 2 with a context (its id is the client's), 3 closing */
	int poll_fd;		/* virgl_renderer_context_get_poll_fd(c), or -1 if unavailable */
	int polling;		/* 1 while a leader worker is inside ppoll(poll_fd) */
	int poll_refs;		/* active waiters using poll_fd; drop_client waits for 0 before context_destroy */
	uint32_t res_head;	/* intrusive doubly-linked list of client's resources (0 = empty) */
	uint32_t fence_head;	/* intrusive doubly-linked list of client's fences (0 = empty) */
} clients[VG_CLIENTS];
static struct res {
	uint32_t client;
	uint32_t blob_mem;
	uint64_t size;
	void *va;
	uint64_t maplen;
	int pinned;
	int mapping;
	int map_refs;
	int unpinning;
	int closing;
	uint32_t prev, next;
} res[VG_RES];
static uint32_t res_free_head, res_next_virgin = 1;
/*
 * A client names a fence by its slot. The renderer's id is the slot and a serial number: a fence closed before it
 * signalled must not signal the slot's next one.
 */
static struct fence {
	uint32_t client;
	uint8_t state;		/* 0 free, 1 pending, 2 signalled */
	uint64_t serial;
	uint32_t prev, next;
} fences[VG_FENCES];
static uint32_t fence_free_head, fence_next_virgin = 1;
static uint64_t fence_serial;
#define FENCE_ID(slot, serial) (((serial) << 16) | (slot))

static uint32_t res_alloc_slot(void)
{
	if (res_free_head) {
		uint32_t id = res_free_head;
		res_free_head = res[id].next;
		res[id].next = 0;
		return id;
	}
	return res_next_virgin < VG_RES ? res_next_virgin++ : 0;
}

static void res_link(uint32_t c, uint32_t id)
{
	uint32_t head = clients[c].res_head;
	res[id].prev = 0;
	res[id].next = head;
	if (head) res[head].prev = id;
	clients[c].res_head = id;
}

static void res_unlink_and_free_slot(uint32_t id)
{
	uint32_t c = res[id].client;
	uint32_t p = res[id].prev, n = res[id].next;
	if (p) res[p].next = n;
	else if (c < VG_CLIENTS) clients[c].res_head = n;
	if (n) res[n].prev = p;
	res[id] = (struct res){ .next = res_free_head };
	res_free_head = id;
}

static uint32_t fence_alloc_slot(void)
{
	if (fence_free_head) {
		uint32_t id = fence_free_head;
		fence_free_head = fences[id].next;
		fences[id].next = 0;
		return id;
	}
	return fence_next_virgin < VG_FENCES ? fence_next_virgin++ : 0;
}

static void fence_link(uint32_t c, uint32_t id)
{
	uint32_t head = clients[c].fence_head;
	fences[id].prev = 0;
	fences[id].next = head;
	if (head) fences[head].prev = id;
	clients[c].fence_head = id;
}

static void fence_unlink_and_free_slot(uint32_t id)
{
	uint32_t c = fences[id].client;
	uint32_t p = fences[id].prev, n = fences[id].next;
	if (p) fences[p].next = n;
	else if (c < VG_CLIENTS) clients[c].fence_head = n;
	if (n) fences[n].prev = p;
	fences[id] = (struct fence){ .next = fence_free_head };
	fence_free_head = id;
}

static int vgerr(int r) { return r < 0 ? r : r > 0 ? -r : 0; }

static void write_context_fence(void *cookie, uint32_t ctx, uint32_t ring, uint64_t id)
{
	struct fence *f = &fences[id & (VG_FENCES - 1)];

	if (f->state == 1 && f->client == ctx && FENCE_ID(id & (VG_FENCES - 1), f->serial) == id)
		f->state = 2;
}
static void write_fence(void *cookie, uint32_t fence) { }

static struct virgl_renderer_callbacks cbs = {
	.version = 3,
	.write_fence = write_fence,
	.write_context_fence = write_context_fence,
};

static int parse_nice_env(const char *name, int fallback)
{
	const char *v = name ? getenv(name) : NULL;
	char *end = NULL;
	long n;

	if (!v || !*v)
		return fallback;
	errno = 0;
	n = strtol(v, &end, 10);
	if (errno || !end || *end != '\0')
		return fallback;
	if (n < -20) return -20;
	if (n > 19) return 19;
	return (int)n;
}

static uint64_t parse_u64_env(const char *name, uint64_t fallback)
{
	const char *v = name ? getenv(name) : NULL;
	char *end = NULL;
	unsigned long long n;

	if (!v || !*v || *v == '-')
		return fallback;
	errno = 0;
	n = strtoull(v, &end, 10);
	if (errno || !end || *end != '\0')
		return fallback;
	return (uint64_t)n;
}

static int detect_coherent_uma_dmabuf(void)
{
	const char *env = getenv("XNUDRMD_COHERENT_UMA");
	const char *compat_path;
	FILE *f;
	char buf[1024];
	size_t n, pos = 0;

	if (env && *env && strcmp(env, "auto") != 0) {
		if (strcmp(env, "0") == 0)
			return 0;
		if (strcmp(env, "1") == 0)
			return 1;
	}
	compat_path = getenv("XNUDRMD_DT_COMPAT_FILE");
	if (!compat_path || !*compat_path)
		compat_path = "/proc/device-tree/compatible";
	f = fopen(compat_path, "rb");
	if (!f)
		return 0;
	n = fread(buf, 1, sizeof(buf) - 1, f);
	fclose(f);
	buf[n] = '\0';
	while (pos < n) {
		const char *entry = buf + pos;
		size_t elen = strlen(entry);
		if (strcmp(entry, "nvidia,tegra264") == 0)
			return 1;
		pos += elen + 1;
	}
	return 0;
}

int vg_init(void)
{
	const rlim_t want = VG_RES + 3 * VG_CLIENTS + 64;
	struct rlimit rl;
	const char *pd = getenv("XNUDRMD_PROBE_DMABUF");
	uint32_t ver = 0, size = 0;
	pthread_condattr_t cattr;
	int restore_nice = 0, orig_nice = 0;
	int r;

	pthread_condattr_init(&cattr);
	if (pthread_condattr_setclock(&cattr, CLOCK_MONOTONIC) == 0)
		vg_cond_monotonic = 1;
	pthread_cond_init(&vg_cond, &cattr);
	pthread_condattr_destroy(&cattr);

	probe_dmabuf = (pd && pd[0] && strcmp(pd, "0") != 0);
	probe_dmabuf_count = 0;
	coherent_uma_dmabuf = detect_coherent_uma_dmabuf();
	if (coherent_uma_dmabuf)
		fprintf(stderr, "xnudrmd: coherent UMA dmabuf WC->WB promotion enabled\n");
	vg_slow_ms = parse_u64_env("XNUDRMD_SLOW_MS", 500);
	/*
	 * Every resource is a descriptor here (its memory's) and every client three (with THREAD_SYNC's poll fd),
	 * and a service starts with 1024 of them. Before the render server starts: its processes get the same, and
	 * there a Vulkan driver takes what it takes for each allocation (lavapipe: three descriptors).
	 */
	if (!getrlimit(RLIMIT_NOFILE, &rl) && rl.rlim_cur < want) {
		rl.rlim_cur = rl.rlim_max < want ? rl.rlim_max : want;
		setrlimit(RLIMIT_NOFILE, &rl);
	}
	/*
	 * virgl_renderer_init() forks virgl_render_server synchronously, which in turn forks per-context
	 * Vulkan workers. Set render-server nice before init so shader/pipeline compilation never starves
	 * xnudrmd's hostcall dispatch or Xorg/Selkies display encoding, then boost xnudrmd itself.
	 */
	if (geteuid() == 0) {
		errno = 0;
		orig_nice = getpriority(PRIO_PROCESS, 0);
		if (errno == 0)
			restore_nice = 1;
		int rs_nice = parse_nice_env("XNUDRMD_RENDER_SERVER_NICE", 0);
		if (setpriority(PRIO_PROCESS, 0, rs_nice) != 0 && verbose)
			fprintf(stderr, "xnudrmd: setpriority(render_server=%d): %s\n", rs_nice, strerror(errno));
	}
	r = virgl_renderer_init(&cbs,
	    VIRGL_RENDERER_VENUS | VIRGL_RENDERER_RENDER_SERVER | VIRGL_RENDERER_NO_VIRGL | VIRGL_RENDERER_THREAD_SYNC,
	    &cbs);
	if (geteuid() == 0) {
		int drm_nice = parse_nice_env("XNUDRMD_NICE", -2);
		if (setpriority(PRIO_PROCESS, 0, drm_nice) != 0) {
			if (verbose)
				fprintf(stderr, "xnudrmd: setpriority(xnudrmd=%d): %s\n", drm_nice, strerror(errno));
			if (restore_nice)
				(void)setpriority(PRIO_PROCESS, 0, orig_nice);
		}
	}
	if (r) { fprintf(stderr, "xnudrmd: virgl_renderer_init: %d\n", r); return -1; }
	virgl_renderer_get_cap_set(CAPSET_VENUS, &ver, &size);
	if (!size) { fprintf(stderr, "xnudrmd: virglrenderer has no Venus capset\n"); return -1; }
	free(venus_capset_v0);
	venus_capset_v0 = calloc(1, size);
	if (!venus_capset_v0) {
		venus_capset_v0_size = 0;
		fprintf(stderr, "xnudrmd: failed to allocate Venus capset cache (%u bytes)\n", size);
		return -1;
	}
	virgl_renderer_fill_caps(CAPSET_VENUS, 0, venus_capset_v0);
	venus_capset_v0_size = size;
	return 0;
}

static void res_free(uint32_t id)
{
	if (!res[id].client)
		return;
	res[id].closing = 1;
	while (res[id].mapping || res[id].map_refs > 0 || res[id].unpinning)
		pthread_cond_wait(&vg_cond, &vg_mu);
	if (!res[id].client)
		return;
	if (verbose) fprintf(stderr, "gem close: resource %u of client %u, %llu bytes%s\n", id, res[id].client,
	    (unsigned long long)res[id].size, res[id].va ? ", mapped" : "");
	if (res[id].pinned) {
		void *va = res[id].va;
		res[id].pinned = 0;
		res[id].unpinning = 1;
		pthread_mutex_unlock(&vg_mu);
		xnudrmd_unpin(va);
		pthread_mutex_lock(&vg_mu);
		res[id].unpinning = 0;
		pthread_cond_broadcast(&vg_cond);
	}
	if (res[id].va) virgl_renderer_resource_unmap(id);
	if (clients[res[id].client].state == 2) virgl_renderer_ctx_detach_resource(res[id].client, id);
	virgl_renderer_resource_unref(id);
	res_unlink_and_free_slot(id);
}

/* Context first, then its resources: detaching a ring's buffer from a live context is fatal to the renderer. */
static void drop_client(uint32_t c)
{
	int had_ctx = (clients[c].state == 2);
	clients[c].state = 3;
	pthread_cond_broadcast(&vg_cond);
	while (clients[c].poll_refs > 0)
		pthread_cond_wait(&vg_cond, &vg_mu);
	if (had_ctx) {
		virgl_renderer_context_destroy(c);
		clients[c].poll_fd = -1;
	}
	while (clients[c].res_head)
		res_free(clients[c].res_head);
	while (clients[c].fence_head)
		fence_unlink_and_free_slot(clients[c].fence_head);
	clients[c] = (struct vg_client){ .poll_fd = -1 };
}

static int ptr_field(uint32_t plen, uint64_t off, uint64_t len)
{
	return off > plen || len > plen - off ? -EINVAL : 0;
}

static int submit_cmd_aligned(uint32_t c, const uint8_t *src, uint32_t sz)
{
	uint32_t stack_buf[1024];
	void *buf = stack_buf;
	int r;

	if (!sz) return 0;
	if (((uintptr_t)src & 3u) == 0) {
		r = virgl_renderer_submit_cmd((void *)src, c, sz / 4);
		return r ? vgerr(r) : 0;
	}
	if (sz > sizeof(stack_buf)) {
		buf = malloc(sz);
		if (!buf) return -ENOMEM;
	}
	memcpy(buf, src, sz);
	r = virgl_renderer_submit_cmd(buf, c, sz / 4);
	if (buf != stack_buf)
		free(buf);
	return r ? vgerr(r) : 0;
}

static int do_ioctl(uint32_t c, uint32_t nr, uint8_t *p, uint32_t plen)
{
	int r;
#define NEED(type) do { if (plen < sizeof(type)) return -EINVAL; } while (0)
	switch (nr) {
	case DRM_COMMAND_BASE + DRM_VIRTGPU_GETPARAM: {
		struct drm_virtgpu_getparam *a = (void *)p; NEED(*a);
		int v;
		if (ptr_field(plen, a->value, sizeof(int))) return -EINVAL;
		switch (a->param) {
		case VIRTGPU_PARAM_3D_FEATURES:
		case VIRTGPU_PARAM_CAPSET_QUERY_FIX:
		case VIRTGPU_PARAM_RESOURCE_BLOB:
		case VIRTGPU_PARAM_HOST_VISIBLE:
		case VIRTGPU_PARAM_CONTEXT_INIT: v = 1; break;
		case VIRTGPU_PARAM_CROSS_DEVICE: v = 0; break;
		case VIRTGPU_PARAM_SUPPORTED_CAPSET_IDs: v = 1 << CAPSET_VENUS; break;
		default: return -EINVAL;
		}
		memcpy(p + a->value, &v, sizeof(v));
		return 0;
	}
	case DRM_COMMAND_BASE + DRM_VIRTGPU_GET_CAPS: {
		struct drm_virtgpu_get_caps *a = (void *)p; NEED(*a);
		uint32_t ver = 0, size = 0;
		void *caps;
		if (ptr_field(plen, a->addr, a->size)) return -EINVAL;
		if (a->cap_set_id != CAPSET_VENUS) return -EINVAL;
		if (a->cap_set_ver == 0 && venus_capset_v0 && venus_capset_v0_size) {
			uint32_t n = a->size < venus_capset_v0_size ? a->size : venus_capset_v0_size;
			if (n) memcpy(p + a->addr, venus_capset_v0, n);
			return 0;
		}
		virgl_renderer_get_cap_set(a->cap_set_id, &ver, &size);
		if (!size || !(caps = calloc(1, size))) return -ENOMEM;
		virgl_renderer_fill_caps(a->cap_set_id, a->cap_set_ver, caps);
		memcpy(p + a->addr, caps, a->size < size ? a->size : size);
		free(caps);
		return 0;
	}
	case DRM_COMMAND_BASE + DRM_VIRTGPU_CONTEXT_INIT: {
		struct drm_virtgpu_context_init *a = (void *)p; NEED(*a);
		struct drm_virtgpu_context_set_param *sp;
		uint32_t i, capset = 0;
		if (ptr_field(plen, a->ctx_set_params, (uint64_t)a->num_params * sizeof(*sp))) return -EINVAL;
		if (clients[c].state == 2) return -EEXIST;
		sp = (void *)(p + a->ctx_set_params);
		for (i = 0; i < a->num_params; i++) if (sp[i].param == VIRTGPU_CONTEXT_PARAM_CAPSET_ID) capset = (uint32_t)sp[i].value;
		if (capset != CAPSET_VENUS) return -EINVAL;
		r = virgl_renderer_context_create_with_flags(c, capset, 7, "xnudrmd");
		if (r) return vgerr(r);
		clients[c].poll_fd = virgl_renderer_context_get_poll_fd(c);
		clients[c].state = 2;
		return 0;
	}
	case DRM_COMMAND_BASE + DRM_VIRTGPU_RESOURCE_CREATE_BLOB: {
		struct drm_virtgpu_resource_create_blob *a = (void *)p; NEED(*a);
		uint32_t id;
		if (ptr_field(plen, a->cmd, a->cmd_size)) return -EINVAL;
		if (clients[c].state != 2 || a->blob_mem != VIRTGPU_BLOB_MEM_HOST3D || !a->size) return -EINVAL;
		id = res_alloc_slot();
		if (!id) return -ENOMEM;
		if ((r = submit_cmd_aligned(c, p + a->cmd, a->cmd_size))) {
			res[id].next = res_free_head;
			res_free_head = id;
			return r;
		}
		struct virgl_renderer_resource_create_blob_args b = {
			.res_handle = id, .ctx_id = c, .blob_mem = a->blob_mem, .blob_flags = a->blob_flags,
			.blob_id = a->blob_id, .size = a->size,
		};
		/* logged before the call, which waits for the render server */
		if (verbose) fprintf(stderr, "blob: client %u resource %u, blob id %llu, %llu bytes, mem %u flags %#x\n", c, id,
		    (unsigned long long)a->blob_id, (unsigned long long)a->size, a->blob_mem, a->blob_flags);
		if ((r = virgl_renderer_resource_create_blob(&b))) {
			res[id].next = res_free_head;
			res_free_head = id;
			return vgerr(r);
		}
		virgl_renderer_ctx_attach_resource(c, id);
		res[id] = (struct res){ .client = c, .blob_mem = a->blob_mem, .size = a->size };
		res_link(c, id);
		a->bo_handle = a->res_handle = id;
		if (probe_dmabuf && probe_dmabuf_count < 16) {
			uint32_t fd_type = 0;
			int fd = -1;
			int er = virgl_renderer_resource_export_blob(id, &fd_type, &fd);
			probe_dmabuf_count++;
			fprintf(stderr, "xnudrmd: dmabuf probe res=%u blob_mem=%u fd_type=%u fd=%d r=%d\n",
			    id, a->blob_mem, fd_type, fd, er);
			if (fd >= 0)
				close(fd);
		}
		return 0;
	}
	case DRM_COMMAND_BASE + DRM_VIRTGPU_RESOURCE_INFO: {
		struct drm_virtgpu_resource_info *a = (void *)p; NEED(*a);
		if (!a->bo_handle || a->bo_handle >= VG_RES || res[a->bo_handle].client != c || res[a->bo_handle].closing)
			return -ENOENT;
		a->res_handle = a->bo_handle;
		a->size = (uint32_t)res[a->bo_handle].size;
		a->blob_mem = res[a->bo_handle].blob_mem;
		return 0;
	}
	case DRM_COMMAND_BASE + DRM_VIRTGPU_WAIT:
		NEED(struct drm_virtgpu_3d_wait);
		return 0;
	case 0x09: {	/* DRM_IOCTL_GEM_CLOSE */
		struct drm_gem_close *a = (void *)p; NEED(*a);
		if (!a->handle || a->handle >= VG_RES || res[a->handle].client != c || res[a->handle].closing)
			return -EINVAL;
		res_free(a->handle);
		return 0;
	}
	case DRM_COMMAND_BASE + DRM_VIRTGPU_EXECBUFFER: {
		struct drm_virtgpu_execbuffer *a = (void *)p; NEED(*a);
		uint32_t id = 0;
		if (a->num_in_syncobjs || a->num_out_syncobjs || (a->flags & VIRTGPU_EXECBUF_FENCE_FD_IN)) return -EOPNOTSUPP;
		if (ptr_field(plen, a->command, a->size)) return -EINVAL;
		if (clients[c].state != 2) return -EINVAL;
		a->fence_fd = -1;
		if (a->flags & VIRTGPU_EXECBUF_FENCE_FD_OUT) {
			id = fence_alloc_slot();
			if (!id) return -EMFILE;
		}
		if ((r = submit_cmd_aligned(c, p + a->command, a->size))) {
			if (id) {
				fences[id].next = fence_free_head;
				fence_free_head = id;
			}
			return r;
		}
		if (id) {
			fences[id] = (struct fence){ .client = c, .state = 1, .serial = ++fence_serial };
			fence_link(c, id);
			r = virgl_renderer_context_create_fence(c, 0, a->flags & VIRTGPU_EXECBUF_RING_IDX ? a->ring_idx : 0,
			    FENCE_ID(id, fences[id].serial));
			if (r) {
				fence_unlink_and_free_slot(id);
				return vgerr(r);
			}
			a->fence_fd = (int)id;	/* the fence's slot */
		}
		return 0;
	}
	default:
		return -ENOTTY;
	}
}

/* Called with vg_mu HELD; returns with vg_mu HELD. Unlocks vg_mu across xnudrmd_pin and xnudrmd_ranges. */
static int do_map(uint32_t c, struct xnudrm_hdr *h, uint8_t *out, uint32_t rcap, uint32_t *outlen)
{
	uint32_t id = (uint32_t)h->arg0, nr = 0;
	struct res *rs = id && id < VG_RES ? &res[id] : NULL;
	size_t len = (h->arg1 + 4095) & ~(size_t)4095;
	int r;

	if (!rs || rs->client != c || rs->closing || !len) return -EINVAL;
	while (rs->mapping) {
		pthread_cond_wait(&vg_cond, &vg_mu);
		if (rs->client != c || rs->closing || (clients[c].state != 1 && clients[c].state != 2))
			return -EINVAL;
	}
	if (!rs->va) {
		void *va = NULL;
		uint64_t maplen = 0;
		if ((r = virgl_renderer_resource_map(id, &va, &maplen))) return vgerr(r);
		rs->mapping = 1;
		pthread_mutex_unlock(&vg_mu);
		/* shared memory is pinned: unpinned, Linux could move or reclaim pages the hosted kernel has mapped */
		r = xnudrmd_pin(va, maplen);
		pthread_mutex_lock(&vg_mu);
		rs->mapping = 0;
		if (r && r != -EOPNOTSUPP) {	/* -EOPNOTSUPP: a device mapping, nothing to pin */
			fprintf(stderr, "xnudrmd: resource %u: its %llu bytes could not be pinned (%d)\n", id, (unsigned long long)maplen, r);
			virgl_renderer_resource_unmap(id);
			pthread_cond_broadcast(&vg_cond);
			return r;
		}
		rs->va = va;
		rs->maplen = maplen;
		rs->pinned = !r;
		pthread_cond_broadcast(&vg_cond);
		if (rs->closing || rs->client != c)
			return -EINVAL;
	}
	if (len > ((rs->maplen + 4095) & ~(uint64_t)4095)) return -EINVAL;
	uint32_t map_info = 0;
	int have_map_info = (virgl_renderer_resource_get_map_info(id, &map_info) == 0);
	uint32_t cache_type = map_info & VIRGL_RENDERER_MAP_CACHE_MASK;
	void *va = rs->va;
	int is_pinned = rs->pinned;
	rs->map_refs++;
	pthread_mutex_unlock(&vg_mu);
	r = xnudrmd_ranges(va, len, (struct xnudrm_range *)out, rcap, is_pinned, &nr);
	pthread_mutex_lock(&vg_mu);
	rs->map_refs--;
	if (rs->closing)
		pthread_cond_broadcast(&vg_cond);
	if (rs->closing || rs->client != c) return -EINVAL;
	if (r) return r;
	int promote_wc_to_wb = 0;
	if (have_map_info && cache_type == VIRGL_RENDERER_MAP_CACHE_CACHED)
		promote_wc_to_wb = 1;
	else if (coherent_uma_dmabuf && (!have_map_info || cache_type == VIRGL_RENDERER_MAP_CACHE_WC || cache_type == VIRGL_RENDERER_MAP_CACHE_NONE))
		promote_wc_to_wb = 1;
	if (promote_wc_to_wb) {
		struct xnudrm_range *rg = (struct xnudrm_range *)out;
		for (uint32_t i = 0; i < nr; i++) {
			if ((rg[i].pa & XNUDRM_PA_ATTR_MASK) == XNUDRM_PA_ATTR_WC)
				rg[i].pa &= ~XNUDRM_PA_ATTR_MASK;
		}
	}
	h->arg0 = id;	/* the map's id */
	*outlen = nr * sizeof(struct xnudrm_range);
	if (verbose) fprintf(stderr, "map: resource %u, %zu bytes, %u ranges, first pa %#llx\n", id, len, nr, (unsigned long long)((struct xnudrm_range *)out)->pa);
	return 0;
}

static inline void cpu_relax(void)
{
#if defined(__aarch64__)
	__asm__ __volatile__("yield" ::: "memory");
#elif defined(__x86_64__)
	__builtin_ia32_pause();
#else
	sched_yield();
#endif
}

static uint64_t now_ns(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

/*
 * Event-driven fence wait using per-context virgl_renderer_context_get_poll_fd() (VIRGL_RENDERER_THREAD_SYNC)
 * with leader/follower coordination when multiple threads wait on the same context; falls back to adaptive
 * spin-then-sleep if poll_fd is unavailable. Called with vg_mu HELD; returns with vg_mu HELD. Unlocks vg_mu
 * while waiting so other clients (such as WindowServer) are never blocked.
 */
static int fence_wait(uint32_t c, uint32_t fid, uint64_t ns)
{
	uint64_t cap_ns = ns > 50000000ULL ? 50000000ULL : ns;	/* at most 50 ms per host call */
	uint64_t serial = fences[fid].serial;
	uint64_t start_ns, deadline_ns;

	if (fences[fid].state == 2) return 0;
	virgl_renderer_context_poll(c);
	if (fences[fid].state == 2) return 0;
	if (cap_ns == 0) return -XNUDRM_ETIME;

	start_ns = now_ns();
	deadline_ns = start_ns + cap_ns;
	for (;;) {
		uint64_t now = now_ns();
		if (now >= deadline_ns) return -XNUDRM_ETIME;
		uint64_t rem_ns = deadline_ns - now;

		if (clients[c].poll_fd >= 0) {
			if (!clients[c].polling) {
				int pfd = clients[c].poll_fd;
				clients[c].polling = 1;
				clients[c].poll_refs++;
				pthread_mutex_unlock(&vg_mu);

				struct pollfd pf = { .fd = pfd, .events = POLLIN };
				struct timespec ts = {
					.tv_sec = (time_t)(rem_ns / 1000000000ULL),
					.tv_nsec = (long)(rem_ns % 1000000000ULL),
				};
				ppoll(&pf, 1, &ts, NULL);

				pthread_mutex_lock(&vg_mu);
				clients[c].polling = 0;
				clients[c].poll_refs--;
				if (clients[c].state == 2)
					virgl_renderer_context_poll(c);
				pthread_cond_broadcast(&vg_cond);
			} else {
				struct timespec abs_ts;
				if (vg_cond_monotonic) {
					abs_ts.tv_sec = (time_t)(deadline_ns / 1000000000ULL);
					abs_ts.tv_nsec = (long)(deadline_ns % 1000000000ULL);
				} else {
					clock_gettime(CLOCK_REALTIME, &abs_ts);
					uint64_t rt = (uint64_t)abs_ts.tv_sec * 1000000000ULL +
					    (uint64_t)abs_ts.tv_nsec + rem_ns;
					abs_ts.tv_sec = (time_t)(rt / 1000000000ULL);
					abs_ts.tv_nsec = (long)(rt % 1000000000ULL);
				}
				pthread_cond_timedwait(&vg_cond, &vg_mu, &abs_ts);
			}
		} else {
			uint64_t elapsed = now - start_ns;
			pthread_mutex_unlock(&vg_mu);
			if (elapsed < 50000ULL) {
				cpu_relax();
			} else {
				uint64_t rem_us = rem_ns / 1000ULL;
				if (rem_us == 0) {
					cpu_relax();
				} else {
					unsigned int sleep_us = elapsed < 200000ULL ? 10U : elapsed < 1000000ULL ? 50U : 100U;
					if (sleep_us > rem_us) sleep_us = (unsigned int)rem_us;
					usleep(sleep_us);
				}
			}
			pthread_mutex_lock(&vg_mu);
			if (clients[c].state == 2)
				virgl_renderer_context_poll(c);
		}

		if ((clients[c].state != 1 && clients[c].state != 2) || fences[fid].client != c ||
		    fences[fid].serial != serial || !fences[fid].state)
			return -EINVAL;
		if (fences[fid].state == 2) return 0;
	}
}

static uint64_t now_coarse_ns(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC_COARSE, &t);
	return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

void vg_serve(const struct xnudrm_hdr *h, const uint8_t *payload, struct xnudrm_hdr *rh,
    uint8_t *rpayload, uint32_t rcap, uint32_t *rlen)
{
	uint32_t c = h->client;
	int st = 0, open;
	uint64_t t0 = 0;
	int track_slow = (vg_slow_ms > 0 && h->op != XNUDRM_FENCE_WAIT);

	if (track_slow)
		t0 = now_coarse_ns();
	pthread_mutex_lock(&vg_mu);
	open = c && c < VG_CLIENTS && (clients[c].state == 1 || clients[c].state == 2);
	switch (h->op) {
	case XNUDRM_OPEN:
		if (h->arg0 != XNUDRM_VERSION) { st = -EPROTO; break; }
		for (c = 1; c < VG_CLIENTS && clients[c].state; c++) ;
		if (c == VG_CLIENTS) { st = -EMFILE; break; }
		clients[c] = (struct vg_client){ .state = 1, .poll_fd = -1 };
		rh->client = c;
		if (verbose) fprintf(stderr, "open: client %u\n", c);
		break;
	case XNUDRM_CLOSE:
		if (!open) { st = -EBADF; break; }
		drop_client(c);
		if (verbose) fprintf(stderr, "close: client %u\n", c);
		break;
	case XNUDRM_IOCTL:
		if (!open) { st = -EBADF; break; }
		if (rpayload != payload && h->payload_len) memcpy(rpayload, payload, h->payload_len);
		st = do_ioctl(c, (uint32_t)h->arg0, rpayload, h->payload_len);
		*rlen = h->payload_len;
		if (verbose > 1) fprintf(stderr, "ioctl %#x: %d\n", (unsigned)h->arg0, st);
		break;
	case XNUDRM_MAP:
		if (!open) { st = -EBADF; break; }
		st = do_map(c, rh, rpayload, rcap, rlen);
		break;
	case XNUDRM_UNMAP:	/* the mapping stays until its resource goes (GEM_CLOSE) */
		if (!open || !h->arg0 || h->arg0 >= VG_RES || res[h->arg0].client != c || !res[h->arg0].va || res[h->arg0].closing)
			st = -EINVAL;
		break;
	case XNUDRM_FENCE_WAIT:
	case XNUDRM_FENCE_CLOSE: {
		uint32_t fid = (uint32_t)h->arg0;
		struct fence *f = fid && fid < VG_FENCES ? &fences[fid] : NULL;
		if (!open || !f || !f->state || f->client != c) { st = -EINVAL; break; }
		if (h->op == XNUDRM_FENCE_CLOSE) fence_unlink_and_free_slot(fid);
		else st = fence_wait(c, fid, h->arg1);
		break;
	}
	default:
		st = -ENOSYS;
	}
	rh->status = st;
	pthread_mutex_unlock(&vg_mu);
	if (track_slow) {
		uint64_t ms = (now_coarse_ns() - t0) / 1000000ULL;
		if (ms >= vg_slow_ms)
			fprintf(stderr, "xnudrmd: slow vg op=%u arg0=%#llx client=%u took %llu ms\n",
			    h->op, (unsigned long long)h->arg0, h->client, (unsigned long long)ms);
	}
}
