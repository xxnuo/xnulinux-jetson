// SPDX-License-Identifier: GPL-2.0-only
/*
 * xnudrmd_nvdec.c: Jetson NVDEC hardware video decoder backend inside xnudrmd.
 * Uses GStreamer (h264parse/h265parse/vp9parse/av1parse -> nvv4l2decoder -> nvvidconv -> NV12 appsink)
 * and shares compressed inputs / NV12 outputs via zero-copy XNUDRM_MAP host memory.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include <gst/gst.h>
#include <gst/app/gstappsrc.h>
#include <gst/app/gstappsink.h>
#include <gst/video/video.h>

#include "xnudrmd.h"
#include "xnudrm_nvdec_proto.h"

#define NVDEC_MAX_SESSIONS 32
#define NVDEC_PTS_UNIT_NS  1000000ULL /* 1 ms per frame_id so parsers never confuse id 0 with NONE */

struct nvdec_session {
	pthread_mutex_t mu;
	int in_use;
	int destroying;
	int mapped;
	int draining;
	int flushed;
	uint32_t client;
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
	GstElement *appsink;
	GstSample *peeked;
	uint64_t frames_in;
	uint64_t frames_out;
};

static pthread_once_t g_gst_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t g_tbl_mu = PTHREAD_MUTEX_INITIALIZER;
static struct nvdec_session g_sess[NVDEC_MAX_SESSIONS];
static int g_sess_inited;
static uint32_t g_caps_mask;
static atomic_uint_fast64_t g_total_frames;

static void nvdec_gst_init_once(void)
{
	int argc = 0;
	char **argv = NULL;
	gst_init(&argc, &argv);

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

	fprintf(stderr, "xnudrmd-nvdec: caps=0x%x (H264=%d HEVC=%d VP9=%d AV1=%d)\n",
	    g_caps_mask,
	    !!(g_caps_mask & XNUDRM_NVDEC_CAP_H264),
	    !!(g_caps_mask & XNUDRM_NVDEC_CAP_HEVC),
	    !!(g_caps_mask & XNUDRM_NVDEC_CAP_VP9),
	    !!(g_caps_mask & XNUDRM_NVDEC_CAP_AV1));
}

static void ensure_init(void)
{
	pthread_once(&g_gst_once, nvdec_gst_init_once);
	pthread_mutex_lock(&g_tbl_mu);
	if (!g_sess_inited) {
		for (int i = 0; i < NVDEC_MAX_SESSIONS; i++)
			pthread_mutex_init(&g_sess[i].mu, NULL);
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

static void teardown_pipeline_locked(struct nvdec_session *s)
{
	if (s->peeked) {
		gst_sample_unref(s->peeked);
		s->peeked = NULL;
	}
	if (s->pipeline) {
		gst_element_set_state(s->pipeline, GST_STATE_NULL);
		gst_object_unref(s->pipeline);
		s->pipeline = NULL;
	}
	if (s->appsrc) {
		gst_object_unref(s->appsrc);
		s->appsrc = NULL;
	}
	if (s->appsink) {
		gst_object_unref(s->appsink);
		s->appsink = NULL;
	}
	s->draining = 0;
	s->flushed = 0;
}

static int build_pipeline_locked(struct nvdec_session *s)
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
	snprintf(desc, sizeof(desc),
	    "appsrc name=src is-live=false format=time block=false ! "
	    "%s ! %s ! nvv4l2decoder disable-dpb=true ! nvvidconv ! video/x-raw,format=NV12 ! "
	    "appsink name=sink sync=false max-buffers=8 drop=false",
	    parser_desc, dec_caps_str);

	GError *err = NULL;
	GstElement *pipe = gst_parse_launch(desc, &err);
	if (!pipe || err) {
		fprintf(stderr, "xnudrmd-nvdec: gst_parse_launch failed (%s): %s\n",
		    desc, err ? err->message : "unknown");
		if (err) g_error_free(err);
		if (pipe) gst_object_unref(pipe);
		return -ENODEV;
	}

	GstElement *src = gst_bin_get_by_name(GST_BIN(pipe), "src");
	GstElement *sink = gst_bin_get_by_name(GST_BIN(pipe), "sink");
	if (!src || !sink) {
		if (src) gst_object_unref(src);
		if (sink) gst_object_unref(sink);
		gst_object_unref(pipe);
		return -EIO;
	}

	GstCaps *src_caps = gst_caps_from_string(src_caps_str);
	if (src_caps) {
		gst_app_src_set_caps(GST_APP_SRC(src), src_caps);
		gst_caps_unref(src_caps);
	}
	gst_app_src_set_stream_type(GST_APP_SRC(src), GST_APP_STREAM_TYPE_STREAM);

	if (gst_element_set_state(pipe, GST_STATE_PLAYING) == GST_STATE_CHANGE_FAILURE) {
		fprintf(stderr, "xnudrmd-nvdec: failed to set pipeline PLAYING for 0x%x\n", s->codec_fourcc);
		gst_object_unref(src);
		gst_object_unref(sink);
		gst_object_unref(pipe);
		return -EIO;
	}

	s->pipeline = pipe;
	s->appsrc = src;
	s->appsink = sink;
	s->draining = 0;
	s->flushed = 0;
	return 0;
}

static void maybe_free_session_slot_locked(struct nvdec_session *s)
{
	if (!s->destroying || s->mapped)
		return;
	teardown_pipeline_locked(s);
	if (s->pinned) {
		xnudrmd_unpin(s->shm_va);
		s->pinned = 0;
	}
	if (s->shm_va) {
		munmap(s->shm_va, s->shm_size);
		s->shm_va = NULL;
		s->shm_size = 0;
	}
	s->in_use = 0;
	s->destroying = 0;
	s->client = 0;
	s->id = 0;
	s->handle = 0;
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

static void copy_sample_to_shm(struct nvdec_session *s, GstSample *sample, struct xnudrm_nvdec_decode *d)
{
	GstCaps *caps = gst_sample_get_caps(sample);
	GstBuffer *buf = gst_sample_get_buffer(sample);
	GstVideoInfo vinfo;
	GstVideoFrame vframe;

	d->has_frame = 0;
	if (!caps || !buf || !gst_video_info_from_caps(&vinfo, caps))
		return;
	if (!gst_video_frame_map(&vframe, &vinfo, buf, GST_MAP_READ))
		return;

	uint32_t w = (uint32_t)GST_VIDEO_FRAME_WIDTH(&vframe);
	uint32_t h = (uint32_t)GST_VIDEO_FRAME_HEIGHT(&vframe);
	uint32_t src_y_stride = (uint32_t)GST_VIDEO_FRAME_PLANE_STRIDE(&vframe, 0);
	uint32_t src_uv_stride = (uint32_t)GST_VIDEO_FRAME_PLANE_STRIDE(&vframe, 1);
	const uint8_t *src_y = GST_VIDEO_FRAME_PLANE_DATA(&vframe, 0);
	const uint8_t *src_uv = GST_VIDEO_FRAME_PLANE_DATA(&vframe, 1);

	uint32_t dst_y_stride = (w + 63u) & ~63u;
	uint32_t dst_uv_stride = (w + 63u) & ~63u;
	uint32_t uv_h = (h + 1u) / 2u;
	size_t y_bytes = (size_t)dst_y_stride * h;
	size_t uv_bytes = (size_t)dst_uv_stride * uv_h;

	if (y_bytes + uv_bytes <= XNUDRM_NVDEC_FRAME_CAP) {
		uint8_t *dst_y = s->shm_va + XNUDRM_NVDEC_FRAME_OFF;
		uint8_t *dst_uv = dst_y + y_bytes;
		for (uint32_t row = 0; row < h; row++)
			memcpy(dst_y + (size_t)row * dst_y_stride, src_y + (size_t)row * src_y_stride, w);
		for (uint32_t row = 0; row < uv_h; row++)
			memcpy(dst_uv + (size_t)row * dst_uv_stride, src_uv + (size_t)row * src_uv_stride, (w + 1u) & ~1u);

		GstClockTime pts = GST_BUFFER_PTS(buf);
		uint64_t fid = GST_CLOCK_TIME_IS_VALID(pts) ?
		    ((uint64_t)(pts + NVDEC_PTS_UNIT_NS / 2ULL) / NVDEC_PTS_UNIT_NS) : 0ULL;

		d->has_frame = 1;
		d->out_frame_id = fid;
		d->out_pts_ns = (uint64_t)pts;
		d->width = w;
		d->height = h;
		d->y_off = XNUDRM_NVDEC_FRAME_OFF;
		d->y_stride = dst_y_stride;
		d->uv_off = XNUDRM_NVDEC_FRAME_OFF + (uint32_t)y_bytes;
		d->uv_stride = dst_uv_stride;
		d->full_range = (vinfo.colorimetry.range == GST_VIDEO_COLOR_RANGE_0_255) ? 1u : 0u;
		s->frames_out++;
		atomic_fetch_add(&g_total_frames, 1);
	}

	gst_video_frame_unmap(&vframe);
}

static void pull_next_to_reply(struct nvdec_session *s, struct xnudrm_nvdec_decode *d, GstClockTime timeout_ns)
{
	GstSample *sample = NULL;
	d->has_frame = 0;
	d->more_frames = 0;

	if (s->peeked) {
		sample = s->peeked;
		s->peeked = NULL;
	} else if (s->appsink) {
		sample = gst_app_sink_try_pull_sample(GST_APP_SINK(s->appsink), timeout_ns);
	}
	if (!sample)
		return;

	copy_sample_to_shm(s, sample, d);
	gst_sample_unref(sample);

	if (s->appsink) {
		s->peeked = gst_app_sink_try_pull_sample(GST_APP_SINK(s->appsink), 0);
		if (s->peeked)
			d->more_frames = 1;
	}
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
				g_sess[i].id = (uint32_t)(i + 1);
				g_sess[i].handle = XNUDRM_NVDEC_HANDLE_BASE + (uint32_t)i;
				g_sess[i].codec_fourcc = cr->codec_fourcc;
				g_sess[i].width = cr->width;
				g_sess[i].height = cr->height;
				g_sess[i].frames_in = 0;
				g_sess[i].frames_out = 0;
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
			s->destroying = 1;
			maybe_free_session_slot_locked(s);
			pthread_mutex_unlock(&s->mu);
			return -ENOMEM;
		}
		s->shm_va = (uint8_t *)va;
		s->shm_size = XNUDRM_NVDEC_SHM_SIZE;

		int r = build_pipeline_locked(s);
		if (r) {
			s->destroying = 1;
			maybe_free_session_slot_locked(s);
			pthread_mutex_unlock(&s->mu);
			return r;
		}

		cr->session_id = s->id;
		cr->shm_handle = s->handle;
		cr->shm_size = s->shm_size;
		if (verbose) {
			fprintf(stderr, "xnudrmd-nvdec: create session=%u client=%u codec=0x%x %ux%u handle=0x%x\n",
			    s->id, client, cr->codec_fourcc, cr->width, cr->height, s->handle);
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
		if (verbose || s->frames_out > 0) {
			fprintf(stderr, "xnudrmd-nvdec: destroy session=%u codec=0x%x in=%llu out=%llu\n",
			    s->id, s->codec_fourcc, (unsigned long long)s->frames_in, (unsigned long long)s->frames_out);
		}
		teardown_pipeline_locked(s);
		s->destroying = 1;
		maybe_free_session_slot_locked(s);
		pthread_mutex_unlock(&s->mu);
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
			teardown_pipeline_locked(s);
			int rr = build_pipeline_locked(s);
			if (rr) {
				pthread_mutex_unlock(&s->mu);
				return rr;
			}
		}

		int pushed_ok = 1;
		if (d->bitstream_len > 0) {
			/* Append trailing AUD NAL unit so h264parse/h265parse flushes each AU immediately. */
			static const uint8_t h264_aud[6] = { 0x00, 0x00, 0x00, 0x01, 0x09, 0xF0 };
			static const uint8_t hevc_aud[7] = { 0x00, 0x00, 0x00, 0x01, 0x46, 0x01, 0x50 };
			const uint8_t *aud = NULL;
			size_t aud_len = 0;
			if (s->codec_fourcc == XNUDRM_NVDEC_CODEC_H264) {
				aud = h264_aud;
				aud_len = sizeof(h264_aud);
			} else if (s->codec_fourcc == XNUDRM_NVDEC_CODEC_HEVC) {
				aud = hevc_aud;
				aud_len = sizeof(hevc_aud);
			}

			GstBuffer *buf = gst_buffer_new_allocate(NULL, d->bitstream_len + aud_len, NULL);
			if (!buf) {
				pthread_mutex_unlock(&s->mu);
				return -ENOMEM;
			}
			gst_buffer_fill(buf, 0, s->shm_va + d->bitstream_off, d->bitstream_len);
			if (aud_len > 0)
				gst_buffer_fill(buf, d->bitstream_len, aud, aud_len);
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

		GstClockTime wait_ns;
		if (s->frames_out == 0)
			wait_ns = 200ULL * GST_MSECOND;
		else if (d->flags & XNUDRM_NVDEC_FLAG_SYNC)
			wait_ns = 100ULL * GST_MSECOND;
		else
			wait_ns = 15ULL * GST_MSECOND;
		pull_next_to_reply(s, d, wait_ns);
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
		GstClockTime wait_ns = (s->draining || (d->flags & XNUDRM_NVDEC_FLAG_WAIT)) ? (25ULL * GST_MSECOND) : 0ULL;
		pull_next_to_reply(s, d, wait_ns);
		if (s->draining && s->appsink && (s->peeked || !gst_app_sink_is_eos(GST_APP_SINK(s->appsink))))
			d->more_frames = 1;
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
		pull_next_to_reply(s, d, 25ULL * GST_MSECOND);
		if (s->appsink && (s->peeked || !gst_app_sink_is_eos(GST_APP_SINK(s->appsink))))
			d->more_frames = 1;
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
	/* Fault in anonymous pages before pinning/translating so XNU_HOSTCALL_XLATE succeeds immediately. */
	for (size_t off = 0; off < aligned_len; off += 4096)
		(void)*(volatile uint8_t *)(s->shm_va + off);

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
	maybe_free_session_slot_locked(s);
	pthread_mutex_unlock(&s->mu);
	return 0;
}

void xnudrmd_nvdec_drop_client(uint32_t client)
{
	ensure_init();
	for (int i = 0; i < NVDEC_MAX_SESSIONS; i++) {
		struct nvdec_session *s = &g_sess[i];
		pthread_mutex_lock(&s->mu);
		if (s->in_use && s->client == client) {
			teardown_pipeline_locked(s);
			s->mapped = 0;
			s->destroying = 1;
			maybe_free_session_slot_locked(s);
		}
		pthread_mutex_unlock(&s->mu);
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
