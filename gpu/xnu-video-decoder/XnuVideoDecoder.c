// SPDX-License-Identifier: MIT
/*
 * XnuVideoDecoder.c: VideoToolbox hardware-accelerated video decoder bundle for hosted macOS.
 * Bridges H.264 (avc1), HEVC (hvc1/hev1), VP9 (vp09), and AV1 (av01) through XnuDrm
 * (AGXDeviceUserClient 'XNDR') to Jetson nvv4l2decoder inside xnudrmd on Linux.
 */
#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <IOKit/IOKitLib.h>
#include <VideoToolbox/VideoToolbox.h>
#include <os/log.h>

static int xnu_debug_enabled(void);
#define XVD_LOG(fmt, ...) do { if (xnu_debug_enabled()) os_log_info(OS_LOG_DEFAULT, "XnuVD: " fmt, ##__VA_ARGS__); } while (0)

#include <dispatch/dispatch.h>
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif

#include "../xnu-drm/xnudrm_proto.h"
#include "../xnu-drm/xnudrm_nvdec_proto.h"

#if defined(__has_feature) && __has_feature(ptrauth_calls)
#define VT_PTRAUTH_DATA(div) __ptrauth(ptrauth_key_process_independent_data, 1, div)
#define VT_PTRAUTH_FUNC(div) __ptrauth(ptrauth_key_function_pointer, 1, div)
#else
#define VT_PTRAUTH_DATA(div)
#define VT_PTRAUTH_FUNC(div)
#endif

/* Private CoreMedia / VideoToolbox symbols present in system frameworks (TBD). */
typedef const void *CMBaseObjectRef;
typedef struct OpaqueVTDecoderSession *VTDecoderSessionRef;
typedef const void *VTVideoDecoderRef;

extern OSStatus CMDerivedObjectCreate(
    CFAllocatorRef allocator,
    const void *vtable,
    CMItemCount classID,
    CFTypeRef *derivedObjectOut);
extern void *CMBaseObjectGetDerivedStorage(CMBaseObjectRef obj);
extern CMItemCount VTVideoDecoderGetClassID(void);
extern CMBaseObjectRef VTVideoDecoderGetCMBaseObject(VTVideoDecoderRef decoder);

extern OSStatus VTDecoderSessionSetPixelBufferAttributes(
    VTDecoderSessionRef session,
    CFDictionaryRef pixelBufferAttributes);
extern CVPixelBufferPoolRef VTDecoderSessionGetPixelBufferPool(
    VTDecoderSessionRef session);
extern OSStatus VTDecoderSessionCreatePixelBuffer(
    VTDecoderSessionRef session,
    CFDictionaryRef pixelBufferAttributes,
    CVPixelBufferRef *pixelBufferOut);
extern OSStatus VTDecoderSessionEmitDecodedFrame(
    VTDecoderSessionRef session,
    void *sourceFrame,
    OSStatus status,
    VTDecodeInfoFlags infoFlags,
    CVPixelBufferRef imageBuffer);

/* Exact CMBaseClass / VTVideoDecoderClass vtable layout & arm64e PAC discriminators. */
typedef struct {
	uintptr_t version; /* 1 */
	size_t derivedStorageSize;
	void *init;
	void (*VT_PTRAUTH_FUNC(0x3AF8) invalidate)(CMBaseObjectRef obj);
	void (*VT_PTRAUTH_FUNC(0x5680) finalize)(CMBaseObjectRef obj);
	CFStringRef (*VT_PTRAUTH_FUNC(0xF18E) copyDebugDescription)(CMBaseObjectRef obj);
	OSStatus (*VT_PTRAUTH_FUNC(0x9725) copyProperty)(CMBaseObjectRef obj, CFStringRef key, CFAllocatorRef alloc, void *valOut);
	OSStatus (*VT_PTRAUTH_FUNC(0x2724) setProperty)(CMBaseObjectRef obj, CFStringRef key, CFTypeRef val);
	void *reserved[4];
} XnuCMBaseClass;

typedef struct {
	uintptr_t version; /* 3 */
	OSStatus (*VT_PTRAUTH_FUNC(0x7BE9) startSession)(VTVideoDecoderRef dec, VTDecoderSessionRef session, CMVideoFormatDescriptionRef fmt);
	OSStatus (*VT_PTRAUTH_FUNC(0xAF83) decodeFrame)(VTVideoDecoderRef dec, void *frameRef, CMSampleBufferRef sbuf, VTDecodeFrameFlags flags, VTDecodeInfoFlags *infoFlagsOut);
	OSStatus (*VT_PTRAUTH_FUNC(0x50EB) copySupportedPropertyDictionary)(VTVideoDecoderRef dec, CFDictionaryRef *dictOut);
	void *reserved1;
	void *reserved2;
	Boolean (*VT_PTRAUTH_FUNC(0x3F3C) canAcceptFormatDescription)(VTVideoDecoderRef dec, CMVideoFormatDescriptionRef fmt);
	OSStatus (*VT_PTRAUTH_FUNC(0xBFC3) waitForAsynchronousFrames)(VTVideoDecoderRef dec);
	void *reserved3[2];
} XnuVTVideoDecoderClass;

typedef struct {
	uintptr_t version; /* 0 */
	const XnuCMBaseClass *VT_PTRAUTH_DATA(0xB911) baseClass;
	const XnuVTVideoDecoderClass *VT_PTRAUTH_DATA(0x2356) decoderClass;
} XnuCMBaseVTable;

#define MAX_PENDING_FRAMES 64
#define MAX_EXTRADATA_BUF  (64u * 1024u)

struct PendingFrame {
	int used;
	uint64_t frame_id;
	void *frame_ref;
};

typedef struct {
	pthread_mutex_t mu;
	pthread_cond_t copy_done_cv;
	int mu_inited;
	int invalidated;
	uint32_t active_copies;
	uint32_t release_slot_mask;
	uint64_t frames_emitted;
	CMVideoCodecType requested_codec;
	uint32_t nvdec_codec;
	uint32_t width;
	uint32_t height;
	uint32_t nal_len_size;
	VTDecoderSessionRef session;
	CMVideoFormatDescriptionRef fmt;

	io_connect_t conn;
	uint32_t session_id;
	uint64_t map_id;
	uint8_t *shm_va;
	uint64_t shm_size;

	uint8_t *extradata;
	uint32_t extradata_len;
	int sent_extradata;

	uint8_t *scratch_buf;
	size_t scratch_cap;

	uint64_t next_frame_id;
	struct PendingFrame pending[MAX_PENDING_FRAMES];

	uint32_t only_these_frames;
	Boolean reduce_resolution_for_power;
	CFDictionaryRef supported_props;
} XnuVideoDecoderStorage;

static int xnu_debug_enabled(void)
{
	static int d = -1;
	if (d < 0)
		d = getenv("XNU_VIDEODECODER_DEBUG") != NULL;
	return d;
}

static uint32_t map_codec_fourcc(CMVideoCodecType c)
{
	switch (c) {
	case kCMVideoCodecType_H264:
		return XNUDRM_NVDEC_CODEC_H264;
	case kCMVideoCodecType_HEVC:
	case 'hev1':
		return XNUDRM_NVDEC_CODEC_HEVC;
	case 'vp09':
		return XNUDRM_NVDEC_CODEC_VP9;
	case 'av01':
		return XNUDRM_NVDEC_CODEC_AV1;
	default:
		return 0;
	}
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

static int xnudrm_open_client(io_connect_t *out_conn)
{
	io_service_t sv = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("XnuCpuMetalAccelerator"));
	if (!sv)
		sv = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("XnuDrm"));
	if (!sv)
		return -ENODEV;
	io_connect_t c = 0;
	kern_return_t kr = IOServiceOpen(sv, mach_task_self(), XNUDRM_CONNECT_TYPE, &c);
	IOObjectRelease(sv);
	if (kr != KERN_SUCCESS)
		return -EIO;
	*out_conn = c;
	return 0;
}

static int xnudrm_nvdec_call(io_connect_t conn, uint32_t nr, void *payload, uint32_t plen)
{
	size_t total = sizeof(struct xnudrm_hdr) + plen;
	uint8_t stack_buf[2048];
	uint8_t *buf = total <= sizeof(stack_buf) ? stack_buf : malloc(total);
	if (!buf)
		return -ENOMEM;

	struct xnudrm_hdr *h = (struct xnudrm_hdr *)buf;
	memset(h, 0, sizeof(*h));
	h->magic = XNUDRM_MAGIC;
	h->op = XNUDRM_IOCTL;
	h->arg0 = nr;
	h->payload_len = plen;
	if (plen && payload)
		memcpy(buf + sizeof(*h), payload, plen);

	uint64_t in[4] = { (uintptr_t)buf, total, (uintptr_t)buf, total };
	uint64_t out = 0;
	uint32_t nout = 1;
	kern_return_t kr = IOConnectCallScalarMethod(conn, 0, in, 4, &out, &nout);
	int st = (kr == KERN_SUCCESS) ? h->status : -EIO;
	if (kr == KERN_SUCCESS && plen && payload)
		memcpy(payload, buf + sizeof(*h), plen);
	if (buf != stack_buf)
		free(buf);
	return st;
}

static int xnudrm_nvdec_map_shm(io_connect_t conn, uint32_t handle, uint64_t size, uint8_t **va_out, uint64_t *map_id_out)
{
	uint64_t in[2] = { handle, size };
	uint64_t out[2] = { 0, 0 };
	uint32_t nout = 2;
	kern_return_t kr = IOConnectCallScalarMethod(conn, 1, in, 2, out, &nout);
	if (kr != KERN_SUCCESS || !out[0])
		return -EIO;
	*va_out = (uint8_t *)(uintptr_t)out[0];
	*map_id_out = out[1];
	return 0;
}

static void xnudrm_nvdec_unmap_shm(io_connect_t conn, uint64_t map_id)
{
	if (!conn || !map_id)
		return;
	uint64_t in[1] = { map_id };
	IOConnectCallScalarMethod(conn, 2, in, 1, NULL, NULL);
}

/* Parse avcC (H.264), hvcC (HEVC), or av1C (AV1) extension atom into elementary stream headers. */
static void extract_annexb_extradata(XnuVideoDecoderStorage *s, CMVideoFormatDescriptionRef fmt)
{
	free(s->extradata);
	s->extradata = NULL;
	s->extradata_len = 0;
	s->nal_len_size = 4;

	if (s->nvdec_codec != XNUDRM_NVDEC_CODEC_H264 &&
	    s->nvdec_codec != XNUDRM_NVDEC_CODEC_HEVC &&
	    s->nvdec_codec != XNUDRM_NVDEC_CODEC_AV1)
		return;

	CFDictionaryRef exts = CMFormatDescriptionGetExtension(fmt, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
	if (!exts || CFGetTypeID(exts) != CFDictionaryGetTypeID())
		return;

	CFStringRef key = CFSTR("avcC");
	if (s->nvdec_codec == XNUDRM_NVDEC_CODEC_HEVC)
		key = CFSTR("hvcC");
	else if (s->nvdec_codec == XNUDRM_NVDEC_CODEC_AV1)
		key = CFSTR("av1C");

	CFDataRef atom = CFDictionaryGetValue(exts, key);
	if (!atom || CFGetTypeID(atom) != CFDataGetTypeID())
		return;

	const uint8_t *p = CFDataGetBytePtr(atom);
	CFIndex len = CFDataGetLength(atom);
	if (s->nvdec_codec == XNUDRM_NVDEC_CODEC_AV1) {
		/* AV1CodecConfigurationRecord: 4-byte header followed by configOBUs (Sequence Header OBU, etc.). */
		if (len > 4) {
			size_t cfg_len = (size_t)(len - 4);
			if (cfg_len > MAX_EXTRADATA_BUF)
				cfg_len = MAX_EXTRADATA_BUF;
			uint8_t *out = malloc(cfg_len);
			if (out) {
				memcpy(out, p + 4, cfg_len);
				s->extradata = out;
				s->extradata_len = (uint32_t)cfg_len;
			}
		}
		return;
	}

	uint8_t *out = malloc(MAX_EXTRADATA_BUF);
	if (!out)
		return;
	uint32_t w = 0;

	if (s->nvdec_codec == XNUDRM_NVDEC_CODEC_H264 && len >= 7) {
		s->nal_len_size = (uint32_t)((p[4] & 0x03) + 1);
		size_t pos = 5;
		uint8_t num_sps = p[pos++] & 0x1F;
		for (uint8_t i = 0; i < num_sps && pos + 2 <= (size_t)len; i++) {
			uint16_t nlen = (uint16_t)((p[pos] << 8) | p[pos + 1]);
			pos += 2;
			if (pos + nlen > (size_t)len || w + 4 + nlen > MAX_EXTRADATA_BUF) break;
			out[w++] = 0; out[w++] = 0; out[w++] = 0; out[w++] = 1;
			memcpy(out + w, p + pos, nlen);
			w += nlen;
			pos += nlen;
		}
		if (pos < (size_t)len) {
			uint8_t num_pps = p[pos++];
			for (uint8_t i = 0; i < num_pps && pos + 2 <= (size_t)len; i++) {
				uint16_t nlen = (uint16_t)((p[pos] << 8) | p[pos + 1]);
				pos += 2;
				if (pos + nlen > (size_t)len || w + 4 + nlen > MAX_EXTRADATA_BUF) break;
				out[w++] = 0; out[w++] = 0; out[w++] = 0; out[w++] = 1;
				memcpy(out + w, p + pos, nlen);
				w += nlen;
				pos += nlen;
			}
		}
	} else if (s->nvdec_codec == XNUDRM_NVDEC_CODEC_HEVC && len >= 23) {
		s->nal_len_size = (uint32_t)((p[21] & 0x03) + 1);
		uint8_t num_arrays = p[22];
		size_t pos = 23;
		for (uint8_t a = 0; a < num_arrays && pos + 3 <= (size_t)len; a++) {
			pos++; /* array_completeness + NAL unit type */
			uint16_t num_nalus = (uint16_t)((p[pos] << 8) | p[pos + 1]);
			pos += 2;
			for (uint16_t n = 0; n < num_nalus && pos + 2 <= (size_t)len; n++) {
				uint16_t nlen = (uint16_t)((p[pos] << 8) | p[pos + 1]);
				pos += 2;
				if (pos + nlen > (size_t)len || w + 4 + nlen > MAX_EXTRADATA_BUF) break;
				out[w++] = 0; out[w++] = 0; out[w++] = 0; out[w++] = 1;
				memcpy(out + w, p + pos, nlen);
				w += nlen;
				pos += nlen;
			}
		}
	}

	if (w > 0) {
		s->extradata = out;
		s->extradata_len = w;
	} else {
		free(out);
	}
}

static int pending_count(const XnuVideoDecoderStorage *s)
{
	int count = 0;
	for (int i = 0; i < MAX_PENDING_FRAMES; i++) {
		if (s->pending[i].used)
			count++;
	}
	return count;
}

static int pending_push(XnuVideoDecoderStorage *s, uint64_t frame_id, void *frame_ref)
{
	for (int i = 0; i < MAX_PENDING_FRAMES; i++) {
		if (!s->pending[i].used) {
			s->pending[i].used = 1;
			s->pending[i].frame_id = frame_id;
			s->pending[i].frame_ref = frame_ref;
			return 0;
		}
	}
	return -ENOMEM;
}

static void *pending_pop(XnuVideoDecoderStorage *s, uint64_t frame_id)
{
	for (int i = 0; i < MAX_PENDING_FRAMES; i++) {
		if (s->pending[i].used && s->pending[i].frame_id == frame_id) {
			void *ref = s->pending[i].frame_ref;
			s->pending[i].used = 0;
			s->pending[i].frame_id = 0;
			s->pending[i].frame_ref = NULL;
			return ref;
		}
	}
	return NULL;
}

static void *pending_pop_oldest(XnuVideoDecoderStorage *s)
{
	int best = -1;
	uint64_t best_id = UINT64_MAX;
	for (int i = 0; i < MAX_PENDING_FRAMES; i++) {
		if (s->pending[i].used && s->pending[i].frame_id < best_id) {
			best_id = s->pending[i].frame_id;
			best = i;
		}
	}
	if (best < 0)
		return NULL;
	void *ref = s->pending[best].frame_ref;
	s->pending[best].used = 0;
	s->pending[best].frame_id = 0;
	s->pending[best].frame_ref = NULL;
	return ref;
}

static int nvdec_call_ring_locked(XnuVideoDecoderStorage *s, uint32_t nr, struct xnudrm_nvdec_decode *req)
{
	uint32_t rel = s->release_slot_mask;
	s->release_slot_mask = 0;
	req->flags |= XNUDRM_NVDEC_FLAG_RING_SLOTS;
	req->reserved = rel;
	int rc = xnudrm_nvdec_call(s->conn, nr, req, sizeof(*req));
	if (rc != 0)
		s->release_slot_mask |= rel;
	return rc;
}

static inline void widen_u8_to_p010_line(uint16_t *dst, const uint8_t *src, size_t n)
{
	size_t x = 0;
#if defined(__aarch64__)
	for (; x + 64u <= n; x += 64u) {
		__builtin_prefetch(src + x + 256u, 0, 0);
		uint8x16_t v0 = vld1q_u8(src + x);
		uint8x16_t v1 = vld1q_u8(src + x + 16u);
		uint8x16_t v2 = vld1q_u8(src + x + 32u);
		uint8x16_t v3 = vld1q_u8(src + x + 48u);
		vst1q_u16(dst + x,       vshll_n_u8(vget_low_u8(v0), 8));
		vst1q_u16(dst + x + 8u,  vshll_high_n_u8(v0, 8));
		vst1q_u16(dst + x + 16u, vshll_n_u8(vget_low_u8(v1), 8));
		vst1q_u16(dst + x + 24u, vshll_high_n_u8(v1, 8));
		vst1q_u16(dst + x + 32u, vshll_n_u8(vget_low_u8(v2), 8));
		vst1q_u16(dst + x + 40u, vshll_high_n_u8(v2, 8));
		vst1q_u16(dst + x + 48u, vshll_n_u8(vget_low_u8(v3), 8));
		vst1q_u16(dst + x + 56u, vshll_high_n_u8(v3, 8));
	}
	for (; x + 16u <= n; x += 16u) {
		uint8x16_t v = vld1q_u8(src + x);
		vst1q_u16(dst + x,      vshll_n_u8(vget_low_u8(v), 8));
		vst1q_u16(dst + x + 8u, vshll_high_n_u8(v, 8));
	}
#endif
	for (; x < n; x++)
		dst[x] = (uint16_t)src[x] << 8;
}

static void copy_nv12_plane_to_p010(uint8_t *dst_base, size_t dst_stride_bytes,
    const uint8_t *src_base, size_t src_stride_bytes, uint32_t w, uint32_t h)
{
	if (h == 0 || w == 0)
		return;
	if (dst_stride_bytes == src_stride_bytes * 2u && src_stride_bytes >= w) {
		widen_u8_to_p010_line((uint16_t *)dst_base, src_base, src_stride_bytes * (size_t)h);
		return;
	}
	for (uint32_t r = 0; r < h; r++) {
		uint16_t *dst = (uint16_t *)(dst_base + (size_t)r * dst_stride_bytes);
		const uint8_t *src = src_base + (size_t)r * src_stride_bytes;
		widen_u8_to_p010_line(dst, src, w);
	}
}

static void copy_nv12_plane_8bit(uint8_t *dst_base, size_t dst_stride,
    const uint8_t *src_base, size_t src_stride, uint32_t w, uint32_t h)
{
	if (h == 0 || w == 0)
		return;
	if (dst_stride == src_stride) {
		memcpy(dst_base, src_base, dst_stride * (size_t)h);
	} else {
		for (uint32_t r = 0; r < h; r++)
			memcpy(dst_base + (size_t)r * dst_stride, src_base + (size_t)r * src_stride, w);
	}
}

struct CopyFrameSliceCtx {
	uint8_t *dst_y;
	size_t dst_y_stride;
	const uint8_t *src_y;
	size_t src_y_stride;
	uint8_t *dst_uv;
	size_t dst_uv_stride;
	const uint8_t *src_uv;
	size_t src_uv_stride;
	uint32_t w;
	uint32_t h;
	uint32_t uv_w;
	uint32_t uv_h;
	uint32_t nslices;
	int is_p010;
};

static void copy_frame_slice_fn(void *vctx, size_t slice)
{
	const struct CopyFrameSliceCtx *c = (const struct CopyFrameSliceCtx *)vctx;
	uint32_t y0 = (uint32_t)(((uint64_t)c->h * slice) / c->nslices);
	uint32_t y1 = (uint32_t)(((uint64_t)c->h * (slice + 1u)) / c->nslices);
	uint32_t uv0 = (uint32_t)(((uint64_t)c->uv_h * slice) / c->nslices);
	uint32_t uv1 = (uint32_t)(((uint64_t)c->uv_h * (slice + 1u)) / c->nslices);

	if (c->is_p010) {
		copy_nv12_plane_to_p010(
		    c->dst_y + (size_t)y0 * c->dst_y_stride, c->dst_y_stride,
		    c->src_y + (size_t)y0 * c->src_y_stride, c->src_y_stride,
		    c->w, y1 - y0);
		copy_nv12_plane_to_p010(
		    c->dst_uv + (size_t)uv0 * c->dst_uv_stride, c->dst_uv_stride,
		    c->src_uv + (size_t)uv0 * c->src_uv_stride, c->src_uv_stride,
		    c->uv_w, uv1 - uv0);
	} else {
		copy_nv12_plane_8bit(
		    c->dst_y + (size_t)y0 * c->dst_y_stride, c->dst_y_stride,
		    c->src_y + (size_t)y0 * c->src_y_stride, c->src_y_stride,
		    c->w, y1 - y0);
		copy_nv12_plane_8bit(
		    c->dst_uv + (size_t)uv0 * c->dst_uv_stride, c->dst_uv_stride,
		    c->src_uv + (size_t)uv0 * c->src_uv_stride, c->src_uv_stride,
		    c->uv_w, uv1 - uv0);
	}
}

/* Called with s->mu HELD; releases s->mu during CVPixelBuffer copy & emit, returns with s->mu HELD. */
static OSStatus emit_decoded_from_shm_locked(XnuVideoDecoderStorage *s, const struct xnudrm_nvdec_decode *d)
{
	uint32_t out_slot = XNUDRM_NVDEC_OUT_SLOT(d->reserved);
	void *frame_ref = pending_pop(s, d->out_frame_id);
	if (!frame_ref)
		frame_ref = pending_pop_oldest(s);
	if (!frame_ref || !s->session || !s->shm_va || s->invalidated) {
		if (out_slot < XNUDRM_NVDEC_MAX_SLOTS)
			s->release_slot_mask |= (1u << out_slot);
		return noErr;
	}

	VTDecoderSessionRef session = s->session;
	const uint8_t *shm_va = s->shm_va;
	uint64_t shm_size = s->shm_size;
	struct xnudrm_nvdec_decode dc = *d;
	s->active_copies++;
	pthread_mutex_unlock(&s->mu);

	CVPixelBufferRef pb = NULL;
	CVPixelBufferPoolRef pool = VTDecoderSessionGetPixelBufferPool(session);
	CVReturn cvr = kCVReturnError;
	if (pool)
		cvr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
	if (cvr != kCVReturnSuccess || !pb) {
		OSStatus st = VTDecoderSessionCreatePixelBuffer(session, NULL, &pb);
		if (st != noErr || !pb) {
			pthread_mutex_lock(&s->mu);
			if (out_slot < XNUDRM_NVDEC_MAX_SLOTS)
				s->release_slot_mask |= (1u << out_slot);
			if (--s->active_copies == 0)
				pthread_cond_broadcast(&s->copy_done_cv);
			pthread_mutex_unlock(&s->mu);
			VTDecoderSessionEmitDecodedFrame(session, frame_ref, kVTAllocationFailedErr, 0, NULL);
			pthread_mutex_lock(&s->mu);
			return kVTAllocationFailedErr;
		}
	}

	cvr = CVPixelBufferLockBaseAddress(pb, 0);
	if (cvr != kCVReturnSuccess) {
		CVPixelBufferRelease(pb);
		pthread_mutex_lock(&s->mu);
		if (out_slot < XNUDRM_NVDEC_MAX_SLOTS)
			s->release_slot_mask |= (1u << out_slot);
		if (--s->active_copies == 0)
			pthread_cond_broadcast(&s->copy_done_cv);
		pthread_mutex_unlock(&s->mu);
		VTDecoderSessionEmitDecodedFrame(session, frame_ref, kVTVideoDecoderBadDataErr, 0, NULL);
		pthread_mutex_lock(&s->mu);
		return kVTVideoDecoderBadDataErr;
	}

	uint32_t w = dc.width;
	uint32_t h = dc.height;
	size_t pb_w = CVPixelBufferGetWidth(pb);
	size_t pb_h = CVPixelBufferGetHeight(pb);
	if (pb_w < w) w = (uint32_t)pb_w;
	if (pb_h < h) h = (uint32_t)pb_h;

	if (CVPixelBufferIsPlanar(pb) && CVPixelBufferGetPlaneCount(pb) >= 2 &&
	    (uint64_t)dc.y_off + (uint64_t)dc.y_stride * h <= shm_size &&
	    (uint64_t)dc.uv_off + (uint64_t)dc.uv_stride * ((h + 1u) / 2u) <= shm_size) {
		uint8_t *dst_y = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
		size_t dst_y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
		const uint8_t *src_y = shm_va + dc.y_off;

		uint8_t *dst_uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
		size_t dst_uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
		const uint8_t *src_uv = shm_va + dc.uv_off;
		uint32_t uv_h = (h + 1u) / 2u;
		size_t pb_uv_h = CVPixelBufferGetHeightOfPlane(pb, 1);
		if (pb_uv_h < uv_h) uv_h = (uint32_t)pb_uv_h;
		uint32_t uv_w = (w + 1u) & ~1u;

		if (dst_y && dst_uv && dc.y_stride >= w && dc.uv_stride >= uv_w) {
			OSType pf = CVPixelBufferGetPixelFormatType(pb);
			int is_p010 = (pf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
			    pf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);

			if (is_p010) {
				if (dst_y_stride >= (size_t)w * 2u && dst_uv_stride >= (size_t)uv_w * 2u) {
					if ((size_t)w * h >= 1920u * 1080u) {
						struct CopyFrameSliceCtx ctx = {
							.dst_y = dst_y, .dst_y_stride = dst_y_stride,
							.src_y = src_y, .src_y_stride = dc.y_stride,
							.dst_uv = dst_uv, .dst_uv_stride = dst_uv_stride,
							.src_uv = src_uv, .src_uv_stride = dc.uv_stride,
							.w = w, .h = h, .uv_w = uv_w, .uv_h = uv_h,
							.nslices = 4, .is_p010 = 1,
						};
						dispatch_apply_f(4, DISPATCH_APPLY_AUTO, &ctx, copy_frame_slice_fn);
					} else {
						copy_nv12_plane_to_p010(dst_y, dst_y_stride, src_y, dc.y_stride, w, h);
						copy_nv12_plane_to_p010(dst_uv, dst_uv_stride, src_uv, dc.uv_stride, uv_w, uv_h);
					}
				}
			} else if (dst_y_stride >= w && dst_uv_stride >= uv_w) {
				if ((size_t)w * h >= 1920u * 1080u) {
					struct CopyFrameSliceCtx ctx = {
						.dst_y = dst_y, .dst_y_stride = dst_y_stride,
						.src_y = src_y, .src_y_stride = dc.y_stride,
						.dst_uv = dst_uv, .dst_uv_stride = dst_uv_stride,
						.src_uv = src_uv, .src_uv_stride = dc.uv_stride,
						.w = w, .h = h, .uv_w = uv_w, .uv_h = uv_h,
						.nslices = 4, .is_p010 = 0,
					};
					dispatch_apply_f(4, DISPATCH_APPLY_AUTO, &ctx, copy_frame_slice_fn);
				} else {
					copy_nv12_plane_8bit(dst_y, dst_y_stride, src_y, dc.y_stride, w, h);
					copy_nv12_plane_8bit(dst_uv, dst_uv_stride, src_uv, dc.uv_stride, uv_w, uv_h);
				}
			}
		}
	}

	CVPixelBufferUnlockBaseAddress(pb, 0);

	/* Return SHM slot ownership before emitting frame to VideoToolbox callback. */
	pthread_mutex_lock(&s->mu);
	if (out_slot < XNUDRM_NVDEC_MAX_SLOTS)
		s->release_slot_mask |= (1u << out_slot);
	s->frames_emitted++;
	if (--s->active_copies == 0)
		pthread_cond_broadcast(&s->copy_done_cv);
	pthread_mutex_unlock(&s->mu);

	OSStatus emit_st = VTDecoderSessionEmitDecodedFrame(session, frame_ref, noErr, 0, pb);
	XVD_LOG("emit_decoded pb=%p %ux%u slot=%u emit_st=%d", pb, w, h, out_slot, (int)emit_st);
	CVPixelBufferRelease(pb);

	pthread_mutex_lock(&s->mu);
	return emit_st;
}

static void drain_host_frames_locked(XnuVideoDecoderStorage *s, int send_flush, int emit_frames, int drop_remaining)
{
	if (!s->conn || !s->session_id)
		goto drop_pending;

	if (send_flush) {
		struct xnudrm_nvdec_decode fl = { .session_id = s->session_id };
		if (nvdec_call_ring_locked(s, XNUDRM_NVDEC_IOCTL_FLUSH, &fl) == 0) {
			for (int iter = 0; iter < MAX_PENDING_FRAMES * 2; iter++) {
				if (fl.has_frame) {
					if (emit_frames && s->session && !s->invalidated) {
						emit_decoded_from_shm_locked(s, &fl);
					} else {
						uint32_t sl = XNUDRM_NVDEC_OUT_SLOT(fl.reserved);
						if (sl < XNUDRM_NVDEC_MAX_SLOTS)
							s->release_slot_mask |= (1u << sl);
					}
				}
				if (!fl.more_frames || s->invalidated)
					break;
				memset(&fl, 0, sizeof(fl));
				fl.session_id = s->session_id;
				if (nvdec_call_ring_locked(s, XNUDRM_NVDEC_IOCTL_PULL, &fl) != 0)
					break;
			}
		}
	}

drop_pending:
	if (drop_remaining) {
		for (;;) {
			void *ref = pending_pop_oldest(s);
			if (!ref) break;
			VTDecoderSessionRef session = s->session;
			if (session) {
				pthread_mutex_unlock(&s->mu);
				VTDecoderSessionEmitDecodedFrame(session, ref, noErr, kVTDecodeInfo_FrameDropped, NULL);
				pthread_mutex_lock(&s->mu);
			}
		}
	}
}

static void xnu_decoder_invalidate(CMBaseObjectRef obj)
{
	XnuVideoDecoderStorage *s = CMBaseObjectGetDerivedStorage(obj);
	if (!s || !s->mu_inited)
		return;
	pthread_mutex_lock(&s->mu);
	if (!s->invalidated) {
		s->invalidated = 1;
		while (s->active_copies > 0)
			pthread_cond_wait(&s->copy_done_cv, &s->mu);
		drain_host_frames_locked(s, 0, 0, 1);
		if (s->conn && s->session_id) {
			struct xnudrm_nvdec_destroy ds = { .session_id = s->session_id };
			xnudrm_nvdec_call(s->conn, XNUDRM_NVDEC_IOCTL_DESTROY, &ds, sizeof(ds));
			s->session_id = 0;
		}
		if (s->conn && s->map_id) {
			xnudrm_nvdec_unmap_shm(s->conn, s->map_id);
			s->map_id = 0;
			s->shm_va = NULL;
		}
		if (s->conn) {
			IOServiceClose(s->conn);
			s->conn = 0;
		}
	}
	pthread_mutex_unlock(&s->mu);
}

static void xnu_decoder_finalize(CMBaseObjectRef obj)
{
	XnuVideoDecoderStorage *s = CMBaseObjectGetDerivedStorage(obj);
	if (!s)
		return;
	xnu_decoder_invalidate(obj);
	if (s->fmt) {
		CFRelease(s->fmt);
		s->fmt = NULL;
	}
	if (s->supported_props) {
		CFRelease(s->supported_props);
		s->supported_props = NULL;
	}
	free(s->extradata);
	s->extradata = NULL;
	free(s->scratch_buf);
	s->scratch_buf = NULL;
	s->scratch_cap = 0;
	if (s->mu_inited) {
		pthread_cond_destroy(&s->copy_done_cv);
		pthread_mutex_destroy(&s->mu);
		s->mu_inited = 0;
	}
}

static CFStringRef xnu_decoder_copy_debug_desc(CMBaseObjectRef obj)
{
	return CFStringCreateWithFormat(kCFAllocatorDefault, NULL,
	    CFSTR("<XnuVideoDecoder %p (Jetson NVDEC)>"), obj);
}

static OSStatus xnu_decoder_copy_property(CMBaseObjectRef obj, CFStringRef key, CFAllocatorRef alloc, void *valOut)
{
	XnuVideoDecoderStorage *s = CMBaseObjectGetDerivedStorage(obj);
	if (!key || !valOut)
		return kVTParameterErr;

	if (CFEqual(key, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder)) {
		*(CFBooleanRef *)valOut = CFRetain(kCFBooleanTrue);
		return noErr;
	}
	if (CFEqual(key, kVTDecompressionPropertyKey_OnlyTheseFrames)) {
		CFStringRef v = kVTDecompressionProperty_OnlyTheseFrames_AllFrames;
		if (s->only_these_frames == 1)
			v = kVTDecompressionProperty_OnlyTheseFrames_NonDroppableFrames;
		else if (s->only_these_frames == 2)
			v = kVTDecompressionProperty_OnlyTheseFrames_IFrames;
		else if (s->only_these_frames == 3)
			v = kVTDecompressionProperty_OnlyTheseFrames_KeyFrames;
		*(CFStringRef *)valOut = CFRetain(v);
		return noErr;
	}
	if (CFEqual(key, CFSTR("ReducedResolutionDecode"))) {
		*(CFBooleanRef *)valOut = CFRetain(s->reduce_resolution_for_power ? kCFBooleanTrue : kCFBooleanFalse);
		return noErr;
	}
	(void)alloc;
	XVD_LOG("copy_property unsupported key=%@", key);
	return kVTPropertyNotSupportedErr;
}

static OSStatus xnu_decoder_set_property(CMBaseObjectRef obj, CFStringRef key, CFTypeRef val)
{
	XnuVideoDecoderStorage *s = CMBaseObjectGetDerivedStorage(obj);
	if (!key)
		return kVTParameterErr;
	if (CFEqual(key, kVTDecompressionPropertyKey_OnlyTheseFrames) && val && CFGetTypeID(val) == CFStringGetTypeID()) {
		if (CFEqual(val, kVTDecompressionProperty_OnlyTheseFrames_AllFrames)) s->only_these_frames = 0;
		else if (CFEqual(val, kVTDecompressionProperty_OnlyTheseFrames_NonDroppableFrames)) s->only_these_frames = 1;
		else if (CFEqual(val, kVTDecompressionProperty_OnlyTheseFrames_IFrames)) s->only_these_frames = 2;
		else if (CFEqual(val, kVTDecompressionProperty_OnlyTheseFrames_KeyFrames)) s->only_these_frames = 3;
		return noErr;
	}
	if (CFEqual(key, kVTDecompressionPropertyKey_RealTime) ||
	    CFEqual(key, kVTDecompressionPropertyKey_ThreadCount) ||
	    CFEqual(key, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder)) {
		return noErr;
	}
	return kVTPropertyNotSupportedErr;
}

static OSStatus xnu_decoder_copy_supported_props(VTVideoDecoderRef dec, CFDictionaryRef *dictOut)
{
	XnuVideoDecoderStorage *s = CMBaseObjectGetDerivedStorage(VTVideoDecoderGetCMBaseObject(dec));
	if (!dictOut)
		return kVTParameterErr;
	if (!s->supported_props) {
		CFMutableDictionaryRef d = CFDictionaryCreateMutable(kCFAllocatorDefault, 4,
		    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
		if (!d)
			return kVTAllocationFailedErr;
		CFMutableDictionaryRef ro = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
		    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
		CFDictionarySetValue(d, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, ro);
		CFDictionarySetValue(d, kVTDecompressionPropertyKey_OnlyTheseFrames, ro);
		CFDictionarySetValue(d, kVTDecompressionPropertyKey_RealTime, ro);
		if (ro) CFRelease(ro);
		s->supported_props = d;
	}
	*dictOut = (CFDictionaryRef)CFRetain(s->supported_props);
	return noErr;
}

static OSStatus xnu_decoder_start_session(
    VTVideoDecoderRef dec,
    VTDecoderSessionRef session,
    CMVideoFormatDescriptionRef fmt)
{
	XnuVideoDecoderStorage *s = CMBaseObjectGetDerivedStorage(VTVideoDecoderGetCMBaseObject(dec));
	if (!s || !session || !fmt)
		return kVTParameterErr;

	CMVideoCodecType subtype = CMFormatDescriptionGetMediaSubType(fmt);
	uint32_t fourcc = map_codec_fourcc(subtype);
	if (!fourcc)
		fourcc = map_codec_fourcc(s->requested_codec);
	if (!fourcc)
		return kVTVideoDecoderUnsupportedDataFormatErr;

	CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fmt);
	if (dims.width <= 0 || dims.height <= 0 || dims.width > 4096 || dims.height > 2160)
		return kVTVideoDecoderUnsupportedDataFormatErr;

	pthread_mutex_lock(&s->mu);
	s->session = session;
	if (s->fmt) CFRelease(s->fmt);
	s->fmt = (CMVideoFormatDescriptionRef)CFRetain(fmt);
	s->nvdec_codec = fourcc;
	s->width = (uint32_t)dims.width;
	s->height = (uint32_t)dims.height;
	s->next_frame_id = 1;
	s->sent_extradata = 0;
	s->release_slot_mask = 0;
	s->frames_emitted = 0;
	extract_annexb_extradata(s, fmt);

	io_connect_t conn = 0;
	if (xnudrm_open_client(&conn) != 0) {
		if (xnu_debug_enabled()) fprintf(stderr, "XnuVideoDecoder: xnudrm_open_client failed\n");
		pthread_mutex_unlock(&s->mu);
		return kVTVideoDecoderNotAvailableNowErr;
	}

	struct xnudrm_nvdec_caps caps = {0};
	if (xnudrm_nvdec_call(conn, XNUDRM_NVDEC_IOCTL_CAPS, &caps, sizeof(caps)) != 0 ||
	    !(caps.codecs & codec_cap_bit(fourcc))) {
		if (xnu_debug_enabled()) fprintf(stderr, "XnuVideoDecoder: host caps=0x%x missing codec=0x%x\n", caps.codecs, fourcc);
		IOServiceClose(conn);
		pthread_mutex_unlock(&s->mu);
		return kVTVideoDecoderNotAvailableNowErr;
	}

	struct xnudrm_nvdec_create cr = {
		.codec_fourcc = fourcc,
		.width = s->width,
		.height = s->height,
	};
	if (s->extradata_len > 0 && s->extradata_len <= XNUDRM_NVDEC_MAX_EXTRADATA) {
		memcpy(cr.extradata, s->extradata, s->extradata_len);
		cr.extradata_len = s->extradata_len;
	}
	if (xnudrm_nvdec_call(conn, XNUDRM_NVDEC_IOCTL_CREATE, &cr, sizeof(cr)) != 0 || !cr.session_id) {
		if (xnu_debug_enabled()) fprintf(stderr, "XnuVideoDecoder: CREATE failed\n");
		IOServiceClose(conn);
		pthread_mutex_unlock(&s->mu);
		return kVTVideoDecoderNotAvailableNowErr;
	}

	uint8_t *va = NULL;
	uint64_t map_id = 0;
	if (xnudrm_nvdec_map_shm(conn, cr.shm_handle, cr.shm_size, &va, &map_id) != 0) {
		if (xnu_debug_enabled()) fprintf(stderr, "XnuVideoDecoder: MAP failed\n");
		struct xnudrm_nvdec_destroy ds = { .session_id = cr.session_id };
		xnudrm_nvdec_call(conn, XNUDRM_NVDEC_IOCTL_DESTROY, &ds, sizeof(ds));
		IOServiceClose(conn);
		pthread_mutex_unlock(&s->mu);
		return kVTVideoDecoderNotAvailableNowErr;
	}

	s->conn = conn;
	s->session_id = cr.session_id;
	s->shm_va = va;
	s->shm_size = cr.shm_size;
	s->map_id = map_id;

	CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(kCFAllocatorDefault, 6,
	    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	if (attrs) {
		SInt32 fmt_420v = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
		SInt32 fmt_420f = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
		SInt32 fmt_p010v = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
		SInt32 fmt_p010f = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
		CFNumberRef cf_420v = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &fmt_420v);
		CFNumberRef cf_420f = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &fmt_420f);
		CFNumberRef cf_p010v = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &fmt_p010v);
		CFNumberRef cf_p010f = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &fmt_p010f);
		const void *vals[4] = { cf_420v, cf_420f, cf_p010v, cf_p010f };
		CFArrayRef fmts = CFArrayCreate(kCFAllocatorDefault, vals, 4, &kCFTypeArrayCallBacks);
		CFDictionarySetValue(attrs, kCVPixelBufferPixelFormatTypeKey, fmts);

		SInt32 w = (SInt32)s->width;
		SInt32 h = (SInt32)s->height;
		CFNumberRef cw = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &w);
		CFNumberRef ch = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &h);
		CFDictionarySetValue(attrs, kCVPixelBufferWidthKey, cw);
		CFDictionarySetValue(attrs, kCVPixelBufferHeightKey, ch);

		CFDictionaryRef empty = CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0,
		    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
		CFDictionarySetValue(attrs, kCVPixelBufferIOSurfacePropertiesKey, empty);

		VTDecoderSessionSetPixelBufferAttributes(session, attrs);
		if (empty) CFRelease(empty);
		if (cw) CFRelease(cw);
		if (ch) CFRelease(ch);
		if (fmts) CFRelease(fmts);
		if (cf_420v) CFRelease(cf_420v);
		if (cf_420f) CFRelease(cf_420f);
		if (cf_p010v) CFRelease(cf_p010v);
		if (cf_p010f) CFRelease(cf_p010f);
		CFRelease(attrs);
	}

	if (xnu_debug_enabled()) {
		fprintf(stderr, "XnuVideoDecoder: started session=%u codec=0x%x %ux%u extradata=%u\n",
		    s->session_id, fourcc, s->width, s->height, s->extradata_len);
	}
	XVD_LOG("start_session OK session=%u codec=0x%x %ux%u extradata=%u nls=%u shm=%p",
	    s->session_id, fourcc, s->width, s->height, s->extradata_len, s->nal_len_size, s->shm_va);
	pthread_mutex_unlock(&s->mu);
	return noErr;
}

static const uint8_t *get_block_buffer_bytes(XnuVideoDecoderStorage *s, CMBlockBufferRef bb, size_t len)
{
	size_t len_at_off = 0;
	size_t total_len = 0;
	char *ptr = NULL;
	if (CMBlockBufferGetDataPointer(bb, 0, &len_at_off, &total_len, &ptr) == kCMBlockBufferNoErr &&
	    ptr && len_at_off >= len) {
		return (const uint8_t *)ptr;
	}

	if (len > s->scratch_cap) {
		size_t new_cap = len < 65536u ? 65536u : len;
		uint8_t *nb = realloc(s->scratch_buf, new_cap);
		if (!nb)
			return NULL;
		s->scratch_buf = nb;
		s->scratch_cap = new_cap;
	}
	if (CMBlockBufferCopyDataBytes(bb, 0, len, s->scratch_buf) != noErr)
		return NULL;
	return s->scratch_buf;
}

static size_t write_sample_to_shm(XnuVideoDecoderStorage *s, CMSampleBufferRef sbuf, int reset_flag)
{
	CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sbuf);
	if (!bb)
		return 0;
	size_t raw_len = CMBlockBufferGetDataLength(bb);
	if (raw_len == 0)
		return 0;

	uint8_t *dst = s->shm_va + XNUDRM_NVDEC_BITSTREAM_OFF;
	size_t cap = XNUDRM_NVDEC_BITSTREAM_CAP;
	size_t w = 0;

	if (reset_flag)
		s->sent_extradata = 0;

	if (s->nvdec_codec == XNUDRM_NVDEC_CODEC_H264 || s->nvdec_codec == XNUDRM_NVDEC_CODEC_HEVC) {
		uint32_t nls = s->nal_len_size;
		if (nls != 1 && nls != 2 && nls != 4)
			nls = 4;

		const uint8_t *src = get_block_buffer_bytes(s, bb, raw_len);
		if (!src)
			return 0;

		/* Check if this sample already carries parameter sets (e.g. dvhe/hev1/avc3 in-band headers). */
		int sample_has_ps = 0;
		size_t ps_total_len = 0;
		size_t scan = 0;
		while (scan + nls <= raw_len) {
			uint32_t nlen = 0;
			for (uint32_t k = 0; k < nls; k++)
				nlen = (nlen << 8) | src[scan + k];
			scan += nls;
			if (nlen == 0 || scan + nlen > raw_len)
				break;
			uint8_t nal0 = src[scan];
			int is_ps = 0;
			if (s->nvdec_codec == XNUDRM_NVDEC_CODEC_HEVC) {
				uint8_t nt = (nal0 >> 1) & 0x3Fu;
				is_ps = (nt == 32 || nt == 33 || nt == 34);
			} else {
				uint8_t nt = nal0 & 0x1Fu;
				is_ps = (nt == 7 || nt == 8);
			}
			if (is_ps) {
				sample_has_ps = 1;
				if (ps_total_len + 4 + nlen <= MAX_EXTRADATA_BUF)
					ps_total_len += 4 + nlen;
			}
			scan += nlen;
		}

		if (!sample_has_ps && !s->sent_extradata && s->extradata && s->extradata_len > 0 &&
		    w + s->extradata_len <= cap) {
			memcpy(dst + w, s->extradata, s->extradata_len);
			w += s->extradata_len;
			s->sent_extradata = 1;
		} else if (sample_has_ps) {
			s->sent_extradata = 1;
		}

		uint8_t *ps_buf = NULL;
		size_t ps_w = 0;
		if (sample_has_ps && ps_total_len > 0)
			ps_buf = malloc(ps_total_len);

		size_t pos = 0;
		while (pos + nls <= raw_len) {
			uint32_t nlen = 0;
			for (uint32_t k = 0; k < nls; k++)
				nlen = (nlen << 8) | src[pos + k];
			pos += nls;
			if (nlen == 0 || pos + nlen > raw_len)
				break;
			if (w + 4 + nlen > cap)
				break;
			if (ps_buf) {
				uint8_t nal0 = src[pos];
				int is_ps = 0;
				if (s->nvdec_codec == XNUDRM_NVDEC_CODEC_HEVC) {
					uint8_t nt = (nal0 >> 1) & 0x3Fu;
					is_ps = (nt == 32 || nt == 33 || nt == 34);
				} else {
					uint8_t nt = nal0 & 0x1Fu;
					is_ps = (nt == 7 || nt == 8);
				}
				if (is_ps && ps_w + 4 + nlen <= ps_total_len) {
					ps_buf[ps_w++] = 0; ps_buf[ps_w++] = 0; ps_buf[ps_w++] = 0; ps_buf[ps_w++] = 1;
					memcpy(ps_buf + ps_w, src + pos, nlen);
					ps_w += nlen;
				}
			}
			dst[w++] = 0; dst[w++] = 0; dst[w++] = 0; dst[w++] = 1;
			memcpy(dst + w, src + pos, nlen);
			w += nlen;
			pos += nlen;
		}

		if (ps_buf) {
			if (ps_w > 0) {
				free(s->extradata);
				s->extradata = ps_buf;
				s->extradata_len = (uint32_t)ps_w;
			} else {
				free(ps_buf);
			}
		}
	} else if (s->nvdec_codec == XNUDRM_NVDEC_CODEC_AV1 && !s->sent_extradata && s->extradata && s->extradata_len > 0) {
		if (raw_len > cap)
			raw_len = cap;
		const uint8_t *src = get_block_buffer_bytes(s, bb, raw_len);
		if (!src)
			return 0;
		/* Inspect leading OBUs (skipping an optional Temporal Delimiter OBU) for an existing Sequence Header (type 1). */
		size_t pos = 0;
		size_t td_end = 0;
		int has_seq_hdr = 0;
		for (int n = 0; n < 4 && pos < raw_len; n++) {
			uint8_t hdr = src[pos++];
			uint8_t obu_type = (hdr >> 3) & 0x0F;
			uint8_t ext_flag = (hdr >> 2) & 0x01;
			uint8_t has_size = (hdr >> 1) & 0x01;
			if (ext_flag) {
				if (pos >= raw_len) break;
				pos++;
			}
			uint64_t obu_size = 0;
			int size_ok = 1;
			if (has_size) {
				size_ok = 0;
				for (int i = 0; i < 8 && pos < raw_len; i++) {
					uint8_t b = src[pos++];
					obu_size |= (uint64_t)(b & 0x7Fu) << (7 * i);
					if (!(b & 0x80u)) {
						size_ok = 1;
						break;
					}
				}
			}
			if (obu_type == 1) {
				has_seq_hdr = 1;
				break;
			}
			if (obu_type == 2 && size_ok && pos + obu_size <= raw_len) {
				pos += (size_t)obu_size;
				td_end = pos;
				continue;
			}
			break;
		}

		if (!has_seq_hdr && (size_t)s->extradata_len + raw_len <= cap) {
			if (td_end > 0) {
				memcpy(dst + w, src, td_end);
				w += td_end;
			}
			memcpy(dst + w, s->extradata, s->extradata_len);
			w += s->extradata_len;
			memcpy(dst + w, src + td_end, raw_len - td_end);
			w += raw_len - td_end;
		} else {
			memcpy(dst, src, raw_len);
			w = raw_len;
		}
		s->sent_extradata = 1;
	} else {
		if (raw_len > cap)
			raw_len = cap;
		size_t len_at_off = 0, total_len = 0;
		char *ptr = NULL;
		if (CMBlockBufferGetDataPointer(bb, 0, &len_at_off, &total_len, &ptr) == kCMBlockBufferNoErr &&
		    ptr && len_at_off >= raw_len) {
			memcpy(dst, ptr, raw_len);
		} else if (CMBlockBufferCopyDataBytes(bb, 0, raw_len, dst) != noErr) {
			return 0;
		}
		w = raw_len;
	}

	return w;
}

static OSStatus xnu_decoder_decode_frame(
    VTVideoDecoderRef dec,
    void *frameRef,
    CMSampleBufferRef sbuf,
    VTDecodeFrameFlags frameFlags,
    VTDecodeInfoFlags *infoFlagsOut)
{
	XnuVideoDecoderStorage *s = CMBaseObjectGetDerivedStorage(VTVideoDecoderGetCMBaseObject(dec));
	XVD_LOG("decode_frame enter dec=%p ref=%p sbuf=%p flags=0x%x infoOut=%p conn=%u sess=%u",
	    dec, frameRef, sbuf, (unsigned)frameFlags, infoFlagsOut, s ? (unsigned)s->conn : 0u, s ? s->session_id : 0u);
	if (!s || !s->conn || !s->session_id)
		return kVTVideoDecoderBadDataErr;

	pthread_mutex_lock(&s->mu);
	if (s->invalidated) {
		pthread_mutex_unlock(&s->mu);
		return kVTInvalidSessionErr;
	}

	if (!sbuf) {
		drain_host_frames_locked(s, 1, 1, 0);
		pthread_mutex_unlock(&s->mu);
		return noErr;
	}

	int reset_flag = 0;
	CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sbuf, false);
	if (atts && CFArrayGetCount(atts) > 0) {
		CFDictionaryRef d = CFArrayGetValueAtIndex(atts, 0);
		CFBooleanRef rst = d ? CFDictionaryGetValue(d, kCMSampleBufferAttachmentKey_ResetDecoderBeforeDecoding) : NULL;
		if (rst && CFGetTypeID(rst) == CFBooleanGetTypeID() && CFBooleanGetValue(rst)) {
			reset_flag = 1;
			drain_host_frames_locked(s, 1, 1, 1);
			s->release_slot_mask = 0;
			if (s->invalidated) {
				pthread_mutex_unlock(&s->mu);
				return kVTInvalidSessionErr;
			}
		}
	}

	size_t bs_len = write_sample_to_shm(s, sbuf, reset_flag);
	XVD_LOG("decode_frame bs_len=%zu reset=%d", bs_len, reset_flag);
	if (bs_len == 0) {
		VTDecoderSessionRef session = s->session;
		pthread_mutex_unlock(&s->mu);
		if (session)
			VTDecoderSessionEmitDecodedFrame(session, frameRef, noErr, kVTDecodeInfo_FrameDropped, NULL);
		return noErr;
	}

	uint64_t fid = s->next_frame_id++;
	if (pending_push(s, fid, frameRef) != 0) {
		drain_host_frames_locked(s, 1, 1, 1);
		if (s->invalidated) {
			pthread_mutex_unlock(&s->mu);
			return kVTInvalidSessionErr;
		}
		if (pending_push(s, fid, frameRef) != 0) {
			VTDecoderSessionRef session = s->session;
			pthread_mutex_unlock(&s->mu);
			if (session)
				VTDecoderSessionEmitDecodedFrame(session, frameRef, kVTAllocationFailedErr, 0, NULL);
			return kVTAllocationFailedErr;
		}
	}

	CMTime pts = CMSampleBufferGetPresentationTimeStamp(sbuf);
	uint64_t pts_ns = CMTIME_IS_NUMERIC(pts) ? (uint64_t)(CMTimeGetSeconds(pts) * 1e9) : 0ULL;
	int do_not_output = !!(frameFlags & kVTDecodeFrame_DoNotOutputFrame);
	int is_sync = !do_not_output && !(frameFlags & kVTDecodeFrame_EnableAsynchronousDecompression);

	struct xnudrm_nvdec_decode req = {
		.session_id = s->session_id,
		.flags = (reset_flag ? XNUDRM_NVDEC_FLAG_RESET : 0u) | (is_sync ? XNUDRM_NVDEC_FLAG_SYNC : 0u),
		.frame_id = fid,
		.pts_ns = pts_ns,
		.bitstream_off = XNUDRM_NVDEC_BITSTREAM_OFF,
		.bitstream_len = (uint32_t)bs_len,
	};

	int rc = nvdec_call_ring_locked(s, XNUDRM_NVDEC_IOCTL_DECODE, &req);
	if (rc != 0) {
		XVD_LOG("decode_frame DECODE err=%d fid=%llu", rc, (unsigned long long)fid);
		void *dropped = pending_pop(s, fid);
		VTDecoderSessionRef session = s->session;
		pthread_mutex_unlock(&s->mu);
		if (dropped && session)
			VTDecoderSessionEmitDecodedFrame(session, dropped, kVTVideoDecoderBadDataErr, 0, NULL);
		return kVTVideoDecoderBadDataErr;
	}

	int emitted_current = 0;
	for (int iter = 0; iter < MAX_PENDING_FRAMES && req.has_frame; iter++) {
		if (req.out_frame_id == fid)
			emitted_current = 1;
		emit_decoded_from_shm_locked(s, &req);
		if (!req.more_frames || s->invalidated)
			break;
		memset(&req, 0, sizeof(req));
		req.session_id = s->session_id;
		if (nvdec_call_ring_locked(s, XNUDRM_NVDEC_IOCTL_PULL, &req) != 0)
			break;
	}

	if (do_not_output && !emitted_current && !s->invalidated) {
		void *dropped = pending_pop(s, fid);
		VTDecoderSessionRef session = s->session;
		if (dropped && session) {
			pthread_mutex_unlock(&s->mu);
			VTDecoderSessionEmitDecodedFrame(session, dropped, noErr, kVTDecodeInfo_FrameDropped, NULL);
			pthread_mutex_lock(&s->mu);
			emitted_current = 1;
		}
	}

	/* If caller asked for synchronous completion and frame is still in flight, poll with bounded waits (<=25ms/call). */
	int max_retries = (s->frames_emitted == 0) ? 24 :
	    (s->nvdec_codec == XNUDRM_NVDEC_CODEC_AV1 ? 2 : 8);
	for (int retry = 0; retry < max_retries && !emitted_current && is_sync && !s->invalidated; retry++) {
		struct xnudrm_nvdec_decode p = {
			.session_id = s->session_id,
			.flags = XNUDRM_NVDEC_FLAG_WAIT,
		};
		if (nvdec_call_ring_locked(s, XNUDRM_NVDEC_IOCTL_PULL, &p) != 0)
			break;
		if (!p.has_frame) {
			if (s->frames_emitted > 0 && s->nvdec_codec == XNUDRM_NVDEC_CODEC_AV1)
				break;
			continue;
		}
		if (p.out_frame_id == fid)
			emitted_current = 1;
		emit_decoded_from_shm_locked(s, &p);
		while (p.more_frames && !s->invalidated) {
			memset(&p, 0, sizeof(p));
			p.session_id = s->session_id;
			if (nvdec_call_ring_locked(s, XNUDRM_NVDEC_IOCTL_PULL, &p) != 0 || !p.has_frame)
				break;
			if (p.out_frame_id == fid)
				emitted_current = 1;
			emit_decoded_from_shm_locked(s, &p);
		}
	}

	if (infoFlagsOut && !emitted_current)
		*infoFlagsOut |= kVTDecodeInfo_Asynchronous;

	pthread_mutex_unlock(&s->mu);
	return noErr;
}

static Boolean xnu_decoder_can_accept_fmt(VTVideoDecoderRef dec, CMVideoFormatDescriptionRef fmt)
{
	XnuVideoDecoderStorage *s = CMBaseObjectGetDerivedStorage(VTVideoDecoderGetCMBaseObject(dec));
	if (!s || !fmt)
		return false;
	uint32_t fourcc = map_codec_fourcc(CMFormatDescriptionGetMediaSubType(fmt));
	CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fmt);
	return fourcc == s->nvdec_codec && (uint32_t)dims.width == s->width && (uint32_t)dims.height == s->height;
}

static OSStatus xnu_decoder_wait_for_async(VTVideoDecoderRef dec)
{
	XnuVideoDecoderStorage *s = CMBaseObjectGetDerivedStorage(VTVideoDecoderGetCMBaseObject(dec));
	if (!s || !s->mu_inited)
		return kVTInvalidSessionErr;
	pthread_mutex_lock(&s->mu);
	if (!s->invalidated && s->conn && s->session_id) {
		int empty_streak = 0;
		for (int iter = 0; iter < MAX_PENDING_FRAMES * 4 && pending_count(s) > 0 && !s->invalidated; iter++) {
			struct xnudrm_nvdec_decode p = {
				.session_id = s->session_id,
				.flags = XNUDRM_NVDEC_FLAG_WAIT,
			};
			if (nvdec_call_ring_locked(s, XNUDRM_NVDEC_IOCTL_PULL, &p) != 0)
				break;
			if (!p.has_frame) {
				int max_empty = (s->frames_emitted == 0) ? 60 :
				    (s->nvdec_codec == XNUDRM_NVDEC_CODEC_AV1 ? 3 : 16);
				if (++empty_streak >= max_empty)
					break;
				continue;
			}
			empty_streak = 0;
			emit_decoded_from_shm_locked(s, &p);
			if (!p.more_frames && pending_count(s) == 0)
				break;
		}
		/*
		 * VideoToolbox's WaitForAsynchronousFrames blocks in FigSemaphoreWaitRelative until EVERY
		 * previously-async frameRef is emitted. For non-outputting packets (e.g. AV1 invisible alt-ref
		 * show_frame=0 or decoder-buffered warmup packets), emit FrameDropped WITHOUT flushing NVDEC DPB
		 * so reference frames stay intact and playback never deadlocks.
		 */
		while (pending_count(s) > 0 && !s->invalidated) {
			void *ref = pending_pop_oldest(s);
			if (!ref)
				break;
			VTDecoderSessionRef session = s->session;
			if (session) {
				pthread_mutex_unlock(&s->mu);
				VTDecoderSessionEmitDecodedFrame(session, ref, noErr, kVTDecodeInfo_FrameDropped, NULL);
				pthread_mutex_lock(&s->mu);
			}
		}
	}
	pthread_mutex_unlock(&s->mu);
	return noErr;
}

static const XnuCMBaseClass kXnuBaseClass = {
	.version = 1,
	.derivedStorageSize = sizeof(XnuVideoDecoderStorage),
	.init = NULL,
	.invalidate = xnu_decoder_invalidate,
	.finalize = xnu_decoder_finalize,
	.copyDebugDescription = xnu_decoder_copy_debug_desc,
	.copyProperty = xnu_decoder_copy_property,
	.setProperty = xnu_decoder_set_property,
	.reserved = { NULL, NULL, NULL, NULL },
};

static const XnuVTVideoDecoderClass kXnuDecoderClass = {
	.version = 3,
	.startSession = xnu_decoder_start_session,
	.decodeFrame = xnu_decoder_decode_frame,
	.copySupportedPropertyDictionary = xnu_decoder_copy_supported_props,
	.reserved1 = NULL,
	.reserved2 = NULL,
	.canAcceptFormatDescription = xnu_decoder_can_accept_fmt,
	.waitForAsynchronousFrames = xnu_decoder_wait_for_async,
	.reserved3 = { NULL, NULL },
};

static const XnuCMBaseVTable kXnuDecoderVTable = {
	.version = 0,
	.baseClass = &kXnuBaseClass,
	.decoderClass = &kXnuDecoderClass,
};

static OSStatus create_instance_for_codec(
    CMVideoCodecType codecType,
    CMVideoCodecType fallbackCodec,
    CFAllocatorRef allocator,
    CFTypeRef *decoderOut)
{
	if (!decoderOut)
		return kVTParameterErr;
	*decoderOut = NULL;

	CFTypeRef obj = NULL;
	OSStatus err = CMDerivedObjectCreate(allocator, &kXnuDecoderVTable, VTVideoDecoderGetClassID(), &obj);
	if (err != noErr || !obj)
		return err ? err : kVTAllocationFailedErr;

	XnuVideoDecoderStorage *s = CMBaseObjectGetDerivedStorage(obj);
	memset(s, 0, sizeof(*s));
	pthread_mutex_init(&s->mu, NULL);
	pthread_cond_init(&s->copy_done_cv, NULL);
	s->mu_inited = 1;
	s->requested_codec = map_codec_fourcc(codecType) ? codecType : fallbackCodec;
	*decoderOut = obj;
	return noErr;
}

__attribute__((visibility("default")))
OSStatus XnuNVDECH264Decoder_CreateInstance(CMVideoCodecType codecType, CFAllocatorRef allocator, CFTypeRef *decoderOut)
{
	return create_instance_for_codec(codecType, kCMVideoCodecType_H264, allocator, decoderOut);
}

__attribute__((visibility("default")))
OSStatus XnuNVDECHEVCDecoder_CreateInstance(CMVideoCodecType codecType, CFAllocatorRef allocator, CFTypeRef *decoderOut)
{
	return create_instance_for_codec(codecType, kCMVideoCodecType_HEVC, allocator, decoderOut);
}

__attribute__((visibility("default")))
OSStatus XnuNVDECVP9Decoder_CreateInstance(CMVideoCodecType codecType, CFAllocatorRef allocator, CFTypeRef *decoderOut)
{
	return create_instance_for_codec(codecType, 'vp09', allocator, decoderOut);
}

__attribute__((visibility("default")))
OSStatus XnuNVDECAV1Decoder_CreateInstance(CMVideoCodecType codecType, CFAllocatorRef allocator, CFTypeRef *decoderOut)
{
	return create_instance_for_codec(codecType, 'av01', allocator, decoderOut);
}
