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
	int mu_inited;
	int invalidated;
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

static void copy_nv12_plane_to_p010(uint8_t *dst_base, size_t dst_stride_bytes,
    const uint8_t *src_base, size_t src_stride_bytes, uint32_t w, uint32_t h)
{
	for (uint32_t r = 0; r < h; r++) {
		uint16_t *dst = (uint16_t *)(dst_base + (size_t)r * dst_stride_bytes);
		const uint8_t *src = src_base + (size_t)r * src_stride_bytes;
		uint32_t x = 0;
#if defined(__aarch64__)
		for (; x + 16u <= w; x += 16u) {
			uint8x16_t v = vld1q_u8(src + x);
			uint16x8_t lo = vshll_n_u8(vget_low_u8(v), 8);
			uint16x8_t hi = vshll_high_n_u8(v, 8);
			vst1q_u16(dst + x, lo);
			vst1q_u16(dst + x + 8u, hi);
		}
#endif
		for (; x < w; x++)
			dst[x] = (uint16_t)src[x] << 8;
	}
}

static OSStatus emit_decoded_from_shm(XnuVideoDecoderStorage *s, const struct xnudrm_nvdec_decode *d)
{
	void *frame_ref = pending_pop(s, d->out_frame_id);
	if (!frame_ref)
		frame_ref = pending_pop_oldest(s);
	if (!frame_ref)
		return noErr;

	CVPixelBufferRef pb = NULL;
	CVPixelBufferPoolRef pool = VTDecoderSessionGetPixelBufferPool(s->session);
	CVReturn cvr = kCVReturnError;
	if (pool)
		cvr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
	if (cvr != kCVReturnSuccess || !pb) {
		OSStatus st = VTDecoderSessionCreatePixelBuffer(s->session, NULL, &pb);
		if (st != noErr || !pb) {
			VTDecoderSessionEmitDecodedFrame(s->session, frame_ref, kVTAllocationFailedErr, 0, NULL);
			return kVTAllocationFailedErr;
		}
	}

	cvr = CVPixelBufferLockBaseAddress(pb, 0);
	if (cvr != kCVReturnSuccess) {
		CVPixelBufferRelease(pb);
		VTDecoderSessionEmitDecodedFrame(s->session, frame_ref, kVTVideoDecoderBadDataErr, 0, NULL);
		return kVTVideoDecoderBadDataErr;
	}

	uint32_t w = d->width;
	uint32_t h = d->height;
	size_t pb_w = CVPixelBufferGetWidth(pb);
	size_t pb_h = CVPixelBufferGetHeight(pb);
	if (pb_w < w) w = (uint32_t)pb_w;
	if (pb_h < h) h = (uint32_t)pb_h;

	if (CVPixelBufferIsPlanar(pb) && CVPixelBufferGetPlaneCount(pb) >= 2 &&
	    (uint64_t)d->y_off + (uint64_t)d->y_stride * h <= s->shm_size &&
	    (uint64_t)d->uv_off + (uint64_t)d->uv_stride * ((h + 1u) / 2u) <= s->shm_size) {
		uint8_t *dst_y = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
		size_t dst_y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
		const uint8_t *src_y = s->shm_va + d->y_off;

		uint8_t *dst_uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
		size_t dst_uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
		const uint8_t *src_uv = s->shm_va + d->uv_off;
		uint32_t uv_h = (h + 1u) / 2u;
		size_t pb_uv_h = CVPixelBufferGetHeightOfPlane(pb, 1);
		if (pb_uv_h < uv_h) uv_h = (uint32_t)pb_uv_h;
		uint32_t uv_w = (w + 1u) & ~1u;

		if (dst_y && dst_uv && d->y_stride >= w && d->uv_stride >= uv_w) {
			OSType pf = CVPixelBufferGetPixelFormatType(pb);
			int is_p010 = (pf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
			    pf == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);

			if (is_p010) {
				if (dst_y_stride >= (size_t)w * 2u && dst_uv_stride >= (size_t)uv_w * 2u) {
					copy_nv12_plane_to_p010(dst_y, dst_y_stride, src_y, d->y_stride, w, h);
					copy_nv12_plane_to_p010(dst_uv, dst_uv_stride, src_uv, d->uv_stride, uv_w, uv_h);
				}
			} else if (dst_y_stride >= w && dst_uv_stride >= uv_w) {
				if (dst_y_stride == d->y_stride) {
					memcpy(dst_y, src_y, (size_t)dst_y_stride * h);
				} else {
					for (uint32_t r = 0; r < h; r++)
						memcpy(dst_y + (size_t)r * dst_y_stride, src_y + (size_t)r * d->y_stride, w);
				}
				if (dst_uv_stride == d->uv_stride) {
					memcpy(dst_uv, src_uv, (size_t)dst_uv_stride * uv_h);
				} else {
					for (uint32_t r = 0; r < uv_h; r++)
						memcpy(dst_uv + (size_t)r * dst_uv_stride, src_uv + (size_t)r * d->uv_stride, uv_w);
				}
			}
		}
	}

	CVPixelBufferUnlockBaseAddress(pb, 0);
	OSStatus emit_st = VTDecoderSessionEmitDecodedFrame(s->session, frame_ref, noErr, 0, pb);
	XVD_LOG("emit_decoded pb=%p %ux%u emit_st=%d", pb, w, h, (int)emit_st);
	CVPixelBufferRelease(pb);
	return emit_st;
}

static void drain_host_frames_locked(XnuVideoDecoderStorage *s, int send_flush, int emit_frames, int drop_remaining)
{
	if (!s->conn || !s->session_id)
		goto drop_pending;

	if (send_flush) {
		struct xnudrm_nvdec_decode fl = { .session_id = s->session_id };
		if (xnudrm_nvdec_call(s->conn, XNUDRM_NVDEC_IOCTL_FLUSH, &fl, sizeof(fl)) == 0) {
			for (int iter = 0; iter < MAX_PENDING_FRAMES * 2; iter++) {
				if (fl.has_frame && emit_frames && s->session)
					emit_decoded_from_shm(s, &fl);
				if (!fl.more_frames)
					break;
				memset(&fl, 0, sizeof(fl));
				fl.session_id = s->session_id;
				if (xnudrm_nvdec_call(s->conn, XNUDRM_NVDEC_IOCTL_PULL, &fl, sizeof(fl)) != 0)
					break;
			}
		}
	}

drop_pending:
	if (drop_remaining) {
		for (;;) {
			void *ref = pending_pop_oldest(s);
			if (!ref) break;
			if (s->session)
				VTDecoderSessionEmitDecodedFrame(s->session, ref, noErr, kVTDecodeInfo_FrameDropped, NULL);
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
	if (s->mu_inited) {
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

	if ((s->nvdec_codec == XNUDRM_NVDEC_CODEC_H264 || s->nvdec_codec == XNUDRM_NVDEC_CODEC_HEVC) &&
	    !s->sent_extradata && s->extradata && s->extradata_len > 0 && w + s->extradata_len <= cap) {
		memcpy(dst + w, s->extradata, s->extradata_len);
		w += s->extradata_len;
		s->sent_extradata = 1;
	}

	if (s->nvdec_codec == XNUDRM_NVDEC_CODEC_H264 || s->nvdec_codec == XNUDRM_NVDEC_CODEC_HEVC) {
		uint32_t nls = s->nal_len_size;
		if (nls != 1 && nls != 2 && nls != 4)
			nls = 4;

		uint8_t *tmp = malloc(raw_len);
		if (!tmp)
			return 0;
		if (CMBlockBufferCopyDataBytes(bb, 0, raw_len, tmp) != noErr) {
			free(tmp);
			return 0;
		}
		size_t pos = 0;
		while (pos + nls <= raw_len) {
			uint32_t nlen = 0;
			for (uint32_t k = 0; k < nls; k++)
				nlen = (nlen << 8) | tmp[pos + k];
			pos += nls;
			if (nlen == 0 || pos + nlen > raw_len)
				break;
			if (w + 4 + nlen > cap)
				break;
			dst[w++] = 0; dst[w++] = 0; dst[w++] = 0; dst[w++] = 1;
			memcpy(dst + w, tmp + pos, nlen);
			w += nlen;
			pos += nlen;
		}
		free(tmp);
	} else if (s->nvdec_codec == XNUDRM_NVDEC_CODEC_AV1 && !s->sent_extradata && s->extradata && s->extradata_len > 0) {
		if (raw_len > cap)
			raw_len = cap;
		uint8_t *tmp = malloc(raw_len);
		if (!tmp)
			return 0;
		if (CMBlockBufferCopyDataBytes(bb, 0, raw_len, tmp) != noErr) {
			free(tmp);
			return 0;
		}
		/* Inspect leading OBUs (skipping an optional Temporal Delimiter OBU) for an existing Sequence Header (type 1). */
		size_t pos = 0;
		size_t td_end = 0;
		int has_seq_hdr = 0;
		for (int n = 0; n < 4 && pos < raw_len; n++) {
			uint8_t hdr = tmp[pos++];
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
					uint8_t b = tmp[pos++];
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
				memcpy(dst + w, tmp, td_end);
				w += td_end;
			}
			memcpy(dst + w, s->extradata, s->extradata_len);
			w += s->extradata_len;
			memcpy(dst + w, tmp + td_end, raw_len - td_end);
			w += raw_len - td_end;
		} else {
			memcpy(dst, tmp, raw_len);
			w = raw_len;
		}
		s->sent_extradata = 1;
		free(tmp);
	} else {
		if (raw_len > cap)
			raw_len = cap;
		if (CMBlockBufferCopyDataBytes(bb, 0, raw_len, dst) != noErr)
			return 0;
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
		}
	}

	size_t bs_len = write_sample_to_shm(s, sbuf, reset_flag);
	XVD_LOG("decode_frame bs_len=%zu reset=%d", bs_len, reset_flag);
	if (bs_len == 0) {
		VTDecoderSessionEmitDecodedFrame(s->session, frameRef, noErr, kVTDecodeInfo_FrameDropped, NULL);
		pthread_mutex_unlock(&s->mu);
		return noErr;
	}

	uint64_t fid = s->next_frame_id++;
	if (pending_push(s, fid, frameRef) != 0) {
		drain_host_frames_locked(s, 1, 1, 1);
		if (pending_push(s, fid, frameRef) != 0) {
			VTDecoderSessionEmitDecodedFrame(s->session, frameRef, kVTAllocationFailedErr, 0, NULL);
			pthread_mutex_unlock(&s->mu);
			return kVTAllocationFailedErr;
		}
	}

	CMTime pts = CMSampleBufferGetPresentationTimeStamp(sbuf);
	uint64_t pts_ns = CMTIME_IS_NUMERIC(pts) ? (uint64_t)(CMTimeGetSeconds(pts) * 1e9) : 0ULL;
	int is_sync = !(frameFlags & kVTDecodeFrame_EnableAsynchronousDecompression);

	struct xnudrm_nvdec_decode req = {
		.session_id = s->session_id,
		.flags = (reset_flag ? XNUDRM_NVDEC_FLAG_RESET : 0u) | (is_sync ? XNUDRM_NVDEC_FLAG_SYNC : 0u),
		.frame_id = fid,
		.pts_ns = pts_ns,
		.bitstream_off = XNUDRM_NVDEC_BITSTREAM_OFF,
		.bitstream_len = (uint32_t)bs_len,
	};

	int rc = xnudrm_nvdec_call(s->conn, XNUDRM_NVDEC_IOCTL_DECODE, &req, sizeof(req));
	if (rc != 0) {
		XVD_LOG("decode_frame DECODE err=%d fid=%llu", rc, (unsigned long long)fid);
		void *dropped = pending_pop(s, fid);
		if (dropped)
			VTDecoderSessionEmitDecodedFrame(s->session, dropped, kVTVideoDecoderBadDataErr, 0, NULL);
		pthread_mutex_unlock(&s->mu);
		return kVTVideoDecoderBadDataErr;
	}

	int emitted_current = 0;
	for (int iter = 0; iter < MAX_PENDING_FRAMES && req.has_frame; iter++) {
		if (req.out_frame_id == fid)
			emitted_current = 1;
		emit_decoded_from_shm(s, &req);
		if (!req.more_frames)
			break;
		memset(&req, 0, sizeof(req));
		req.session_id = s->session_id;
		if (xnudrm_nvdec_call(s->conn, XNUDRM_NVDEC_IOCTL_PULL, &req, sizeof(req)) != 0)
			break;
	}

	/* If caller asked for synchronous completion and frame is still in flight, poll with bounded wait. */
	for (int retry = 0; retry < 4 && !emitted_current && is_sync; retry++) {
		struct xnudrm_nvdec_decode p = {
			.session_id = s->session_id,
			.flags = XNUDRM_NVDEC_FLAG_WAIT,
		};
		if (xnudrm_nvdec_call(s->conn, XNUDRM_NVDEC_IOCTL_PULL, &p, sizeof(p)) != 0 || !p.has_frame)
			break;
		if (p.out_frame_id == fid)
			emitted_current = 1;
		emit_decoded_from_shm(s, &p);
		while (p.more_frames) {
			memset(&p, 0, sizeof(p));
			p.session_id = s->session_id;
			if (xnudrm_nvdec_call(s->conn, XNUDRM_NVDEC_IOCTL_PULL, &p, sizeof(p)) != 0 || !p.has_frame)
				break;
			if (p.out_frame_id == fid)
				emitted_current = 1;
			emit_decoded_from_shm(s, &p);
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
		for (int iter = 0; iter < 8 && pending_count(s) > 0; iter++) {
			struct xnudrm_nvdec_decode p = {
				.session_id = s->session_id,
				.flags = XNUDRM_NVDEC_FLAG_WAIT,
			};
			if (xnudrm_nvdec_call(s->conn, XNUDRM_NVDEC_IOCTL_PULL, &p, sizeof(p)) != 0 || !p.has_frame)
				break;
			emit_decoded_from_shm(s, &p);
			if (!p.more_frames && pending_count(s) == 0)
				break;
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
