/* SPDX-License-Identifier: MIT */
/*
 * NVDEC hardware video decode bridge protocol over kexts/XnuDrm (AGXDeviceUserClient).
 * Requests travel via XNUDRM_IOCTL using vendor ioctl numbers >= XNUDRM_NVDEC_IOCTL_BASE;
 * large compressed bitstreams and decoded NV12 frames travel via zero-copy XNUDRM_MAP
 * shared memory regions whose handles start at XNUDRM_NVDEC_HANDLE_BASE.
 */
#ifndef XNUDRM_NVDEC_PROTO_H
#define XNUDRM_NVDEC_PROTO_H

#include <stdint.h>

#define XNUDRM_NVDEC_VERSION       2u

#define XNUDRM_NVDEC_IOCTL_BASE    0x58564400u /* 'XVD\0' */
#define XNUDRM_NVDEC_IOCTL_CAPS    0x58564400u
#define XNUDRM_NVDEC_IOCTL_CREATE  0x58564401u
#define XNUDRM_NVDEC_IOCTL_DESTROY 0x58564402u
#define XNUDRM_NVDEC_IOCTL_DECODE  0x58564403u
#define XNUDRM_NVDEC_IOCTL_PULL    0x58564404u
#define XNUDRM_NVDEC_IOCTL_FLUSH   0x58564405u

/* Reserved GEM/SHM handle namespace above virglrenderer handles. */
#define XNUDRM_NVDEC_HANDLE_BASE   0x7F000000u

/* Shared memory layout per decode session (total 44 MiB: 4 MiB bitstream + 40 MiB dynamic frame ring). */
#define XNUDRM_NVDEC_BITSTREAM_OFF 0u
#define XNUDRM_NVDEC_BITSTREAM_CAP (4u << 20)
#define XNUDRM_NVDEC_FRAME_OFF     (4u << 20)
#define XNUDRM_NVDEC_FRAME_CAP     (40u << 20)
#define XNUDRM_NVDEC_SHM_SIZE      (XNUDRM_NVDEC_FRAME_OFF + XNUDRM_NVDEC_FRAME_CAP)
#define XNUDRM_NVDEC_MAX_SLOTS     16u

/* Codec fourcc values (host/guest little-endian char constants). */
#define XNUDRM_NVDEC_CODEC_H264    0x61766331u /* 'avc1' */
#define XNUDRM_NVDEC_CODEC_HEVC    0x68766331u /* 'hvc1' */
#define XNUDRM_NVDEC_CODEC_VP9     0x76703039u /* 'vp09' */
#define XNUDRM_NVDEC_CODEC_AV1     0x61763031u /* 'av01' */

/* Capability bits returned in xnudrm_nvdec_caps.codecs. */
#define XNUDRM_NVDEC_CAP_H264      (1u << 0)
#define XNUDRM_NVDEC_CAP_HEVC      (1u << 1)
#define XNUDRM_NVDEC_CAP_VP9       (1u << 2)
#define XNUDRM_NVDEC_CAP_AV1       (1u << 3)

/* Decode flags. */
#define XNUDRM_NVDEC_FLAG_RESET      (1u << 0)
#define XNUDRM_NVDEC_FLAG_SYNC       (1u << 1) /* synchronous decode: bounded wait for output frame */
#define XNUDRM_NVDEC_FLAG_WAIT       (1u << 2) /* bounded wait on PULL instead of 0ms poll */
#define XNUDRM_NVDEC_FLAG_RING_SLOTS (1u << 3) /* reserved carries release_slot_mask (in) / out_slot (out) */

struct xnudrm_nvdec_caps {
	uint32_t version;
	uint32_t codecs;
	uint32_t max_width;
	uint32_t max_height;
	uint64_t total_frames;
	uint64_t active_sessions;
};

#define XNUDRM_NVDEC_MAX_EXTRADATA 1024u

struct xnudrm_nvdec_create {
	uint32_t codec_fourcc;
	uint32_t width;
	uint32_t height;
	uint32_t extradata_len;
	/* outputs */
	uint32_t session_id;
	uint32_t shm_handle;
	uint64_t shm_size;
	uint8_t extradata[XNUDRM_NVDEC_MAX_EXTRADATA];
};

struct xnudrm_nvdec_destroy {
	uint32_t session_id;
	uint32_t reserved;
};

struct xnudrm_nvdec_decode {
	uint32_t session_id;
	uint32_t flags;
	uint64_t frame_id;
	uint64_t pts_ns;
	uint32_t bitstream_off;
	uint32_t bitstream_len;
	/* outputs */
	uint32_t has_frame;
	uint32_t more_frames;
	uint64_t out_frame_id;
	uint64_t out_pts_ns;
	uint32_t width;
	uint32_t height;
	uint32_t y_off;
	uint32_t y_stride;
	uint32_t uv_off;
	uint32_t uv_stride;
	uint32_t full_range;
	uint32_t reserved; /* with XNUDRM_NVDEC_FLAG_RING_SLOTS: in=release_slot_mask (low 16b), out=out_slot */
};

#define XNUDRM_NVDEC_RELEASE_MASK(v) ((uint32_t)(v) & 0xFFFFu)
#define XNUDRM_NVDEC_OUT_SLOT(v)     ((uint32_t)(v) & 0xFFFFu)

#endif
