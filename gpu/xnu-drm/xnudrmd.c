// SPDX-License-Identifier: GPL-2.0-only
/*
 * xnudrmd: the Linux end of the DRM bridge. It serves the hosted macOS's GPU clients (kexts/XnuDrm, libxnudrm) from
 * Linux's virtio-gpu render node: each request comes as a host call on /dev/xnu-hostcall (fki), is carried out with an
 * ordinary DRM ioctl, mmap or poll, and answered with the outputs. Mappings are translated into physical addresses
 * (fki's XNU_HOSTCALL_XLATE) so the hosted kernel maps the very same pages into its process: no copies.
 * A render node of another driver (the machine's own GPU) is served through virglrenderer: xnudrmd_virgl.c.
 *
 * Usage: xnudrmd [-v] [--virgl] [render node, default /dev/dri/renderD128]. Run as root (the hostcall device is 0600).
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <drm/drm.h>
#include <drm/virtgpu_drm.h>
#include "xnudrm_proto.h"
#include "xnudrmd.h"

struct xnu_hostcall_xlate { uint64_t va, len, out, max; };
#define XNU_HOSTCALL_XLATE _IOWR('X', 1, struct xnu_hostcall_xlate)
struct xnu_hostcall_range { uint64_t va, len; };
#define XNU_HOSTCALL_PIN _IOW('X', 2, struct xnu_hostcall_range)
#define XNU_HOSTCALL_UNPIN _IOW('X', 3, struct xnu_hostcall_range)
struct xnu_hostcall_shm_info {
	uint32_t version;
	uint32_t nslots;
	uint64_t total_size;
	uint64_t slot_off[8];
	uint64_t slot_size[8];
};
struct xnu_hostcall_msg {
	uint32_t slot;
	uint32_t len;
	uint64_t seq;
	int64_t result;
};
#define XNU_HOSTCALL_SHM_INFO _IOR('X', 4, struct xnu_hostcall_shm_info)
#define XNU_HOSTCALL_DEQUEUE  _IOWR('X', 5, struct xnu_hostcall_msg)
#define XNU_HOSTCALL_COMPLETE _IOW('X', 6, struct xnu_hostcall_msg)

#define HC_WORKERS 4
#define MAX_CLIENTS 256
#define MAX_MAPS 65536
#define MAX_FENCES 65536

static const char *node = "/dev/dri/renderD128";
static int hc = -1;
int verbose;
static int virgl;
static pthread_mutex_t drm_mu = PTHREAD_MUTEX_INITIALIZER;
static int clients[MAX_CLIENTS];	/* DRM fd + 1 (0: free) */
static struct map { int client; void *va; size_t len; } maps[MAX_MAPS];
static struct fence { int client; int fd; } fences[MAX_FENCES];	/* fd + 1 */

static struct xnu_hostcall_shm_info shm_info;
static uint8_t *hc_shm;

static int client_fd_locked(uint32_t c) { return c && c < MAX_CLIENTS && clients[c] ? clients[c] - 1 : -1; }

/* A pointer field of an ioctl struct: an offset into the payload, checked to lie inside it with len bytes. */
static int ptr_field(uint8_t *payload, uint32_t plen, __u64 *field, uint64_t len)
{
	uint64_t off = *field;
	if (len == 0) { *field = 0; return 0; }
	if (off > plen || len > plen - off) return -EINVAL;
	*field = (uint64_t)(uintptr_t)(payload + off);
	return 0;
}
static void unptr_field(uint8_t *payload, __u64 *field)
{
	if (*field) *field = (uint64_t)((uint8_t *)(uintptr_t)*field - payload);
}

static int do_ioctl(int fd, uint32_t client, uint32_t nr, uint8_t *p, uint32_t plen)
{
	int r = 0;
#define NEED(type) do { if (plen < sizeof(type)) return -EINVAL; } while (0)
	switch (nr) {
	case DRM_COMMAND_BASE + DRM_VIRTGPU_GETPARAM: {
		struct drm_virtgpu_getparam *a = (void *)p; NEED(*a);
		if ((r = ptr_field(p, plen, &a->value, sizeof(int)))) return r;
		r = ioctl(fd, DRM_IOCTL_VIRTGPU_GETPARAM, a);
		unptr_field(p, &a->value);
		break;
	}
	case DRM_COMMAND_BASE + DRM_VIRTGPU_GET_CAPS: {
		struct drm_virtgpu_get_caps *a = (void *)p; NEED(*a);
		if ((r = ptr_field(p, plen, &a->addr, a->size))) return r;
		r = ioctl(fd, DRM_IOCTL_VIRTGPU_GET_CAPS, a);
		unptr_field(p, &a->addr);
		break;
	}
	case DRM_COMMAND_BASE + DRM_VIRTGPU_CONTEXT_INIT: {
		struct drm_virtgpu_context_init *a = (void *)p; NEED(*a);
		if ((r = ptr_field(p, plen, &a->ctx_set_params, (uint64_t)a->num_params * sizeof(struct drm_virtgpu_context_set_param)))) return r;
		r = ioctl(fd, DRM_IOCTL_VIRTGPU_CONTEXT_INIT, a);
		unptr_field(p, &a->ctx_set_params);
		break;
	}
	case DRM_COMMAND_BASE + DRM_VIRTGPU_RESOURCE_CREATE_BLOB: {
		struct drm_virtgpu_resource_create_blob *a = (void *)p; NEED(*a);
		if ((r = ptr_field(p, plen, &a->cmd, a->cmd_size))) return r;
		r = ioctl(fd, DRM_IOCTL_VIRTGPU_RESOURCE_CREATE_BLOB, a);
		unptr_field(p, &a->cmd);
		break;
	}
	case DRM_COMMAND_BASE + DRM_VIRTGPU_RESOURCE_INFO: {
		NEED(struct drm_virtgpu_resource_info);
		r = ioctl(fd, DRM_IOCTL_VIRTGPU_RESOURCE_INFO, p);
		break;
	}
	case DRM_COMMAND_BASE + DRM_VIRTGPU_WAIT: {
		NEED(struct drm_virtgpu_3d_wait);
		r = ioctl(fd, DRM_IOCTL_VIRTGPU_WAIT, p);
		break;
	}
	case 0x09: {	/* DRM_IOCTL_GEM_CLOSE */
		NEED(struct drm_gem_close);
		r = ioctl(fd, DRM_IOCTL_GEM_CLOSE, p);
		break;
	}
	case DRM_COMMAND_BASE + DRM_VIRTGPU_EXECBUFFER: {
		struct drm_virtgpu_execbuffer *a = (void *)p; NEED(*a);
		if (a->num_in_syncobjs || a->num_out_syncobjs || (a->flags & VIRTGPU_EXECBUF_FENCE_FD_IN)) return -EOPNOTSUPP;
		if ((r = ptr_field(p, plen, &a->command, a->size))) return r;
		if ((r = ptr_field(p, plen, &a->bo_handles, (uint64_t)a->num_bo_handles * 4))) return r;
		a->fence_fd = -1;
		r = ioctl(fd, DRM_IOCTL_VIRTGPU_EXECBUFFER, a);
		unptr_field(p, &a->command);
		unptr_field(p, &a->bo_handles);
		if (r == 0 && (a->flags & VIRTGPU_EXECBUF_FENCE_FD_OUT)) {
			int i;
			pthread_mutex_lock(&drm_mu);
			for (i = 1; i < MAX_FENCES && fences[i].fd; i++) ;
			if (i == MAX_FENCES) {
				pthread_mutex_unlock(&drm_mu);
				close(a->fence_fd);
				a->fence_fd = -1;
				return -EMFILE;
			}
			fences[i].fd = a->fence_fd + 1;
			fences[i].client = client;
			pthread_mutex_unlock(&drm_mu);
			a->fence_fd = i;	/* the fence's id */
		}
		break;
	}
	default:
		return -ENOTTY;
	}
	return r < 0 ? -errno : 0;
}

int xnudrmd_pin(void *va, size_t len)
{
	struct xnu_hostcall_range r = { (uintptr_t)va, (len + 4095) & ~(size_t)4095 };
	return ioctl(hc, XNU_HOSTCALL_PIN, &r) ? -errno : 0;
}

void xnudrmd_unpin(void *va)
{
	struct xnu_hostcall_range r = { (uintptr_t)va, 0 };
	ioctl(hc, XNU_HOSTCALL_UNPIN, &r);
}

int xnudrmd_ranges(void *va, size_t len, struct xnudrm_range *rg, uint32_t *nr)
{
	uint32_t maxr = (XNUDRM_MAX_MSG - sizeof(struct xnudrm_hdr)) / sizeof(*rg);
	size_t i, n = len >> 12;
	uint64_t *pa;

	for (i = 0; i < n; i++) (void)*(volatile uint8_t *)((uint8_t *)va + (i << 12));	/* fault every page in */
	pa = malloc(n * 8);
	if (!pa) return -ENOMEM;
	struct xnu_hostcall_xlate x = { (uintptr_t)va, len, (uintptr_t)pa, n };
	if (ioctl(hc, XNU_HOSTCALL_XLATE, &x)) { int e = -errno; free(pa); return e; }
	*nr = 0;
	for (i = 0; i < n; i++) {
		if (*nr && rg[*nr - 1].pa + rg[*nr - 1].len == pa[i]) { rg[*nr - 1].len += 4096; continue; }
		if (*nr == maxr) { free(pa); return -E2BIG; }
		rg[*nr].pa = pa[i]; rg[*nr].len = 4096; ++*nr;
	}
	free(pa);
	return 0;
}

static int do_map(int fd, uint32_t client, struct xnudrm_hdr *h, uint8_t *out, uint32_t *outlen)
{
	struct drm_virtgpu_map m = { .handle = (uint32_t)h->arg0 };
	size_t len = (h->arg1 + 4095) & ~(size_t)4095;
	struct xnudrm_range *rg = (void *)out;
	uint32_t nr = 0;
	int id, r;
	void *va;

	if (!len) return -EINVAL;
	if (ioctl(fd, DRM_IOCTL_VIRTGPU_MAP, &m)) return -errno;
	va = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, m.offset);
	if (va == MAP_FAILED) return -errno;
	if ((r = xnudrmd_ranges(va, len, rg, &nr))) { munmap(va, len); return r; }
	pthread_mutex_lock(&drm_mu);
	for (id = 1; id < MAX_MAPS && maps[id].va; id++) ;
	if (id == MAX_MAPS || clients[client] != fd + 1) {
		pthread_mutex_unlock(&drm_mu);
		munmap(va, len);
		return id == MAX_MAPS ? -ENOMEM : -EBADF;
	}
	maps[id] = (struct map){ client, va, len };
	pthread_mutex_unlock(&drm_mu);
	h->arg0 = id;
	*outlen = nr * sizeof(*rg);
	if (verbose) fprintf(stderr, "map %d: handle %u, %zu bytes, %u ranges, first pa %#llx\n", id, m.handle, len, nr, (unsigned long long)rg[0].pa);
	return 0;
}

static void drop_client_locked(uint32_t c)
{
	int i;
	for (i = 1; i < MAX_MAPS; i++) if (maps[i].va && maps[i].client == (int)c) { munmap(maps[i].va, maps[i].len); maps[i].va = NULL; }
	for (i = 1; i < MAX_FENCES; i++) if (fences[i].fd && fences[i].client == (int)c) { close(fences[i].fd - 1); fences[i].fd = 0; }
	if (clients[c]) close(clients[c] - 1);
	clients[c] = 0;
}

static void serve_msg(const uint8_t *in, size_t inlen, uint8_t *out, size_t out_cap, size_t *outlen)
{
	struct xnudrm_hdr req_hdr;
	struct xnudrm_hdr *rh = (void *)out;
	const uint8_t *payload = in + sizeof(req_hdr);
	uint8_t *rpayload = out + sizeof(*rh);
	uint8_t *tmp_map = NULL;
	uint32_t rlen = 0;
	int fd, st = 0;

	if (out_cap < sizeof(*rh)) { *outlen = 0; return; }
	if (inlen < sizeof(req_hdr)) {
		*rh = (struct xnudrm_hdr){ .magic = XNUDRM_MAGIC, .status = -EINVAL };
		*outlen = sizeof(*rh);
		return;
	}
	req_hdr = *(const struct xnudrm_hdr *)in;
	if (req_hdr.magic != XNUDRM_MAGIC || req_hdr.payload_len > inlen - sizeof(req_hdr)) {
		*rh = (struct xnudrm_hdr){ .magic = XNUDRM_MAGIC, .status = -EINVAL };
		*outlen = sizeof(*rh);
		return;
	}
	*rh = req_hdr;
	rh->payload_len = 0;
	if (req_hdr.op == XNUDRM_MAP && out_cap < sizeof(*rh) + XNUDRM_MAX_MSG) {
		tmp_map = malloc(XNUDRM_MAX_MSG);
		if (!tmp_map) {
			rh->status = -ENOMEM;
			*outlen = sizeof(*rh);
			return;
		}
		rpayload = tmp_map;
	}
#ifdef XNUDRM_VIRGL
	if (virgl) {
		vg_serve(&req_hdr, payload, rh, rpayload, &rlen);
		st = rh->status;
		goto out;
	}
#endif
	pthread_mutex_lock(&drm_mu);
	fd = client_fd_locked(req_hdr.client);
	pthread_mutex_unlock(&drm_mu);
	switch (req_hdr.op) {
	case XNUDRM_OPEN: {
		int c, f;
		if (req_hdr.arg0 != XNUDRM_VERSION) { st = -EPROTO; break; }
		f = open(node, O_RDWR | O_CLOEXEC);
		if (f < 0) { st = -errno; break; }
		pthread_mutex_lock(&drm_mu);
		for (c = 1; c < MAX_CLIENTS && clients[c]; c++) ;
		if (c == MAX_CLIENTS) {
			pthread_mutex_unlock(&drm_mu);
			close(f);
			st = -EMFILE;
			break;
		}
		clients[c] = f + 1;
		pthread_mutex_unlock(&drm_mu);
		rh->client = c;
		if (verbose) fprintf(stderr, "open: client %d\n", c);
		break;
	}
	case XNUDRM_CLOSE:
		pthread_mutex_lock(&drm_mu);
		if (client_fd_locked(req_hdr.client) < 0) { pthread_mutex_unlock(&drm_mu); st = -EBADF; break; }
		drop_client_locked(req_hdr.client);
		pthread_mutex_unlock(&drm_mu);
		if (verbose) fprintf(stderr, "close: client %u\n", req_hdr.client);
		break;
	case XNUDRM_IOCTL:
		if (fd < 0) { st = -EBADF; break; }
		if (rpayload != payload && req_hdr.payload_len) memcpy(rpayload, payload, req_hdr.payload_len);
		st = do_ioctl(fd, req_hdr.client, (uint32_t)req_hdr.arg0, rpayload, req_hdr.payload_len);
		rlen = req_hdr.payload_len;
		if (verbose > 1) fprintf(stderr, "ioctl %#x: %d\n", (unsigned)req_hdr.arg0, st);
		break;
	case XNUDRM_MAP:
		if (fd < 0) { st = -EBADF; break; }
		st = do_map(fd, req_hdr.client, rh, rpayload, &rlen);
		break;
	case XNUDRM_UNMAP:
		pthread_mutex_lock(&drm_mu);
		if (req_hdr.arg0 == 0 || req_hdr.arg0 >= MAX_MAPS || !maps[req_hdr.arg0].va ||
		    maps[req_hdr.arg0].client != (int)req_hdr.client) {
			pthread_mutex_unlock(&drm_mu);
			st = -EINVAL;
			break;
		}
		munmap(maps[req_hdr.arg0].va, maps[req_hdr.arg0].len);
		maps[req_hdr.arg0].va = NULL;
		pthread_mutex_unlock(&drm_mu);
		break;
	case XNUDRM_FENCE_WAIT:
	case XNUDRM_FENCE_CLOSE: {
		int ffd = -1;
		pthread_mutex_lock(&drm_mu);
		struct fence *f = req_hdr.arg0 && req_hdr.arg0 < MAX_FENCES ? &fences[req_hdr.arg0] : NULL;
		if (!f || !f->fd || f->client != (int)req_hdr.client) {
			pthread_mutex_unlock(&drm_mu);
			st = -EINVAL;
			break;
		}
		if (req_hdr.op == XNUDRM_FENCE_CLOSE) {
			close(f->fd - 1);
			f->fd = 0;
			pthread_mutex_unlock(&drm_mu);
			break;
		}
		ffd = dup(f->fd - 1);
		pthread_mutex_unlock(&drm_mu);
		if (ffd < 0) { st = -errno; break; }
		struct pollfd p = { .fd = ffd, .events = POLLIN };
		int ms = req_hdr.arg1 ? (int)((req_hdr.arg1 + 999999) / 1000000) : 0;
		int r = poll(&p, 1, ms > 50 ? 50 : ms);	/* never hold the hosted CPU in a host call longer than 50 ms */
		st = r < 0 ? -errno : r == 0 ? -XNUDRM_ETIME : 0;
		close(ffd);
		break;
	}
	default:
		st = -ENOSYS;
	}
	rh->status = st;
#ifdef XNUDRM_VIRGL
out:
#endif
	rlen = (st == 0 || req_hdr.op == XNUDRM_IOCTL) ? rlen : 0;
	if (tmp_map) {
		if (rlen > out_cap - sizeof(*rh)) {
			rh->status = -EMSGSIZE;
			rlen = 0;
		} else if (rlen) {
			memcpy(out + sizeof(*rh), tmp_map, rlen);
		}
		free(tmp_map);
	}
	rh->payload_len = rlen;
	*outlen = sizeof(*rh) + rlen;
}

static void *shm_worker(void *arg)
{
	for (;;) {
		struct xnu_hostcall_msg m = { 0 };
		if (ioctl(hc, XNU_HOSTCALL_DEQUEUE, &m) < 0) {
			if (errno == EINTR || errno == EAGAIN) continue;
			perror("XNU_HOSTCALL_DEQUEUE");
			return NULL;
		}
		if (m.slot >= shm_info.nslots || m.len > shm_info.slot_size[m.slot]) {
			m.len = 0;
			m.result = -EINVAL;
			ioctl(hc, XNU_HOSTCALL_COMPLETE, &m);
			continue;
		}
		uint8_t *slot_buf = hc_shm + shm_info.slot_off[m.slot];
		size_t outlen = 0;
		struct timespec t0, t1;
		uint32_t op = 0, client = 0;
		uint64_t arg0 = 0;
		if (verbose && m.len >= sizeof(struct xnudrm_hdr)) {
			const struct xnudrm_hdr *h = (const void *)slot_buf;
			op = h->op; arg0 = h->arg0; client = h->client;
			clock_gettime(CLOCK_MONOTONIC, &t0);
		}
		serve_msg(slot_buf, m.len, slot_buf, shm_info.slot_size[m.slot], &outlen);
		if (verbose && op) {	/* the hosted CPU that made the call waits this long */
			clock_gettime(CLOCK_MONOTONIC, &t1);
			long ms = (t1.tv_sec - t0.tv_sec) * 1000 + (t1.tv_nsec - t0.tv_nsec) / 1000000;
			if (ms >= 20 && op != XNUDRM_FENCE_WAIT)
				fprintf(stderr, "slow: op %u arg0 %#llx of client %u took %ld ms\n",
				    op, (unsigned long long)arg0, client, ms);
		}
		m.len = (uint32_t)outlen;
		m.result = 0;
		if (ioctl(hc, XNU_HOSTCALL_COMPLETE, &m) < 0 && errno != ESTALE)
			perror("XNU_HOSTCALL_COMPLETE");
	}
}

int main(int argc, char **argv)
{
	int a;
	for (a = 1; a < argc; a++) {
		if (!strcmp(argv[a], "-v")) verbose++;
		else if (!strcmp(argv[a], "--virgl")) virgl = 1;
		else node = argv[a];
	}
	if (!virgl) {	/* a render node that is not virtio-gpu: be the virtio-gpu device */
		char name[32] = "";
		struct drm_version v = { .name = name, .name_len = sizeof(name) - 1 };
		int f = open(node, O_RDWR | O_CLOEXEC);
		if (f >= 0 && !ioctl(f, DRM_IOCTL_VERSION, &v) && strcmp(name, "virtio_gpu")) virgl = 1;
		if (f >= 0) close(f);
	}
#ifdef XNUDRM_VIRGL
	if (virgl && vg_init()) return 1;
#else
	if (virgl) { fprintf(stderr, "xnudrmd: %s is not virtio-gpu, and this build has no virglrenderer backend\n", node); return 1; }
#endif
	hc = open("/dev/xnu-hostcall", O_RDWR | O_CLOEXEC);
	if (hc < 0) { perror("/dev/xnu-hostcall"); return 1; }

	if (ioctl(hc, XNU_HOSTCALL_SHM_INFO, &shm_info) == 0) {
		if (shm_info.version != 1 || !shm_info.nslots || shm_info.nslots > 8 || !shm_info.total_size) {
			fprintf(stderr, "xnudrmd: unexpected SHM info (version=%u nslots=%u)\n",
			    shm_info.version, shm_info.nslots);
			return 1;
		}
		hc_shm = mmap(NULL, shm_info.total_size, PROT_READ | PROT_WRITE, MAP_SHARED, hc, 0);
		if (hc_shm == MAP_FAILED) { perror("mmap /dev/xnu-hostcall"); return 1; }
		fprintf(stderr, "xnudrmd: serving %s (shm, %u slots, %d workers)\n",
		    virgl ? "virglrenderer (Venus)" : node, shm_info.nslots, HC_WORKERS);
		pthread_t th[HC_WORKERS - 1];
		for (int i = 0; i < HC_WORKERS - 1; i++) {
			int e = pthread_create(&th[i], NULL, shm_worker, NULL);
			if (e) { fprintf(stderr, "pthread_create: %s\n", strerror(e)); return 1; }
		}
		shm_worker(NULL);
		return 1;
	}
	if (errno != ENOTTY) { perror("XNU_HOSTCALL_SHM_INFO"); return 1; }

	/* Legacy read()/write() fallback for older fki.ko */
	size_t bufcap = 8 + XNUDRM_MAX_MSG + sizeof(struct xnudrm_hdr);
	uint8_t *msg = malloc(bufcap);
	uint8_t *rep = malloc(bufcap);
	if (!msg || !rep) return 1;
	fprintf(stderr, "xnudrmd: serving %s (legacy read/write)\n", virgl ? "virglrenderer (Venus)" : node);
	for (;;) {
		ssize_t n = read(hc, msg, bufcap);
		size_t rn = 0;
		if (n < 0) {
			if (errno == EINTR || errno == EAGAIN) continue;
			perror("read");
			return 1;
		}
		if ((size_t)n < 8) continue;
		struct timespec t0, t1;
		if (verbose) clock_gettime(CLOCK_MONOTONIC, &t0);
		memcpy(rep, msg, 8);	/* the call's sequence+slot header */
		serve_msg(msg + 8, (size_t)n - 8, rep + 8, bufcap - 8, &rn);
		if (verbose) {	/* the hosted CPU that made the call waits this long */
			const struct xnudrm_hdr *h = (const void *)(msg + 8);
			long ms;
			clock_gettime(CLOCK_MONOTONIC, &t1);
			ms = (t1.tv_sec - t0.tv_sec) * 1000 + (t1.tv_nsec - t0.tv_nsec) / 1000000;
			if ((size_t)n >= 8 + sizeof(*h) && ms >= 20 && h->op != XNUDRM_FENCE_WAIT)
				fprintf(stderr, "slow: op %u arg0 %#llx of client %u took %ld ms\n",
				    h->op, (unsigned long long)h->arg0, h->client, ms);
		}
		if (write(hc, rep, 8 + rn) < 0 && errno != ESTALE) perror("write");
	}
}
