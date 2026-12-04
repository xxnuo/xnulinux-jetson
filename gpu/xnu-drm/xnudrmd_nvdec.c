// SPDX-License-Identifier: GPL-2.0-only
/*
 * xnudrmd_nvdec.c: Jetson NVDEC hardware video decoder backend inside xnudrmd.
 * Uses GStreamer (h264parse/h265parse/vp9parse/av1parse -> nvv4l2decoder -> nvvidconv -> appsink),
 * direct NvBufSurface NVMM->SHM mapping (with system-memory fallback), and a multi-slot SHM ring
 * fed asynchronously from appsink's new-sample callback to overlap host decode with guest render.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include <gst/gst.h>
#include <gst/app/gstappsrc.h>
#include <gst/app/gstappsink.h>
#include <gst/video/video.h>

#if defined(__has_include) && __has_include("/usr/src/jetson_multimedia_api/include/nvbufsurface.h") && \
    __has_include("/usr/src/jetson_multimedia_api/include/nvbufsurftransform.h")
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"
#include "/usr/src/jetson_multimedia_api/include/nvbufsurface.h"
#include "/usr/src/jetson_multimedia_api/include/nvbufsurftransform.h"
#pragma GCC diagnostic pop
#define XNUDRM_HAVE_NVBUFSURFACE_HDR 1
#endif

#include "xnudrmd.h"
#include "xnudrm_nvdec_proto.h"

#define NVDEC_MAX_SESSIONS 32
#define NVDEC_PTS_UNIT_NS  1000000ULL /* 1 ms per frame_id so parsers never confuse id 0 with NONE */
#define NVDEC_RING_MAX_SLOTS 12u

enum nvdec_slot_state {
	SLOT_FREE = 0,
	SLOT_WRITING = 1,
	SLOT_READY = 2,
	SLOT_IN_GUEST = 3,
};

struct nvdec_ring_slot {
	enum nvdec_slot_state state;
	uint64_t out_frame_id;
	uint64_t out_pts_ns;
	uint32_t width;
	uint32_t height;
	uint32_t y_off;
	uint32_t y_stride;
	uint32_t uv_off;
	uint32_t uv_stride;
	uint32_t full_range;
};

struct nvdec_cb_ctx {
	pthread_mutex_t mu;
	pthread_cond_t drain_cv;
	struct nvdec_session *sess;
	int detached;
	int in_flight;
	_Atomic int refcnt;
};

struct nvdec_detached_pipe {
	GstElement *pipeline;
	GstElement *appsrc;
	GstElement *dec;
	GstElement *appsink;
	struct nvdec_cb_ctx *cb_ctx;
	uint32_t sess_id;
};

struct nvdec_session {
	pthread_mutex_t mu;
	pthread_mutex_t ring_mu;
	pthread_cond_t ring_ready_cv;
	pthread_cond_t ring_free_cv;

	int in_use;
	int destroying;
	int mapped;
	int draining;
	int flushed;
	int use_nvmm;
	int logged_first_frame;
	uint32_t client;
	_Atomic uint32_t owner_client;
	uint32_t id;
	uint32_t handle;
	uint32_t codec_fourcc;
	uint32_t width;
	uint32_t height;
	uint8_t *shm_va;
	size_t shm_size;
	int pinned;
	GstElement *pipeline;
	GstElement *appsrc;
	GstElement *dec;
	GstElement *appsink;
	struct nvdec_cb_ctx *cb_ctx;
	uint64_t frames_in;
	uint64_t frames_out;
	uint64_t xform_ns;
	uint64_t copy_ns;

	/* Multi-slot SHM frame ring (protected by ring_mu). */
	int ring_abort;
	int ring_eos;
	uint32_t ring_num_slots;
	size_t ring_slot_bytes;
	uint32_t ring_w;
	uint32_t ring_h;
	struct nvdec_ring_slot slots[XNUDRM_NVDEC_MAX_SLOTS];
	uint32_t ready_fifo[XNUDRM_NVDEC_MAX_SLOTS];
	uint32_t ready_head;
	uint32_t ready_tail;
	uint32_t ready_count;

#ifdef XNUDRM_HAVE_NVBUFSURFACE_HDR
	/* Persistent pitch-linear NV12 staging surface for BL->PL / 10b->8b NvBufSurfTransform (owned by appsink thread). */
	NvBufSurface *pl_surf;
	int pl_surf_mapped;
	uint32_t pl_surf_w;
	uint32_t pl_surf_h;
	NvBufSurfaceMemType pl_surf_memtype;
	NvBufSurfaceColorFormat pl_surf_cf;
#endif
};

static pthread_once_t g_gst_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t g_tbl_mu = PTHREAD_MUTEX_INITIALIZER;
static struct nvdec_session g_sess[NVDEC_MAX_SESSIONS];
static int g_sess_inited;
static uint32_t g_caps_mask;
static atomic_uint_fast64_t g_total_frames;
static _Atomic uint32_t g_active_sessions;

#ifdef XNUDRM_HAVE_NVBUFSURFACE_HDR
typedef int (*nvbuf_create_fn)(NvBufSurface **surf, uint32_t batchSize, NvBufSurfaceCreateParams *params);
typedef int (*nvbuf_destroy_fn)(NvBufSurface *surf);
typedef int (*nvbuf_map_fn)(NvBufSurface *surf, int index, int plane, NvBufSurfaceMemMapFlags type);
typedef int (*nvbuf_sync_fn)(NvBufSurface *surf, int index, int plane);
typedef int (*nvbuf_unmap_fn)(NvBufSurface *surf, int index, int plane);
typedef NvBufSurfTransform_Error (*nvbuf_xform_set_fn)(NvBufSurfTransformConfigParams *config_params);
typedef NvBufSurfTransform_Error (*nvbuf_xform_fn)(NvBufSurface *src, NvBufSurface *dst, NvBufSurfTransformParams *params);

static void *g_nvbuf_dl;
static void *g_nvxform_dl;
static nvbuf_create_fn g_nvbuf_create;
static nvbuf_destroy_fn g_nvbuf_destroy;
static nvbuf_map_fn g_nvbuf_map;
static nvbuf_sync_fn g_nvbuf_sync_cpu;
static nvbuf_unmap_fn g_nvbuf_unmap;
static nvbuf_xform_set_fn g_nvbuf_xform_set;
static nvbuf_xform_fn g_nvbuf_xform;
#endif
static int g_nvmm_direct;
static int g_conv_compute_hw = 1; /* 1 = GPU + CUDA_PINNED (avoids Orin VIC DVFS stall; 2 = VIC) */

#ifdef XNUDRM_HAVE_NVBUFSURFACE_HDR
static uint64_t nvdec_now_ns(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}
#endif

static void nvdec_init_nvbufsurface(void)
{
	const char *env_hw = getenv("XNUDRM_NVDEC_CONV_HW");
	if (env_hw && env_hw[0] != '\0') {
		int v = atoi(env_hw);
		if (v >= 0 && v <= 2)
			g_conv_compute_hw = v;
	}

	const char *disable_nvmm = getenv("XNUDRM_NVDEC_DISABLE_NVMM");
	if (disable_nvmm && atoi(disable_nvmm) != 0) {
		g_nvmm_direct = 0;
		return;
	}

#ifdef XNUDRM_HAVE_NVBUFSURFACE_HDR
	g_nvbuf_dl = dlopen("libnvbufsurface.so", RTLD_LAZY);
	if (!g_nvbuf_dl)
		g_nvbuf_dl = dlopen("libnvbufsurface.so.1.0.0", RTLD_LAZY);
	if (!g_nvbuf_dl)
		g_nvbuf_dl = dlopen("/usr/lib/aarch64-linux-gnu/nvidia/libnvbufsurface.so", RTLD_LAZY);

	g_nvxform_dl = dlopen("libnvbufsurftransform.so", RTLD_LAZY);
	if (!g_nvxform_dl)
		g_nvxform_dl = dlopen("libnvbufsurftransform.so.1.0.0", RTLD_LAZY);
	if (!g_nvxform_dl)
		g_nvxform_dl = dlopen("/usr/lib/aarch64-linux-gnu/nvidia/libnvbufsurftransform.so", RTLD_LAZY);

	if (g_nvbuf_dl && g_nvxform_dl) {
		g_nvbuf_create = (nvbuf_create_fn)dlsym(g_nvbuf_dl, "NvBufSurfaceCreate");
		g_nvbuf_destroy = (nvbuf_destroy_fn)dlsym(g_nvbuf_dl, "NvBufSurfaceDestroy");
		g_nvbuf_map = (nvbuf_map_fn)dlsym(g_nvbuf_dl, "NvBufSurfaceMap");
		g_nvbuf_sync_cpu = (nvbuf_sync_fn)dlsym(g_nvbuf_dl, "NvBufSurfaceSyncForCpu");
		g_nvbuf_unmap = (nvbuf_unmap_fn)dlsym(g_nvbuf_dl, "NvBufSurfaceUnMap");
		g_nvbuf_xform_set = (nvbuf_xform_set_fn)dlsym(g_nvxform_dl, "NvBufSurfTransformSetSessionParams");
		g_nvbuf_xform = (nvbuf_xform_fn)dlsym(g_nvxform_dl, "NvBufSurfTransform");
		if (g_nvbuf_create && g_nvbuf_destroy && g_nvbuf_map &&
		    g_nvbuf_sync_cpu && g_nvbuf_unmap && g_nvbuf_xform_set && g_nvbuf_xform)
			g_nvmm_direct = 1;
	}
#endif
}

static void nvdec_gst_init_once(void)
{
	int argc = 0;
	char **argv = NULL;
	gst_init(&argc, &argv);
	nvdec_init_nvbufsurface();

	GstElementFactory *dec = gst_element_factory_find("nvv4l2decoder");
	GstElementFactory *conv = gst_element_factory_find("nvvidconv");
	if (dec && conv) {
		GstElementFactory *p264 = gst_element_factory_find("h264parse");
		GstElementFactory *p265 = gst_element_factory_find("h265parse");
		GstElementFactory *pvp9 = gst_element_factory_find("vp9parse");
		GstElementFactory *pav1 = gst_element_factory_find("av1parse");
		if (p264) { g_caps_mask |= XNUDRM_NVDEC_CAP_H264; gst_object_unref(p264); }
		if (p265) { g_caps_mask |= XNUDRM_NVDEC_CAP_HEVC; gst_object_unref(p265); }
		if (pvp9) { g_caps_mask |= XNUDRM_NVDEC_CAP_VP9; gst_object_unref(pvp9); }
		if (pav1) { g_caps_mask |= XNUDRM_NVDEC_CAP_AV1; gst_object_unref(pav1); }
	}
	if (dec) gst_object_unref(dec);
	if (conv) gst_object_unref(conv);

	fprintf(stderr, "xnudrmd-nvdec: caps=0x%x (H264=%d HEVC=%d VP9=%d AV1=%d) mode=%s conv_hw=%d shm=%uMiB\n",
	    g_caps_mask,
	    !!(g_caps_mask & XNUDRM_NVDEC_CAP_H264),
	    !!(g_caps_mask & XNUDRM_NVDEC_CAP_HEVC),
	    !!(g_caps_mask & XNUDRM_NVDEC_CAP_VP9),
	    !!(g_caps_mask & XNUDRM_NVDEC_CAP_AV1),
	    g_nvmm_direct ? "nvmm_direct" : "sysmem_fallback",
	    g_conv_compute_hw,
	    XNUDRM_NVDEC_SHM_SIZE >> 20);
}

static void ensure_init(void)
{
	pthread_once(&g_gst_once, nvdec_gst_init_once);
	pthread_mutex_lock(&g_tbl_mu);
	if (!g_sess_inited) {
		pthread_condattr_t cattr;
		pthread_condattr_init(&cattr);
		pthread_condattr_setclock(&cattr, CLOCK_MONOTONIC);
		for (int i = 0; i < NVDEC_MAX_SESSIONS; i++) {
			pthread_mutex_init(&g_sess[i].mu, NULL);
			pthread_mutex_init(&g_sess[i].ring_mu, NULL);
			pthread_cond_init(&g_sess[i].ring_ready_cv, &cattr);
			pthread_cond_init(&g_sess[i].ring_free_cv, &cattr);
		}
		pthread_condattr_destroy(&cattr);
		g_sess_inited = 1;
	}
	pthread_mutex_unlock(&g_tbl_mu);
}

static uint32_t codec_cap_bit(uint32_t fourcc)
{
	switch (fourcc) {
	case XNUDRM_NVDEC_CODEC_H264: return XNUDRM_NVDEC_CAP_H264;
	case XNUDRM_NVDEC_CODEC_HEVC: return XNUDRM_NVDEC_CAP_HEVC;
	case XNUDRM_NVDEC_CODEC_VP9:  return XNUDRM_NVDEC_CAP_VP9;
	case XNUDRM_NVDEC_CODEC_AV1:  return XNUDRM_NVDEC_CAP_AV1;
	default: return 0;
	}
}

static void set_prop_bool_if_exists(GObject *obj, const char *name, gboolean val)
{
	if (obj && g_object_class_find_property(G_OBJECT_GET_CLASS(obj), name))
		g_object_set(obj, name, val, NULL);
}

static void set_prop_uint_if_exists(GObject *obj, const char *name, guint val)
{
	if (obj && g_object_class_find_property(G_OBJECT_GET_CLASS(obj), name))
		g_object_set(obj, name, val, NULL);
}

static void set_prop_enum_if_exists(GObject *obj, const char *name, gint val)
{
	if (obj && g_object_class_find_property(G_OBJECT_GET_CLASS(obj), name))
		g_object_set(obj, name, val, NULL);
}

static void ring_reset_locked(struct nvdec_session *s)
{
	s->ring_abort = 0;
	s->ring_eos = 0;
	s->ring_num_slots = 0;
	s->ring_slot_bytes = 0;
	s->ring_w = 0;
	s->ring_h = 0;
	s->ready_head = 0;
	s->ready_tail = 0;
	s->ready_count = 0;
	memset(s->slots, 0, sizeof(s->slots));
}

static int ring_any_busy_locked(const struct nvdec_session *s)
{
	for (uint32_t i = 0; i < s->ring_num_slots; i++) {
		if (s->slots[i].state != SLOT_FREE)
			return 1;
	}
	return 0;
}

static void copy_nv12_planes(uint8_t *dst_y, uint32_t dst_y_stride,
    uint8_t *dst_uv, uint32_t dst_uv_stride,
    const uint8_t *src_y, uint32_t src_y_stride,
    const uint8_t *src_uv, uint32_t src_uv_stride,
    uint32_t w, uint32_t h)
{
	uint32_t uv_h = (h + 1u) / 2u;
	uint32_t uv_w = (w + 1u) & ~1u;

	if (dst_y_stride == src_y_stride) {
		memcpy(dst_y, src_y, (size_t)dst_y_stride * h);
	} else {
		for (uint32_t row = 0; row < h; row++)
			memcpy(dst_y + (size_t)row * dst_y_stride, src_y + (size_t)row * src_y_stride, w);
	}

	if (dst_uv_stride == src_uv_stride) {
		memcpy(dst_uv, src_uv, (size_t)dst_uv_stride * uv_h);
	} else {
		for (uint32_t row = 0; row < uv_h; row++)
			memcpy(dst_uv + (size_t)row * dst_uv_stride, src_uv + (size_t)row * src_uv_stride, uv_w);
	}
}

#ifdef XNUDRM_HAVE_NVBUFSURFACE_HDR
static int is_nv12_8bit_color_format(NvBufSurfaceColorFormat cf)
{
	switch (cf) {
	case NVBUF_COLOR_FORMAT_NV12:
	case NVBUF_COLOR_FORMAT_NV12_ER:
	case NVBUF_COLOR_FORMAT_NV12_709:
	case NVBUF_COLOR_FORMAT_NV12_709_ER:
	case NVBUF_COLOR_FORMAT_NV12_2020:
		return 1;
	default:
		return 0;
	}
}

static void destroy_pl_surf(struct nvdec_session *s)
{
	if (s->pl_surf) {
		if (s->pl_surf_mapped) {
			g_nvbuf_unmap(s->pl_surf, 0, -1);
			s->pl_surf_mapped = 0;
		}
		g_nvbuf_destroy(s->pl_surf);
		s->pl_surf = NULL;
	}
	s->pl_surf_w = 0;
	s->pl_surf_h = 0;
}

static int ensure_pl_surf(struct nvdec_session *s, uint32_t w, uint32_t h,
    NvBufSurfaceMemType want_memtype, NvBufSurfaceColorFormat want_cf,
    NvBufSurfTransform_Compute cmode)
{
	if (s->pl_surf && s->pl_surf_w == w && s->pl_surf_h == h &&
	    s->pl_surf_memtype == want_memtype && s->pl_surf_cf == want_cf) {
		return 0;
	}
	destroy_pl_surf(s);

	NvBufSurfaceCreateParams cp;
	memset(&cp, 0, sizeof(cp));
	cp.gpuId = 0;
	cp.width = w;
	cp.height = h;
	cp.isContiguous = false;
	cp.colorFormat = want_cf;
	cp.layout = NVBUF_LAYOUT_PITCH;
	cp.memType = want_memtype;

	if (g_nvbuf_create(&s->pl_surf, 1, &cp) != 0 || !s->pl_surf) {
		s->pl_surf = NULL;
		return -1;
	}
	if (want_memtype == NVBUF_MEM_SURFACE_ARRAY || want_memtype == NVBUF_MEM_HANDLE ||
	    want_memtype == NVBUF_MEM_DEFAULT) {
		if (g_nvbuf_map(s->pl_surf, 0, -1, NVBUF_MAP_READ) != 0) {
			destroy_pl_surf(s);
			return -1;
		}
		s->pl_surf_mapped = 1;
	}
	NvBufSurfTransformConfigParams cfg;
	memset(&cfg, 0, sizeof(cfg));
	cfg.compute_mode = cmode;
	cfg.gpu_id = 0;
	g_nvbuf_xform_set(&cfg);

	s->pl_surf_w = w;
	s->pl_surf_h = h;
	s->pl_surf_memtype = want_memtype;
	s->pl_surf_cf = want_cf;
	return 0;
}
#endif

static int copy_sample_into_shm_slot(struct nvdec_session *s, GstSample *sample,
    uint32_t slot_idx, size_t slot_off, size_t slot_cap, struct nvdec_ring_slot *meta)
{
	GstCaps *caps = gst_sample_get_caps(sample);
	GstBuffer *buf = gst_sample_get_buffer(sample);
	GstVideoInfo vinfo;

	if (!caps || !buf || !gst_video_info_from_caps(&vinfo, caps))
		return -1;

	uint32_t w = (uint32_t)GST_VIDEO_INFO_WIDTH(&vinfo);
	uint32_t h = (uint32_t)GST_VIDEO_INFO_HEIGHT(&vinfo);
	uint32_t dst_y_stride = (w + 63u) & ~63u;
	uint32_t dst_uv_stride = (w + 63u) & ~63u;
	uint32_t uv_h = (h + 1u) / 2u;
	size_t y_bytes = (size_t)dst_y_stride * h;
	size_t uv_bytes = (size_t)dst_uv_stride * uv_h;

	if (y_bytes + uv_bytes > slot_cap || slot_off + y_bytes + uv_bytes > s->shm_size)
		return -1;

	uint8_t *dst_y = s->shm_va + slot_off;
	uint8_t *dst_uv = dst_y + y_bytes;
	uint32_t used_src_y_stride = 0;
	int copied_via_nvmm = 0;

#ifdef XNUDRM_HAVE_NVBUFSURFACE_HDR
	if (s->use_nvmm && g_nvmm_direct) {
		GstMapInfo map;
		if (gst_buffer_map(buf, &map, GST_MAP_READ)) {
			if (map.size >= sizeof(NvBufSurface)) {
				NvBufSurface *surf = (NvBufSurface *)map.data;
				if (surf && surf->surfaceList && surf->numFilled > 0) {
					NvBufSurfaceParams *sp = &surf->surfaceList[0];
					const uint8_t *src_y = NULL;
					const uint8_t *src_uv = NULL;
					uint32_t src_y_stride = 0;
					uint32_t src_uv_stride = 0;
					uint32_t src_w = sp->width;
					uint32_t src_h = sp->height;
					int need_unmap = 0;
					const char *path_name = "nvmm_direct";

					/* Fast path 0: already pitch-linear 8-bit NV12 in CPU-accessible memory (zero VIC/GPU transform!). */
					if (sp->layout == NVBUF_LAYOUT_PITCH &&
					    is_nv12_8bit_color_format(sp->colorFormat) &&
					    sp->planeParams.num_planes >= 2) {
						if (surf->memType == NVBUF_MEM_CUDA_PINNED ||
						    surf->memType == NVBUF_MEM_CUDA_UNIFIED ||
						    surf->memType == NVBUF_MEM_SYSTEM) {
							if (sp->dataPtr) {
								src_y = (const uint8_t *)sp->dataPtr + sp->planeParams.offset[0];
								src_uv = (const uint8_t *)sp->dataPtr + sp->planeParams.offset[1];
								src_y_stride = sp->planeParams.pitch[0];
								src_uv_stride = sp->planeParams.pitch[1];
								path_name = "nvmm_zero_xform_pinned";
							}
						} else if (surf->memType == NVBUF_MEM_SURFACE_ARRAY ||
						    surf->memType == NVBUF_MEM_HANDLE) {
							if (g_nvbuf_map(surf, 0, -1, NVBUF_MAP_READ) == 0) {
								need_unmap = 1;
								g_nvbuf_sync_cpu(surf, 0, -1);
								src_y = (const uint8_t *)sp->mappedAddr.addr[0];
								src_uv = (const uint8_t *)sp->mappedAddr.addr[1];
								src_y_stride = sp->planeParams.pitch[0];
								src_uv_stride = sp->planeParams.pitch[1];
								path_name = "nvmm_zero_xform_sa";
							}
						}
					}

					/* Fast path 1: hardware BL->PL / 10b->8b NvBufSurfTransform into persistent mapped PL surface. */
					if (!src_y || !src_uv) {
						int is_cuda_src = (surf->memType == NVBUF_MEM_CUDA_DEVICE ||
						    surf->memType == NVBUF_MEM_CUDA_PINNED ||
						    surf->memType == NVBUF_MEM_CUDA_UNIFIED ||
						    surf->memType == NVBUF_MEM_CUDA_ARRAY);
						int use_gpu = (is_cuda_src || g_conv_compute_hw == 1);
						NvBufSurfaceMemType dst_mt = use_gpu ?
						    NVBUF_MEM_CUDA_PINNED : NVBUF_MEM_SURFACE_ARRAY;
						NvBufSurfTransform_Compute cmode = use_gpu ?
						    NvBufSurfTransformCompute_GPU : NvBufSurfTransformCompute_VIC;
						NvBufSurfaceColorFormat dst_cf =
						    (vinfo.colorimetry.range == GST_VIDEO_COLOR_RANGE_0_255) ?
						    NVBUF_COLOR_FORMAT_NV12_ER : NVBUF_COLOR_FORMAT_NV12;

						if (ensure_pl_surf(s, w, h, dst_mt, dst_cf, cmode) != 0 && use_gpu && !is_cuda_src) {
							/* Graceful fallback to VIC SurfaceArray if CUDA_PINNED allocation fails. */
							use_gpu = 0;
							dst_mt = NVBUF_MEM_SURFACE_ARRAY;
							cmode = NvBufSurfTransformCompute_VIC;
							(void)ensure_pl_surf(s, w, h, dst_mt, dst_cf, cmode);
						}

						if (s->pl_surf) {
							s->pl_surf->numFilled = 1;
							NvBufSurfTransformParams tp;
							memset(&tp, 0, sizeof(tp));
							tp.transform_flag = 0;
							tp.transform_flip = NvBufSurfTransform_None;
							tp.transform_filter = NvBufSurfTransformInter_Nearest;

							uint64_t xf_t0 = nvdec_now_ns();
							if (g_nvbuf_xform(surf, s->pl_surf, &tp) == NvBufSurfTransformError_Success) {
								NvBufSurfaceParams *dp = &s->pl_surf->surfaceList[0];
								if (s->pl_surf_mapped) {
									g_nvbuf_sync_cpu(s->pl_surf, 0, -1);
									src_y = (const uint8_t *)dp->mappedAddr.addr[0];
									src_uv = (const uint8_t *)dp->mappedAddr.addr[1];
								} else if (dp->dataPtr) {
									src_y = (const uint8_t *)dp->dataPtr + dp->planeParams.offset[0];
									src_uv = (const uint8_t *)dp->dataPtr + dp->planeParams.offset[1];
								}
								src_y_stride = dp->planeParams.pitch[0];
								src_uv_stride = dp->planeParams.pitch[1];
								src_w = dp->width;
								src_h = dp->height;
								path_name = (s->pl_surf_memtype == NVBUF_MEM_CUDA_PINNED) ?
								    "nvmm_xform_gpu_pinned" : "nvmm_xform_vic_sa";
							}
							s->xform_ns += nvdec_now_ns() - xf_t0;
						}
					}

					uint32_t eff_w = (src_w < w) ? src_w : w;
					uint32_t eff_h = (src_h < h) ? src_h : h;
					uint32_t eff_uv_w = (eff_w + 1u) & ~1u;
					if (src_y && src_uv && src_y_stride >= eff_w && src_uv_stride >= eff_uv_w) {
						uint64_t cp_t0 = nvdec_now_ns();
						copy_nv12_planes(dst_y, dst_y_stride, dst_uv, dst_uv_stride,
						    src_y, src_y_stride, src_uv, src_uv_stride, eff_w, eff_h);
						s->copy_ns += nvdec_now_ns() - cp_t0;
						w = eff_w;
						h = eff_h;
						used_src_y_stride = src_y_stride;
						copied_via_nvmm = 1;
						if (!s->logged_first_frame) {
							s->logged_first_frame = 1;
							fprintf(stderr,
							    "xnudrmd-nvdec: session=%u active=%s %ux%u src_mt=%d src_layout=%d src_cf=%d pitch=%u dst_stride=%u bulk=%d slots=%u\n",
							    s->id, path_name, w, h, (int)surf->memType, (int)sp->layout,
							    (int)sp->colorFormat, src_y_stride, dst_y_stride,
							    (src_y_stride == dst_y_stride), s->ring_num_slots);
						}
					} else if (!s->logged_first_frame) {
						s->logged_first_frame = 1;
						fprintf(stderr,
						    "xnudrmd-nvdec: session=%u nvmm_direct copy failed (mt=%d layout=%d cf=%d planes=%u pitch=%u)\n",
						    s->id, (int)surf->memType, (int)sp->layout, (int)sp->colorFormat,
						    sp->planeParams.num_planes, src_y_stride);
					}

					if (need_unmap)
						g_nvbuf_unmap(surf, 0, -1);
				}
			}
			gst_buffer_unmap(buf, &map);
		}
		if (!copied_via_nvmm)
			return -1;
	}
#endif

	if (!copied_via_nvmm) {
		GstVideoFrame vframe;
		if (!gst_video_frame_map(&vframe, &vinfo, buf, GST_MAP_READ))
			return -1;

		w = (uint32_t)GST_VIDEO_FRAME_WIDTH(&vframe);
		h = (uint32_t)GST_VIDEO_FRAME_HEIGHT(&vframe);
		uint32_t src_y_stride = (uint32_t)GST_VIDEO_FRAME_PLANE_STRIDE(&vframe, 0);
		uint32_t src_uv_stride = (uint32_t)GST_VIDEO_FRAME_PLANE_STRIDE(&vframe, 1);
		const uint8_t *src_y = GST_VIDEO_FRAME_PLANE_DATA(&vframe, 0);
		const uint8_t *src_uv = GST_VIDEO_FRAME_PLANE_DATA(&vframe, 1);

		copy_nv12_planes(dst_y, dst_y_stride, dst_uv, dst_uv_stride,
		    src_y, src_y_stride, src_uv, src_uv_stride, w, h);
		used_src_y_stride = src_y_stride;
		gst_video_frame_unmap(&vframe);

		if (!s->logged_first_frame) {
			s->logged_first_frame = 1;
			fprintf(stderr,
			    "xnudrmd-nvdec: session=%u active=sysmem_fallback %ux%u src_stride=%u dst_stride=%u bulk=%d slots=%u\n",
			    s->id, w, h, used_src_y_stride, dst_y_stride,
			    (used_src_y_stride == dst_y_stride), s->ring_num_slots);
		}
	}

	GstClockTime pts = GST_BUFFER_PTS(buf);
	uint64_t fid = GST_CLOCK_TIME_IS_VALID(pts) ?
	    ((uint64_t)(pts + NVDEC_PTS_UNIT_NS / 2ULL) / NVDEC_PTS_UNIT_NS) : 0ULL;

	(void)slot_idx;
	meta->out_frame_id = fid;
	meta->out_pts_ns = (uint64_t)pts;
	meta->width = w;
	meta->height = h;
	meta->y_off = (uint32_t)slot_off;
	meta->y_stride = dst_y_stride;
	meta->uv_off = (uint32_t)(slot_off + y_bytes);
	meta->uv_stride = dst_uv_stride;
	meta->full_range = (vinfo.colorimetry.range == GST_VIDEO_COLOR_RANGE_0_255) ? 1u : 0u;
	return 0;
}

static struct nvdec_cb_ctx *nvdec_cb_ctx_new(struct nvdec_session *s)
{
	struct nvdec_cb_ctx *cb = calloc(1, sizeof(*cb));
	if (!cb)
		return NULL;
	pthread_mutex_init(&cb->mu, NULL);
	pthread_cond_init(&cb->drain_cv, NULL);
	cb->sess = s;
	atomic_init(&cb->refcnt, 2);
	return cb;
}

static void nvdec_cb_ctx_unref(gpointer data)
{
	struct nvdec_cb_ctx *cb = (struct nvdec_cb_ctx *)data;
	if (!cb)
		return;
	if (atomic_fetch_sub_explicit(&cb->refcnt, 1, memory_order_acq_rel) == 1) {
		pthread_cond_destroy(&cb->drain_cv);
		pthread_mutex_destroy(&cb->mu);
		free(cb);
	}
}

static uint32_t nvdec_teardown_timeout_ms(void)
{
	const char *v = getenv("XNUDRM_NVDEC_TEARDOWN_TIMEOUT_MS");
	if (!v || !*v)
		return 2000;
	long ms = strtol(v, NULL, 10);
	if (ms < 100)
		return 100;
	if (ms > 15000)
		return 15000;
	return (uint32_t)ms;
}

static GstFlowReturn on_appsink_new_sample(GstAppSink *sink, gpointer user_data)
{
	struct nvdec_cb_ctx *cb = (struct nvdec_cb_ctx *)user_data;
	if (!cb)
		return GST_FLOW_FLUSHING;
	pthread_mutex_lock(&cb->mu);
	if (cb->detached || !cb->sess) {
		pthread_mutex_unlock(&cb->mu);
		return GST_FLOW_FLUSHING;
	}
	struct nvdec_session *s = cb->sess;
	cb->in_flight++;
	pthread_mutex_unlock(&cb->mu);

	GstFlowReturn flow = GST_FLOW_OK;
	GstSample *sample = gst_app_sink_pull_sample(sink);
	if (!sample)
		goto out;

	GstCaps *caps = gst_sample_get_caps(sample);
	GstVideoInfo vinfo;
	if (!caps || !gst_video_info_from_caps(&vinfo, caps)) {
		gst_sample_unref(sample);
		goto out;
	}

	uint32_t w = (uint32_t)GST_VIDEO_INFO_WIDTH(&vinfo);
	uint32_t h = (uint32_t)GST_VIDEO_INFO_HEIGHT(&vinfo);
	uint32_t stride = (w + 63u) & ~63u;
	uint32_t uv_h = (h + 1u) / 2u;
	size_t frame_bytes = (size_t)stride * h + (size_t)stride * uv_h;
	size_t slot_bytes = (frame_bytes + 4095u) & ~(size_t)4095u;
	if (slot_bytes == 0 || slot_bytes > XNUDRM_NVDEC_FRAME_CAP) {
		gst_sample_unref(sample);
		goto out;
	}

	uint32_t want_slots = (uint32_t)(XNUDRM_NVDEC_FRAME_CAP / slot_bytes);
	if (want_slots < 1u) want_slots = 1u;
	if (want_slots > NVDEC_RING_MAX_SLOTS) want_slots = NVDEC_RING_MAX_SLOTS;

	pthread_mutex_lock(&s->ring_mu);
	if (s->ring_num_slots == 0 || s->ring_w != w || s->ring_h != h) {
		while (!s->ring_abort && ring_any_busy_locked(s))
			pthread_cond_wait(&s->ring_free_cv, &s->ring_mu);
		if (s->ring_abort) {
			pthread_mutex_unlock(&s->ring_mu);
			gst_sample_unref(sample);
			flow = GST_FLOW_FLUSHING;
			goto out;
		}
		s->ring_w = w;
		s->ring_h = h;
		s->ring_slot_bytes = slot_bytes;
		s->ring_num_slots = want_slots;
		s->ready_head = 0;
		s->ready_tail = 0;
		s->ready_count = 0;
		memset(s->slots, 0, sizeof(s->slots));
	}

	int slot_idx = -1;
	while (!s->ring_abort) {
		for (uint32_t i = 0; i < s->ring_num_slots; i++) {
			if (s->slots[i].state == SLOT_FREE) {
				slot_idx = (int)i;
				break;
			}
		}
		if (slot_idx >= 0)
			break;
		pthread_cond_wait(&s->ring_free_cv, &s->ring_mu);
	}
	if (s->ring_abort || slot_idx < 0) {
		pthread_mutex_unlock(&s->ring_mu);
		gst_sample_unref(sample);
		flow = GST_FLOW_FLUSHING;
		goto out;
	}

	s->slots[slot_idx].state = SLOT_WRITING;
	size_t slot_off = XNUDRM_NVDEC_FRAME_OFF + (size_t)slot_idx * s->ring_slot_bytes;
	size_t slot_cap = s->ring_slot_bytes;
	pthread_mutex_unlock(&s->ring_mu);

	struct nvdec_ring_slot meta = {0};
	int cr = copy_sample_into_shm_slot(s, sample, (uint32_t)slot_idx, slot_off, slot_cap, &meta);
	gst_sample_unref(sample);

	pthread_mutex_lock(&s->ring_mu);
	if (cr == 0 && !s->ring_abort) {
		meta.state = SLOT_READY;
		s->slots[slot_idx] = meta;
		s->ready_fifo[s->ready_tail] = (uint32_t)slot_idx;
		s->ready_tail = (s->ready_tail + 1u) % XNUDRM_NVDEC_MAX_SLOTS;
		s->ready_count++;
		s->frames_out++;
		atomic_fetch_add(&g_total_frames, 1);
		pthread_cond_signal(&s->ring_ready_cv);
	} else {
		s->slots[slot_idx].state = SLOT_FREE;
		pthread_cond_signal(&s->ring_free_cv);
	}
	pthread_mutex_unlock(&s->ring_mu);

out:
	pthread_mutex_lock(&cb->mu);
	if (--cb->in_flight == 0 && cb->detached)
		pthread_cond_broadcast(&cb->drain_cv);
	pthread_mutex_unlock(&cb->mu);
	return flow;
}

static void on_appsink_eos(GstAppSink *sink, gpointer user_data)
{
	(void)sink;
	struct nvdec_cb_ctx *cb = (struct nvdec_cb_ctx *)user_data;
	if (!cb)
		return;
	pthread_mutex_lock(&cb->mu);
	if (cb->detached || !cb->sess) {
		pthread_mutex_unlock(&cb->mu);
		return;
	}
	struct nvdec_session *s = cb->sess;
	cb->in_flight++;
	pthread_mutex_unlock(&cb->mu);

	pthread_mutex_lock(&s->ring_mu);
	s->ring_eos = 1;
	pthread_cond_broadcast(&s->ring_ready_cv);
	pthread_mutex_unlock(&s->ring_mu);

	pthread_mutex_lock(&cb->mu);
	if (--cb->in_flight == 0 && cb->detached)
		pthread_cond_broadcast(&cb->drain_cv);
	pthread_mutex_unlock(&cb->mu);
}

static void add_ns_monotonic(struct timespec *ts, uint64_t ns);

static void detach_pipeline_locked(struct nvdec_session *s, struct nvdec_detached_pipe *out)
{
	if (out)
		memset(out, 0, sizeof(*out));

	pthread_mutex_lock(&s->ring_mu);
	s->ring_abort = 1;
	pthread_cond_broadcast(&s->ring_free_cv);
	pthread_cond_broadcast(&s->ring_ready_cv);
	pthread_mutex_unlock(&s->ring_mu);

	struct nvdec_cb_ctx *cb = s->cb_ctx;
	if (cb) {
		pthread_mutex_lock(&cb->mu);
		cb->detached = 1;
		cb->sess = NULL;
		while (cb->in_flight > 0)
			pthread_cond_wait(&cb->drain_cv, &cb->mu);
		pthread_mutex_unlock(&cb->mu);
	}

	if (out) {
		out->pipeline = s->pipeline;
		out->appsrc = s->appsrc;
		out->dec = s->dec;
		out->appsink = s->appsink;
		out->cb_ctx = cb;
		out->sess_id = s->id;
	}
	s->pipeline = NULL;
	s->appsrc = NULL;
	s->dec = NULL;
	s->appsink = NULL;
	s->cb_ctx = NULL;

#ifdef XNUDRM_HAVE_NVBUFSURFACE_HDR
	destroy_pl_surf(s);
#endif

	pthread_mutex_lock(&s->ring_mu);
	ring_reset_locked(s);
	pthread_mutex_unlock(&s->ring_mu);

	s->draining = 0;
	s->flushed = 0;
	s->use_nvmm = 0;
	s->logged_first_frame = 0;
}

static void nvdec_run_detached_teardown(const struct nvdec_detached_pipe *dp)
{
	if (dp->appsrc) {
		gst_app_src_end_of_stream(GST_APP_SRC(dp->appsrc));
		GstPad *srcpad = gst_element_get_static_pad(dp->appsrc, "src");
		if (srcpad) {
			gst_pad_push_event(srcpad, gst_event_new_flush_start());
			gst_object_unref(srcpad);
		}
	}
	if (dp->dec)
		gst_element_send_event(dp->dec, gst_event_new_flush_start());
	if (dp->pipeline)
		gst_element_set_state(dp->pipeline, GST_STATE_NULL);
	if (dp->dec)
		gst_object_unref(dp->dec);
	if (dp->appsrc)
		gst_object_unref(dp->appsrc);
	if (dp->appsink)
		gst_object_unref(dp->appsink);
	if (dp->pipeline)
		gst_object_unref(dp->pipeline);
	nvdec_cb_ctx_unref(dp->cb_ctx);
}

struct nvdec_teardown_job {
	struct nvdec_detached_pipe dp;
	pthread_mutex_t mu;
	pthread_cond_t cv;
	int done;
	int caller_left;
};

static void *nvdec_teardown_thread(void *arg)
{
	struct nvdec_teardown_job *job = (struct nvdec_teardown_job *)arg;
	nvdec_run_detached_teardown(&job->dp);

	pthread_mutex_lock(&job->mu);
	job->done = 1;
	pthread_cond_signal(&job->cv);
	int do_free = job->caller_left;
	pthread_mutex_unlock(&job->mu);

	if (do_free) {
		pthread_cond_destroy(&job->cv);
		pthread_mutex_destroy(&job->mu);
		free(job);
	}
	return NULL;
}

/* Must be called with s->mu UNLOCKED so a stalled GStreamer element never blocks other operations or workers. */
static void teardown_detached_pipe(struct nvdec_detached_pipe *dp)
{
	if (!dp)
		return;
	if (!dp->pipeline) {
		if (dp->dec) gst_object_unref(dp->dec);
		if (dp->appsrc) gst_object_unref(dp->appsrc);
		if (dp->appsink) gst_object_unref(dp->appsink);
		nvdec_cb_ctx_unref(dp->cb_ctx);
		memset(dp, 0, sizeof(*dp));
		return;
	}

	struct nvdec_teardown_job *job = calloc(1, sizeof(*job));
	if (!job) {
		nvdec_run_detached_teardown(dp);
		memset(dp, 0, sizeof(*dp));
		return;
	}
	job->dp = *dp;
	memset(dp, 0, sizeof(*dp));

	pthread_mutex_init(&job->mu, NULL);
	pthread_condattr_t cattr;
	pthread_condattr_init(&cattr);
	pthread_condattr_setclock(&cattr, CLOCK_MONOTONIC);
	pthread_cond_init(&job->cv, &cattr);
	pthread_condattr_destroy(&cattr);

	pthread_attr_t tattr;
	pthread_attr_init(&tattr);
	pthread_attr_setdetachstate(&tattr, PTHREAD_CREATE_DETACHED);
	pthread_t tid;
	if (pthread_create(&tid, &tattr, nvdec_teardown_thread, job) != 0) {
		pthread_attr_destroy(&tattr);
		nvdec_run_detached_teardown(&job->dp);
		pthread_cond_destroy(&job->cv);
		pthread_mutex_destroy(&job->mu);
		free(job);
		return;
	}
	pthread_attr_destroy(&tattr);

	uint32_t timeout_ms = nvdec_teardown_timeout_ms();
	struct timespec deadline;
	add_ns_monotonic(&deadline, (uint64_t)timeout_ms * 1000000ULL);

	pthread_mutex_lock(&job->mu);
	while (!job->done) {
		if (pthread_cond_timedwait(&job->cv, &job->mu, &deadline) == ETIMEDOUT)
			break;
	}
	if (job->done) {
		pthread_mutex_unlock(&job->mu);
		pthread_cond_destroy(&job->cv);
		pthread_mutex_destroy(&job->mu);
		free(job);
	} else {
		fprintf(stderr, "xnudrmd-nvdec: WARNING session=%u pipeline teardown timed out after %u ms; detaching\n",
		    job->dp.sess_id, timeout_ms);
		job->caller_left = 1;
		pthread_mutex_unlock(&job->mu);
	}
}

static int build_pipeline_attempt_locked(struct nvdec_session *s, int try_nvmm)
{
	const char *parser_desc = NULL;
	const char *src_caps_str = NULL;
	const char *dec_caps_str = NULL;
	switch (s->codec_fourcc) {
	case XNUDRM_NVDEC_CODEC_H264:
		parser_desc = "h264parse";
		src_caps_str = "video/x-h264,stream-format=byte-stream,alignment=au";
		dec_caps_str = "video/x-h264,stream-format=byte-stream,alignment=au";
		break;
	case XNUDRM_NVDEC_CODEC_HEVC:
		parser_desc = "h265parse";
		src_caps_str = "video/x-h265,stream-format=byte-stream,alignment=au";
		dec_caps_str = "video/x-h265,stream-format=byte-stream,alignment=au";
		break;
	case XNUDRM_NVDEC_CODEC_VP9:
		parser_desc = "vp9parse";
		src_caps_str = "video/x-vp9";
		dec_caps_str = "video/x-vp9";
		break;
	case XNUDRM_NVDEC_CODEC_AV1:
		parser_desc = "av1parse";
		src_caps_str = "video/x-av1,stream-format=obu-stream,alignment=tu";
		dec_caps_str = "video/x-av1,stream-format=obu-stream,alignment=frame";
		break;
	default:
		return -EINVAL;
	}

	char desc[512];
	if (try_nvmm) {
		/* Direct NVMM path: bypass nvvidconv entirely (zero-xform on Thor pinned PL; persistent NvBufSurfTransform on Orin BL / 10-bit). */
		snprintf(desc, sizeof(desc),
		    "appsrc name=src is-live=false format=time block=false ! "
		    "%s ! %s ! nvv4l2decoder name=dec ! video/x-raw(memory:NVMM) ! "
		    "appsink name=sink sync=false emit-signals=false max-buffers=8 drop=false",
		    parser_desc, dec_caps_str);
	} else {
		snprintf(desc, sizeof(desc),
		    "appsrc name=src is-live=false format=time block=false ! "
		    "%s ! %s ! nvv4l2decoder name=dec ! nvvidconv name=conv ! video/x-raw,format=NV12 ! "
		    "appsink name=sink sync=false emit-signals=false max-buffers=8 drop=false",
		    parser_desc, dec_caps_str);
	}

	GError *err = NULL;
	GstElement *pipe = gst_parse_launch(desc, &err);
	if (!pipe || err) {
		fprintf(stderr, "xnudrmd-nvdec: gst_parse_launch failed (nvmm=%d, %s): %s\n",
		    try_nvmm, desc, err ? err->message : "unknown");
		if (err) g_error_free(err);
		if (pipe) gst_object_unref(pipe);
		return -ENODEV;
	}

	GstElement *src = gst_bin_get_by_name(GST_BIN(pipe), "src");
	GstElement *dec = gst_bin_get_by_name(GST_BIN(pipe), "dec");
	GstElement *conv = gst_bin_get_by_name(GST_BIN(pipe), "conv");
	GstElement *sink = gst_bin_get_by_name(GST_BIN(pipe), "sink");
	if (!src || !dec || !sink || (!try_nvmm && !conv)) {
		if (src) gst_object_unref(src);
		if (dec) gst_object_unref(dec);
		if (conv) gst_object_unref(conv);
		if (sink) gst_object_unref(sink);
		gst_object_unref(pipe);
		return -EIO;
	}

	/* Probe platform-specific nvv4l2decoder / nvvidconv properties dynamically (Thor vs Orin). */
	set_prop_bool_if_exists(G_OBJECT(dec), "disable-dpb", TRUE);
	set_prop_bool_if_exists(G_OBJECT(dec), "enable-max-performance", TRUE);
	set_prop_bool_if_exists(G_OBJECT(dec), "enable-full-frame", TRUE);
	set_prop_uint_if_exists(G_OBJECT(dec), "num-extra-surfaces", 4);
	set_prop_bool_if_exists(G_OBJECT(dec), "qos", FALSE);
	if (try_nvmm) {
		/* On Thor OpenRM, cudadec-memtype=1 (memtype_pinned) yields pitch-linear CPU-accessible NV12 directly from NVDEC! */
		set_prop_enum_if_exists(G_OBJECT(dec), "cudadec-memtype", 1);
	}

	if (conv) {
		set_prop_enum_if_exists(G_OBJECT(conv), "compute-hw", g_conv_compute_hw);
		set_prop_uint_if_exists(G_OBJECT(conv), "output-buffers", 6);
		set_prop_bool_if_exists(G_OBJECT(conv), "bl-output", FALSE);
		set_prop_bool_if_exists(G_OBJECT(conv), "qos", FALSE);
		gst_object_unref(conv);
	}

	GstCaps *src_caps = gst_caps_from_string(src_caps_str);
	if (src_caps) {
		gst_app_src_set_caps(GST_APP_SRC(src), src_caps);
		gst_caps_unref(src_caps);
	}
	gst_app_src_set_stream_type(GST_APP_SRC(src), GST_APP_STREAM_TYPE_STREAM);

	pthread_mutex_lock(&s->ring_mu);
	ring_reset_locked(s);
	pthread_mutex_unlock(&s->ring_mu);

	s->use_nvmm = try_nvmm;
	s->logged_first_frame = 0;

	struct nvdec_cb_ctx *cb_ctx = nvdec_cb_ctx_new(s);
	if (!cb_ctx) {
		gst_object_unref(dec);
		gst_object_unref(src);
		gst_object_unref(sink);
		gst_object_unref(pipe);
		s->use_nvmm = 0;
		return -ENOMEM;
	}
	GstAppSinkCallbacks cbs = {
		.eos = on_appsink_eos,
		.new_preroll = NULL,
		.new_sample = on_appsink_new_sample,
	};
	gst_app_sink_set_callbacks(GST_APP_SINK(sink), &cbs, cb_ctx, nvdec_cb_ctx_unref);

	if (gst_element_set_state(pipe, GST_STATE_PLAYING) == GST_STATE_CHANGE_FAILURE) {
		fprintf(stderr, "xnudrmd-nvdec: failed to set pipeline PLAYING (nvmm=%d) for 0x%x\n",
		    try_nvmm, s->codec_fourcc);
		pthread_mutex_lock(&cb_ctx->mu);
		cb_ctx->detached = 1;
		cb_ctx->sess = NULL;
		pthread_mutex_unlock(&cb_ctx->mu);
		gst_element_set_state(pipe, GST_STATE_NULL);
		gst_object_unref(dec);
		gst_object_unref(src);
		gst_object_unref(sink);
		gst_object_unref(pipe);
		nvdec_cb_ctx_unref(cb_ctx);
		s->use_nvmm = 0;
		return -EIO;
	}

	s->pipeline = pipe;
	s->appsrc = src;
	s->dec = dec;
	s->appsink = sink;
	s->cb_ctx = cb_ctx;
	s->draining = 0;
	s->flushed = 0;
	return 0;
}

static int build_pipeline_locked(struct nvdec_session *s)
{
	if (g_nvmm_direct) {
		int r = build_pipeline_attempt_locked(s, 1);
		if (r == 0)
			return 0;
		fprintf(stderr, "xnudrmd-nvdec: session=%u nvmm_direct pipeline failed (%d), falling back to sysmem\n",
		    s->id, r);
	}
	return build_pipeline_attempt_locked(s, 0);
}

static void maybe_free_session_slot_locked(struct nvdec_session *s, struct nvdec_detached_pipe *dp_out)
{
	if (!s->destroying || s->mapped)
		return;
	if (s->pipeline || s->appsrc || s->dec || s->appsink || s->cb_ctx) {
		detach_pipeline_locked(s, dp_out);
	} else {
		pthread_mutex_lock(&s->ring_mu);
		ring_reset_locked(s);
		pthread_mutex_unlock(&s->ring_mu);
	}
	if (s->pinned) {
		xnudrmd_unpin(s->shm_va);
		s->pinned = 0;
	}
	if (s->shm_va) {
		munmap(s->shm_va, s->shm_size);
		s->shm_va = NULL;
		s->shm_size = 0;
	}
	pthread_mutex_lock(&g_tbl_mu);
	if (s->in_use) {
		atomic_store_explicit(&s->owner_client, 0, memory_order_release);
		atomic_fetch_sub_explicit(&g_active_sessions, 1, memory_order_release);
	}
	s->in_use = 0;
	s->destroying = 0;
	s->client = 0;
	s->id = 0;
	s->handle = 0;
	pthread_mutex_unlock(&g_tbl_mu);
}

static struct nvdec_session *lookup_session(uint32_t client, uint32_t session_id, int lock_it)
{
	if (session_id == 0 || session_id > NVDEC_MAX_SESSIONS)
		return NULL;
	struct nvdec_session *s = &g_sess[session_id - 1];
	if (lock_it)
		pthread_mutex_lock(&s->mu);
	if (!s->in_use || s->destroying || s->client != client || s->id != session_id) {
		if (lock_it)
			pthread_mutex_unlock(&s->mu);
		return NULL;
	}
	return s;
}

static void ring_release_slots_locked(struct nvdec_session *s, uint32_t flags, uint32_t rel_mask)
{
	int freed = 0;
	if (flags & XNUDRM_NVDEC_FLAG_RING_SLOTS) {
		uint32_t m = XNUDRM_NVDEC_RELEASE_MASK(rel_mask);
		for (uint32_t i = 0; i < s->ring_num_slots; i++) {
			if ((m & (1u << i)) && s->slots[i].state == SLOT_IN_GUEST) {
				s->slots[i].state = SLOT_FREE;
				freed = 1;
			}
		}
	} else {
		/* Legacy v1 client: any previously delivered slot is implicitly released on next call. */
		for (uint32_t i = 0; i < s->ring_num_slots; i++) {
			if (s->slots[i].state == SLOT_IN_GUEST) {
				s->slots[i].state = SLOT_FREE;
				freed = 1;
			}
		}
	}
	if (freed)
		pthread_cond_broadcast(&s->ring_free_cv);
}

static void add_ns_monotonic(struct timespec *ts, uint64_t ns)
{
	clock_gettime(CLOCK_MONOTONIC, ts);
	ts->tv_sec += (time_t)(ns / 1000000000ULL);
	ts->tv_nsec += (long)(ns % 1000000000ULL);
	if (ts->tv_nsec >= 1000000000L) {
		ts->tv_sec += 1;
		ts->tv_nsec -= 1000000000L;
	}
}

static void pop_ready_to_reply(struct nvdec_session *s, struct xnudrm_nvdec_decode *d, uint64_t timeout_ns)
{
	uint32_t in_flags = d->flags;
	uint32_t in_rel = d->reserved;

	d->has_frame = 0;
	d->more_frames = 0;
	d->reserved = 0;

	pthread_mutex_lock(&s->ring_mu);
	ring_release_slots_locked(s, in_flags, in_rel);

	if (s->ready_count == 0 && timeout_ns > 0 && !s->ring_eos && !s->ring_abort) {
		struct timespec deadline;
		add_ns_monotonic(&deadline, timeout_ns);
		while (s->ready_count == 0 && !s->ring_eos && !s->ring_abort) {
			int w = pthread_cond_timedwait(&s->ring_ready_cv, &s->ring_mu, &deadline);
			if (w == ETIMEDOUT)
				break;
		}
	}

	if (s->ready_count > 0) {
		uint32_t idx = s->ready_fifo[s->ready_head];
		s->ready_head = (s->ready_head + 1u) % XNUDRM_NVDEC_MAX_SLOTS;
		s->ready_count--;

		struct nvdec_ring_slot *sl = &s->slots[idx];
		sl->state = SLOT_IN_GUEST;
		d->has_frame = 1;
		d->out_frame_id = sl->out_frame_id;
		d->out_pts_ns = sl->out_pts_ns;
		d->width = sl->width;
		d->height = sl->height;
		d->y_off = sl->y_off;
		d->y_stride = sl->y_stride;
		d->uv_off = sl->uv_off;
		d->uv_stride = sl->uv_stride;
		d->full_range = sl->full_range;
		d->reserved = idx;
		d->more_frames = (s->ready_count > 0) ? 1u : 0u;
	}

	if (s->draining && !s->ring_eos)
		d->more_frames = 1;

	pthread_mutex_unlock(&s->ring_mu);
}

int xnudrmd_nvdec_is_ioctl(uint32_t nr)
{
	return nr >= XNUDRM_NVDEC_IOCTL_CAPS && nr <= XNUDRM_NVDEC_IOCTL_FLUSH;
}

int xnudrmd_nvdec_ioctl(uint32_t client, uint32_t nr, uint8_t *payload, uint32_t plen)
{
	ensure_init();

	switch (nr) {
	case XNUDRM_NVDEC_IOCTL_CAPS: {
		if (plen < sizeof(struct xnudrm_nvdec_caps))
			return -EINVAL;
		struct xnudrm_nvdec_caps *c = (void *)payload;
		uint64_t active = 0;
		pthread_mutex_lock(&g_tbl_mu);
		for (int i = 0; i < NVDEC_MAX_SESSIONS; i++)
			if (g_sess[i].in_use && !g_sess[i].destroying) active++;
		pthread_mutex_unlock(&g_tbl_mu);
		*c = (struct xnudrm_nvdec_caps){
			.version = XNUDRM_NVDEC_VERSION,
			.codecs = g_caps_mask,
			.max_width = 4096,
			.max_height = 2160,
			.total_frames = (uint64_t)atomic_load(&g_total_frames),
			.active_sessions = active,
		};
		return 0;
	}

	case XNUDRM_NVDEC_IOCTL_CREATE: {
		if (plen < sizeof(struct xnudrm_nvdec_create))
			return -EINVAL;
		struct xnudrm_nvdec_create *cr = (void *)payload;
		uint32_t bit = codec_cap_bit(cr->codec_fourcc);
		if (!bit || !(g_caps_mask & bit))
			return -ENOTSUP;

		int slot = -1;
		pthread_mutex_lock(&g_tbl_mu);
		for (int i = 0; i < NVDEC_MAX_SESSIONS; i++) {
			if (!g_sess[i].in_use) {
				slot = i;
				g_sess[i].in_use = 1;
				g_sess[i].destroying = 0;
				g_sess[i].mapped = 0;
				g_sess[i].client = client;
				atomic_store_explicit(&g_sess[i].owner_client, client, memory_order_release);
				atomic_fetch_add_explicit(&g_active_sessions, 1, memory_order_release);
				g_sess[i].id = (uint32_t)(i + 1);
				g_sess[i].handle = XNUDRM_NVDEC_HANDLE_BASE + (uint32_t)i;
				g_sess[i].codec_fourcc = cr->codec_fourcc;
				g_sess[i].width = cr->width;
				g_sess[i].height = cr->height;
				g_sess[i].frames_in = 0;
				g_sess[i].frames_out = 0;
				g_sess[i].xform_ns = 0;
				g_sess[i].copy_ns = 0;
				break;
			}
		}
		pthread_mutex_unlock(&g_tbl_mu);
		if (slot < 0)
			return -ENOSPC;

		struct nvdec_session *s = &g_sess[slot];
		pthread_mutex_lock(&s->mu);
		void *va = mmap(NULL, XNUDRM_NVDEC_SHM_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
		if (va == MAP_FAILED) {
			struct nvdec_detached_pipe dp = {0};
			s->destroying = 1;
			maybe_free_session_slot_locked(s, &dp);
			pthread_mutex_unlock(&s->mu);
			teardown_detached_pipe(&dp);
			return -ENOMEM;
		}
#ifdef MADV_HUGEPAGE
		(void)madvise(va, XNUDRM_NVDEC_SHM_SIZE, MADV_HUGEPAGE);
#endif
		s->shm_va = (uint8_t *)va;
		s->shm_size = XNUDRM_NVDEC_SHM_SIZE;

		int r = build_pipeline_locked(s);
		if (r) {
			struct nvdec_detached_pipe dp = {0};
			s->destroying = 1;
			maybe_free_session_slot_locked(s, &dp);
			pthread_mutex_unlock(&s->mu);
			teardown_detached_pipe(&dp);
			return r;
		}

		cr->session_id = s->id;
		cr->shm_handle = s->handle;
		cr->shm_size = s->shm_size;
		if (verbose) {
			fprintf(stderr, "xnudrmd-nvdec: create session=%u client=%u codec=0x%x %ux%u handle=0x%x nvmm=%d\n",
			    s->id, client, cr->codec_fourcc, cr->width, cr->height, s->handle, s->use_nvmm);
		}
		pthread_mutex_unlock(&s->mu);
		return 0;
	}

	case XNUDRM_NVDEC_IOCTL_DESTROY: {
		if (plen < sizeof(struct xnudrm_nvdec_destroy))
			return -EINVAL;
		struct xnudrm_nvdec_destroy *ds = (void *)payload;
		struct nvdec_session *s = lookup_session(client, ds->session_id, 1);
		if (!s)
			return -ENOENT;
		struct nvdec_detached_pipe dp = {0};
		detach_pipeline_locked(s, &dp);
		if (verbose || s->frames_out > 0) {
			fprintf(stderr, "xnudrmd-nvdec: destroy session=%u codec=0x%x in=%llu out=%llu xform_ms=%.2f copy_ms=%.2f\n",
			    s->id, s->codec_fourcc, (unsigned long long)s->frames_in,
			    (unsigned long long)s->frames_out,
			    (double)s->xform_ns / 1e6, (double)s->copy_ns / 1e6);
		}
		s->destroying = 1;
		maybe_free_session_slot_locked(s, &dp);
		pthread_mutex_unlock(&s->mu);
		teardown_detached_pipe(&dp);
		return 0;
	}

	case XNUDRM_NVDEC_IOCTL_DECODE: {
		if (plen < sizeof(struct xnudrm_nvdec_decode))
			return -EINVAL;
		struct xnudrm_nvdec_decode *d = (void *)payload;
		struct nvdec_session *s = lookup_session(client, d->session_id, 1);
		if (!s)
			return -ENOENT;

		if (d->bitstream_off >= XNUDRM_NVDEC_BITSTREAM_CAP ||
		    d->bitstream_len > XNUDRM_NVDEC_BITSTREAM_CAP - d->bitstream_off) {
			pthread_mutex_unlock(&s->mu);
			return -EINVAL;
		}

		if ((d->flags & XNUDRM_NVDEC_FLAG_RESET) || s->flushed) {
			struct nvdec_detached_pipe dp = {0};
			detach_pipeline_locked(s, &dp);
			pthread_mutex_unlock(&s->mu);
			teardown_detached_pipe(&dp);
			pthread_mutex_lock(&s->mu);
			if (!s->in_use || s->destroying || s->client != client) {
				pthread_mutex_unlock(&s->mu);
				return -ENOENT;
			}
			int rr = build_pipeline_locked(s);
			if (rr) {
				pthread_mutex_unlock(&s->mu);
				return rr;
			}
		}

		/* Release any completed guest slots BEFORE pushing so the background appsink thread can proceed. */
		pthread_mutex_lock(&s->ring_mu);
		ring_release_slots_locked(s, d->flags, d->reserved);
		pthread_mutex_unlock(&s->ring_mu);
		d->reserved = 0;

		int pushed_ok = 1;
		if (d->bitstream_len > 0) {
			/* Append trailing delimiter (AUD for H.264/HEVC, Temporal Delimiter OBU for AV1) so parsers flush immediately. */
			static const uint8_t h264_aud[6] = { 0x00, 0x00, 0x00, 0x01, 0x09, 0xF0 };
			static const uint8_t hevc_aud[7] = { 0x00, 0x00, 0x00, 0x01, 0x46, 0x01, 0x50 };
			static const uint8_t av1_td[2]   = { 0x12, 0x00 };
			const uint8_t *delim = NULL;
			size_t delim_len = 0;
			if (s->codec_fourcc == XNUDRM_NVDEC_CODEC_H264) {
				delim = h264_aud;
				delim_len = sizeof(h264_aud);
			} else if (s->codec_fourcc == XNUDRM_NVDEC_CODEC_HEVC) {
				delim = hevc_aud;
				delim_len = sizeof(hevc_aud);
			} else if (s->codec_fourcc == XNUDRM_NVDEC_CODEC_AV1) {
				const uint8_t *bs = s->shm_va + d->bitstream_off;
				if (d->bitstream_len < 2 || bs[d->bitstream_len - 2] != 0x12 || bs[d->bitstream_len - 1] != 0x00) {
					delim = av1_td;
					delim_len = sizeof(av1_td);
				}
			}

			GstBuffer *buf = gst_buffer_new_allocate(NULL, d->bitstream_len + delim_len, NULL);
			if (!buf) {
				pthread_mutex_unlock(&s->mu);
				return -ENOMEM;
			}
			GstMapInfo mi;
			if (gst_buffer_map(buf, &mi, GST_MAP_WRITE)) {
				memcpy(mi.data, s->shm_va + d->bitstream_off, d->bitstream_len);
				if (delim_len > 0)
					memcpy(mi.data + d->bitstream_len, delim, delim_len);
				gst_buffer_unmap(buf, &mi);
			} else {
				gst_buffer_fill(buf, 0, s->shm_va + d->bitstream_off, d->bitstream_len);
				if (delim_len > 0)
					gst_buffer_fill(buf, d->bitstream_len, delim, delim_len);
			}
			GST_BUFFER_PTS(buf) = (GstClockTime)(d->frame_id * NVDEC_PTS_UNIT_NS);
			GST_BUFFER_DTS(buf) = GST_CLOCK_TIME_NONE;
			GstFlowReturn flow = gst_app_src_push_buffer(GST_APP_SRC(s->appsrc), buf);
			if (flow != GST_FLOW_OK)
				pushed_ok = 0;
			else
				s->frames_in++;
		}

		if (!pushed_ok) {
			pthread_mutex_unlock(&s->mu);
			return -EIO;
		}

		/* Async decode returns immediately (0ms); sync decode wakes via condvar capped <=30ms. */
		uint64_t wait_ns = (d->flags & XNUDRM_NVDEC_FLAG_SYNC) ? (30ULL * GST_MSECOND) : 0ULL;
		pop_ready_to_reply(s, d, wait_ns);
		pthread_mutex_unlock(&s->mu);
		return 0;
	}

	case XNUDRM_NVDEC_IOCTL_PULL: {
		if (plen < sizeof(struct xnudrm_nvdec_decode))
			return -EINVAL;
		struct xnudrm_nvdec_decode *d = (void *)payload;
		struct nvdec_session *s = lookup_session(client, d->session_id, 1);
		if (!s)
			return -ENOENT;
		uint64_t wait_ns = (s->draining || (d->flags & XNUDRM_NVDEC_FLAG_WAIT)) ? (25ULL * GST_MSECOND) : 0ULL;
		pop_ready_to_reply(s, d, wait_ns);
		pthread_mutex_unlock(&s->mu);
		return 0;
	}

	case XNUDRM_NVDEC_IOCTL_FLUSH: {
		if (plen < sizeof(struct xnudrm_nvdec_decode))
			return -EINVAL;
		struct xnudrm_nvdec_decode *d = (void *)payload;
		struct nvdec_session *s = lookup_session(client, d->session_id, 1);
		if (!s)
			return -ENOENT;
		if (!s->flushed && s->appsrc) {
			gst_app_src_end_of_stream(GST_APP_SRC(s->appsrc));
			s->flushed = 1;
			s->draining = 1;
		}
		pop_ready_to_reply(s, d, 25ULL * GST_MSECOND);
		pthread_mutex_unlock(&s->mu);
		return 0;
	}

	default:
		return -ENOTTY;
	}
}

int xnudrmd_nvdec_map(uint32_t client, uint64_t handle, uint64_t size,
    uint8_t *out, uint32_t rcap, uint32_t *outlen, uint64_t *map_id)
{
	ensure_init();
	if (handle < XNUDRM_NVDEC_HANDLE_BASE || handle >= XNUDRM_NVDEC_HANDLE_BASE + NVDEC_MAX_SESSIONS)
		return -EINVAL;
	uint32_t idx = (uint32_t)(handle - XNUDRM_NVDEC_HANDLE_BASE);
	struct nvdec_session *s = &g_sess[idx];

	pthread_mutex_lock(&s->mu);
	if (!s->in_use || s->destroying || s->client != client || !s->shm_va) {
		pthread_mutex_unlock(&s->mu);
		return -ENOENT;
	}
	if (size == 0 || size > s->shm_size) {
		pthread_mutex_unlock(&s->mu);
		return -EINVAL;
	}
	if (s->mapped) {
		pthread_mutex_unlock(&s->mu);
		return -EBUSY;
	}

	size_t aligned_len = (size + 4095ULL) & ~(size_t)4095ULL;
	/* Write-fault anonymous pages (allocating writable THP/pages instead of zero page) before pinning. */
	for (size_t off = 0; off < aligned_len; off += 4096)
		*(volatile uint8_t *)(s->shm_va + off) = 0;

	if (!s->pinned) {
		int pr = xnudrmd_pin(s->shm_va, aligned_len);
		if (pr) {
			pthread_mutex_unlock(&s->mu);
			return pr;
		}
		s->pinned = 1;
	}

	uint32_t nr = 0;
	int rr = xnudrmd_ranges(s->shm_va, aligned_len, (struct xnudrm_range *)out, rcap, 1, &nr);
	if (rr) {
		xnudrmd_unpin(s->shm_va);
		s->pinned = 0;
		pthread_mutex_unlock(&s->mu);
		return rr;
	}

	s->mapped = 1;
	*map_id = XNUDRM_NVDEC_HANDLE_BASE + idx;
	*outlen = nr * (uint32_t)sizeof(struct xnudrm_range);
	if (verbose) {
		fprintf(stderr, "xnudrmd-nvdec: map session=%u size=%zu nr=%u map_id=0x%llx\n",
		    s->id, aligned_len, nr, (unsigned long long)*map_id);
	}
	pthread_mutex_unlock(&s->mu);
	return 0;
}

int xnudrmd_nvdec_unmap(uint32_t client, uint64_t map_id)
{
	ensure_init();
	if (map_id < XNUDRM_NVDEC_HANDLE_BASE || map_id >= XNUDRM_NVDEC_HANDLE_BASE + NVDEC_MAX_SESSIONS)
		return -EINVAL;
	uint32_t idx = (uint32_t)(map_id - XNUDRM_NVDEC_HANDLE_BASE);
	struct nvdec_session *s = &g_sess[idx];

	pthread_mutex_lock(&s->mu);
	if (!s->in_use || s->client != client || !s->mapped) {
		pthread_mutex_unlock(&s->mu);
		return -EINVAL;
	}
	s->mapped = 0;
	if (s->pinned) {
		xnudrmd_unpin(s->shm_va);
		s->pinned = 0;
	}
	struct nvdec_detached_pipe dp = {0};
	maybe_free_session_slot_locked(s, &dp);
	pthread_mutex_unlock(&s->mu);
	teardown_detached_pipe(&dp);
	return 0;
}

void xnudrmd_nvdec_drop_client(uint32_t client)
{
	ensure_init();
	if (atomic_load_explicit(&g_active_sessions, memory_order_acquire) == 0)
		return;
	for (int i = 0; i < NVDEC_MAX_SESSIONS; i++) {
		struct nvdec_session *s = &g_sess[i];
		if (atomic_load_explicit(&s->owner_client, memory_order_acquire) != client)
			continue;
		struct nvdec_detached_pipe dp = {0};
		pthread_mutex_lock(&s->mu);
		if (s->in_use && s->client == client) {
			detach_pipeline_locked(s, &dp);
			s->mapped = 0;
			s->destroying = 1;
			maybe_free_session_slot_locked(s, &dp);
		}
		pthread_mutex_unlock(&s->mu);
		teardown_detached_pipe(&dp);
	}
}

void *xnudrmd_nvdec_session_shm_for_test(uint32_t session_id, size_t *size_out)
{
	if (session_id == 0 || session_id > NVDEC_MAX_SESSIONS)
		return NULL;
	struct nvdec_session *s = &g_sess[session_id - 1];
	if (!s->in_use || s->destroying)
		return NULL;
	if (size_out)
		*size_out = s->shm_size;
	return s->shm_va;
}
