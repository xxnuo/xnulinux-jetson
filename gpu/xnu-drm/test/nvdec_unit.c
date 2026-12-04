// SPDX-License-Identifier: GPL-2.0-only
/* Unit test for xnudrmd_nvdec: decodes generated H.264, HEVC, and AV1 streams via nvv4l2decoder,
 * exercising multi-slot SHM ring ownership, async copy-ahead, and AV1 TD OBU flushing. */
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <gst/gst.h>
#include <gst/app/gstappsink.h>

#include "xnudrmd.h"
#include "xnudrm_nvdec_proto.h"

int verbose = 1;
int xnudrmd_pin(void *va, size_t len) { (void)va; (void)len; return 0; }
void xnudrmd_unpin(void *va) { (void)va; }
int xnudrmd_ranges(void *va, size_t len, struct xnudrm_range *rg, uint32_t max_bytes, int pinned, uint32_t *nr)
{
	(void)va; (void)len; (void)pinned;
	if (max_bytes < sizeof(*rg)) return -EMSGSIZE;
	rg[0].pa = 0x1000;
	rg[0].len = len;
	*nr = 1;
	return 0;
}

static void check_frame_luma(const uint8_t *shm, const struct xnudrm_nvdec_decode *d, int *nonzero_luma)
{
	assert(d->width == 640 && d->height == 360);
	assert((uint64_t)d->y_off + (uint64_t)d->y_stride * d->height <= XNUDRM_NVDEC_SHM_SIZE);
	assert((uint64_t)d->uv_off + (uint64_t)d->uv_stride * ((d->height + 1u) / 2u) <= XNUDRM_NVDEC_SHM_SIZE);
	const uint8_t *y = shm + d->y_off;
	uint8_t ymax = 0;
	for (uint32_t i = 0; i < d->height; i += 4)
		for (uint32_t j = 0; j < d->width; j += 16)
			if (y[i * d->y_stride + j] > ymax) ymax = y[i * d->y_stride + j];
	if (ymax > 30) *nonzero_luma = 1;
}

static void test_codec(const char *name, uint32_t fourcc, const char *enc_pipe, int sync_1to1)
{
	GError *err = NULL;
	char desc[512];
	snprintf(desc, sizeof(desc),
	    "videotestsrc num-buffers=8 is-live=false pattern=smpte ! "
	    "video/x-raw,width=640,height=360,framerate=30/1,format=NV12 ! %s ! "
	    "appsink name=esink sync=false", enc_pipe);
	GstElement *ep = gst_parse_launch(desc, &err);
	assert(ep && !err);
	GstElement *esink = gst_bin_get_by_name(GST_BIN(ep), "esink");
	assert(esink);
	assert(gst_element_set_state(ep, GST_STATE_PLAYING) != GST_STATE_CHANGE_FAILURE);

	struct xnudrm_nvdec_create cr = {
		.codec_fourcc = fourcc,
		.width = 640,
		.height = 360,
	};
	int rc = xnudrmd_nvdec_ioctl(1, XNUDRM_NVDEC_IOCTL_CREATE, (uint8_t *)&cr, sizeof(cr));
	assert(rc == 0 && cr.session_id > 0 && cr.shm_size == XNUDRM_NVDEC_SHM_SIZE);

	size_t shm_sz = 0;
	uint8_t *shm = xnudrmd_nvdec_session_shm_for_test(cr.session_id, &shm_sz);
	assert(shm && shm_sz == XNUDRM_NVDEC_SHM_SIZE);

	uint64_t next_fid = 1;
	int out_frames = 0;
	int nonzero_luma = 0;
	uint32_t release_mask = 0;
	uint32_t seen_slots_mask = 0;

	for (;;) {
		GstSample *samp = gst_app_sink_try_pull_sample(GST_APP_SINK(esink), 5 * GST_SECOND);
		if (!samp) {
			if (gst_app_sink_is_eos(GST_APP_SINK(esink)))
				break;
			continue;
		}
		GstBuffer *buf = gst_sample_get_buffer(samp);
		GstMapInfo mi;
		assert(gst_buffer_map(buf, &mi, GST_MAP_READ));
		assert(mi.size <= XNUDRM_NVDEC_BITSTREAM_CAP);

		size_t copy_len = mi.size;
		/* For AV1, strip any trailing 2-byte TD OBU to verify host TD injection flushes frame 1. */
		if (fourcc == XNUDRM_NVDEC_CODEC_AV1 && copy_len >= 2 &&
		    mi.data[copy_len - 2] == 0x12 && mi.data[copy_len - 1] == 0x00) {
			copy_len -= 2;
		}
		memcpy(shm + XNUDRM_NVDEC_BITSTREAM_OFF, mi.data, copy_len);

		struct xnudrm_nvdec_decode d = {
			.session_id = cr.session_id,
			.flags = XNUDRM_NVDEC_FLAG_RING_SLOTS | (sync_1to1 ? XNUDRM_NVDEC_FLAG_SYNC : 0u),
			.frame_id = next_fid,
			.pts_ns = next_fid * 33333333ULL,
			.bitstream_off = XNUDRM_NVDEC_BITSTREAM_OFF,
			.bitstream_len = (uint32_t)copy_len,
			.reserved = release_mask,
		};
		release_mask = 0;
		gst_buffer_unmap(buf, &mi);
		gst_sample_unref(samp);

		rc = xnudrmd_nvdec_ioctl(1, XNUDRM_NVDEC_IOCTL_DECODE, (uint8_t *)&d, sizeof(d));
		assert(rc == 0);

		/* Cold-start first frame may exceed 30ms single-call cap; poll with bounded WAIT. */
		for (int retry = 0; sync_1to1 && !d.has_frame && retry < 8; retry++) {
			struct xnudrm_nvdec_decode p = {
				.session_id = cr.session_id,
				.flags = XNUDRM_NVDEC_FLAG_RING_SLOTS | XNUDRM_NVDEC_FLAG_WAIT,
				.reserved = release_mask,
			};
			release_mask = 0;
			assert(xnudrmd_nvdec_ioctl(1, XNUDRM_NVDEC_IOCTL_PULL, (uint8_t *)&p, sizeof(p)) == 0);
			d = p;
		}
		if (sync_1to1)
			assert(d.has_frame == 1);

		while (d.has_frame) {
			uint32_t sl = XNUDRM_NVDEC_OUT_SLOT(d.reserved);
			assert(sl < XNUDRM_NVDEC_MAX_SLOTS);
			seen_slots_mask |= (1u << sl);
			assert(d.out_frame_id >= 1 && d.out_frame_id <= next_fid);
			check_frame_luma(shm, &d, &nonzero_luma);
			release_mask |= (1u << sl);
			out_frames++;
			if (!d.more_frames) break;
			struct xnudrm_nvdec_decode p = {
				.session_id = cr.session_id,
				.flags = XNUDRM_NVDEC_FLAG_RING_SLOTS,
				.reserved = release_mask,
			};
			release_mask = 0;
			assert(xnudrmd_nvdec_ioctl(1, XNUDRM_NVDEC_IOCTL_PULL, (uint8_t *)&p, sizeof(p)) == 0);
			d = p;
		}
		next_fid++;
	}

	struct xnudrm_nvdec_decode fl = {
		.session_id = cr.session_id,
		.flags = XNUDRM_NVDEC_FLAG_RING_SLOTS,
		.reserved = release_mask,
	};
	release_mask = 0;
	assert(xnudrmd_nvdec_ioctl(1, XNUDRM_NVDEC_IOCTL_FLUSH, (uint8_t *)&fl, sizeof(fl)) == 0);
	for (int iter = 0; iter < 50 && (fl.has_frame || fl.more_frames); iter++) {
		if (fl.has_frame) {
			uint32_t sl = XNUDRM_NVDEC_OUT_SLOT(fl.reserved);
			assert(sl < XNUDRM_NVDEC_MAX_SLOTS);
			seen_slots_mask |= (1u << sl);
			check_frame_luma(shm, &fl, &nonzero_luma);
			release_mask |= (1u << sl);
			out_frames++;
		}
		if (!fl.more_frames) break;
		memset(&fl, 0, sizeof(fl));
		fl.session_id = cr.session_id;
		fl.flags = XNUDRM_NVDEC_FLAG_RING_SLOTS;
		fl.reserved = release_mask;
		release_mask = 0;
		assert(xnudrmd_nvdec_ioctl(1, XNUDRM_NVDEC_IOCTL_PULL, (uint8_t *)&fl, sizeof(fl)) == 0);
	}

	struct xnudrm_nvdec_destroy ds = { .session_id = cr.session_id };
	assert(xnudrmd_nvdec_ioctl(1, XNUDRM_NVDEC_IOCTL_DESTROY, (uint8_t *)&ds, sizeof(ds)) == 0);

	gst_element_set_state(ep, GST_STATE_NULL);
	gst_object_unref(esink);
	gst_object_unref(ep);

	printf("nvdec_unit %s: in=%llu out=%d nonzero_luma=%d slots_mask=0x%x\n",
	    name, (unsigned long long)(next_fid - 1), out_frames, nonzero_luma, seen_slots_mask);
	assert(out_frames >= 6 && nonzero_luma == 1);
	assert(seen_slots_mask != 0);
	if (sync_1to1)
		assert(out_frames == (int)(next_fid - 1));
}

static double monotonic_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

static void test_partial_codec_teardown(const char *tag, uint32_t fourcc, const uint8_t *frag, size_t frag_len, int use_drop_client)
{
	struct xnudrm_nvdec_create cr = {
		.codec_fourcc = fourcc,
		.width = 1920,
		.height = 1080,
	};
	assert(xnudrmd_nvdec_ioctl(42, XNUDRM_NVDEC_IOCTL_CREATE, (uint8_t *)&cr, sizeof(cr)) == 0);
	size_t shm_sz = 0;
	uint8_t *shm = xnudrmd_nvdec_session_shm_for_test(cr.session_id, &shm_sz);
	assert(shm && shm_sz >= XNUDRM_NVDEC_BITSTREAM_OFF + frag_len);
	memcpy(shm + XNUDRM_NVDEC_BITSTREAM_OFF, frag, frag_len);

	struct xnudrm_nvdec_decode d = {
		.session_id = cr.session_id,
		.flags = XNUDRM_NVDEC_FLAG_RING_SLOTS,
		.frame_id = 1,
		.pts_ns = 33333333ULL,
		.bitstream_off = XNUDRM_NVDEC_BITSTREAM_OFF,
		.bitstream_len = (uint32_t)frag_len,
	};
	assert(xnudrmd_nvdec_ioctl(42, XNUDRM_NVDEC_IOCTL_DECODE, (uint8_t *)&d, sizeof(d)) == 0);

	/* Unrelated client teardown must NEVER contend with active NVDEC session locks. */
	double t0 = monotonic_ms();
	xnudrmd_nvdec_drop_client(999);
	double drop_unrelated_ms = monotonic_ms() - t0;
	assert(drop_unrelated_ms < 50.0);

	double t1 = monotonic_ms();
	if (use_drop_client) {
		xnudrmd_nvdec_drop_client(42);
	} else {
		struct xnudrm_nvdec_destroy ds = { .session_id = cr.session_id };
		assert(xnudrmd_nvdec_ioctl(42, XNUDRM_NVDEC_IOCTL_DESTROY, (uint8_t *)&ds, sizeof(ds)) == 0);
	}
	double td_ms = monotonic_ms() - t1;
	printf("nvdec_unit %s: unrelated_drop=%.2f ms teardown=%.2f ms\n", tag, drop_unrelated_ms, td_ms);
	assert(td_ms < 3000.0);
}

static void test_partial_destroy_and_drop_isolation(uint32_t codecs)
{
	static const uint8_t h264_partial[] = { 0x00, 0x00, 0x00, 0x01, 0x41, 0x9a, 0x00, 0x00 };
	static const uint8_t hevc_partial[] = { 0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0x00, 0x00 };

	if (codecs & XNUDRM_NVDEC_CAP_H264) {
		test_partial_codec_teardown("h264-partial-destroy", XNUDRM_NVDEC_CODEC_H264, h264_partial, sizeof(h264_partial), 0);
		test_partial_codec_teardown("h264-partial-drop", XNUDRM_NVDEC_CODEC_H264, h264_partial, sizeof(h264_partial), 1);
	}
	if (codecs & XNUDRM_NVDEC_CAP_HEVC) {
		test_partial_codec_teardown("hevc-partial-destroy", XNUDRM_NVDEC_CODEC_HEVC, hevc_partial, sizeof(hevc_partial), 0);
		test_partial_codec_teardown("hevc-partial-drop", XNUDRM_NVDEC_CODEC_HEVC, hevc_partial, sizeof(hevc_partial), 1);
	}
}

int main(void)
{
	gst_init(NULL, NULL);

	struct xnudrm_nvdec_caps caps = {0};
	assert(xnudrmd_nvdec_ioctl(1, XNUDRM_NVDEC_IOCTL_CAPS, (uint8_t *)&caps, sizeof(caps)) == 0);
	printf("nvdec_unit caps=0x%x version=%u\n", caps.codecs, caps.version);
	assert(caps.version == XNUDRM_NVDEC_VERSION);
	assert(caps.codecs & XNUDRM_NVDEC_CAP_H264);

	if (gst_element_factory_find("nvv4l2h264enc")) {
		test_codec("h264-sync", XNUDRM_NVDEC_CODEC_H264,
		    "nvvidconv ! video/x-raw(memory:NVMM),format=NV12 ! nvv4l2h264enc ! h264parse ! video/x-h264,stream-format=byte-stream,alignment=au", 1);
		test_codec("h264-async-ring", XNUDRM_NVDEC_CODEC_H264,
		    "nvvidconv ! video/x-raw(memory:NVMM),format=NV12 ! nvv4l2h264enc ! h264parse ! video/x-h264,stream-format=byte-stream,alignment=au", 0);
	} else {
		test_codec("h264-sync", XNUDRM_NVDEC_CODEC_H264,
		    "videoconvert ! video/x-raw,format=I420 ! x264enc speed-preset=ultrafast ! h264parse ! video/x-h264,stream-format=byte-stream,alignment=au", 1);
		test_codec("h264-async-ring", XNUDRM_NVDEC_CODEC_H264,
		    "videoconvert ! video/x-raw,format=I420 ! x264enc speed-preset=ultrafast ! h264parse ! video/x-h264,stream-format=byte-stream,alignment=au", 0);
	}
	if (gst_element_factory_find("x264enc")) {
		test_codec("h264-bframes3-sync", XNUDRM_NVDEC_CODEC_H264,
		    "videoconvert ! video/x-raw,format=I420 ! x264enc bframes=3 speed-preset=ultrafast ! h264parse ! video/x-h264,stream-format=byte-stream,alignment=au", 1);
	}
	if (caps.codecs & XNUDRM_NVDEC_CAP_HEVC) {
		if (gst_element_factory_find("nvv4l2h265enc")) {
			test_codec("hevc-sync", XNUDRM_NVDEC_CODEC_HEVC,
			    "nvvidconv ! video/x-raw(memory:NVMM),format=NV12 ! nvv4l2h265enc ! h265parse ! video/x-h265,stream-format=byte-stream,alignment=au", 1);
		}
	}
	if ((caps.codecs & XNUDRM_NVDEC_CAP_AV1) && gst_element_factory_find("av1enc") && gst_element_factory_find("av1parse")) {
		test_codec("av1-sync", XNUDRM_NVDEC_CODEC_AV1,
		    "videoconvert ! video/x-raw,format=I420 ! av1enc ! av1parse ! video/x-av1,stream-format=obu-stream,alignment=tu", 1);
	}
	test_partial_destroy_and_drop_isolation(caps.codecs);
	printf("NVDEC_UNIT_PASS\n");
	return 0;
}
