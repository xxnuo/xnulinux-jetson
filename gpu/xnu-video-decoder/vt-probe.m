// SPDX-License-Identifier: MIT
/*
 * vt-probe.m: Verify macOS VideoToolbox hardware decode support and run a live decode
 * through AVAssetReader + VTDecompressionSession requiring hardware acceleration.
 */
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>

static double now_ms(void)
{
	static mach_timebase_info_data_t tb;
	if (!tb.denom) mach_timebase_info(&tb);
	return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

typedef struct {
	int decoded_frames;
	int failed_frames;
	int nonzero_luma;
} DecodeStats;

static void check_hw_support(void)
{
	if (@available(macOS 11.0, *)) {
		VTRegisterSupplementalVideoDecoderIfAvailable('vp09');
	}
	struct { const char *name; CMVideoCodecType fcc; } codecs[] = {
		{ "avc1", kCMVideoCodecType_H264 },
		{ "hvc1", kCMVideoCodecType_HEVC },
		{ "vp09", 'vp09' },
		{ "av01", 'av01' },
	};
	for (size_t i = 0; i < sizeof(codecs) / sizeof(codecs[0]); i++) {
		Boolean ok = VTIsHardwareDecodeSupported(codecs[i].fcc);
		printf("VT_HW_SUPPORT %s=%s\n", codecs[i].name, ok ? "YES" : "NO");
	}
}

static int decode_movie(const char *path, int require_hw)
{
	NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
	AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
	__block NSArray<AVAssetTrack *> *tracks = nil;
	dispatch_semaphore_t trackSem = dispatch_semaphore_create(0);
	[asset loadTracksWithMediaType:AVMediaTypeVideo completionHandler:^(NSArray<AVAssetTrack *> *t, NSError *loadErr) {
		(void)loadErr;
		tracks = t;
		dispatch_semaphore_signal(trackSem);
	}];
	dispatch_semaphore_wait(trackSem, DISPATCH_TIME_FOREVER);
	if (tracks.count == 0) {
		fprintf(stderr, "vt-probe: no video track in %s\n", path);
		return 2;
	}

	AVAssetTrack *track = tracks.firstObject;
	NSError *err = nil;
	AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
	if (!reader) {
		fprintf(stderr, "vt-probe: AVAssetReader error: %s\n", err.localizedDescription.UTF8String);
		return 3;
	}
	AVAssetReaderTrackOutput *out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:nil];
	out.alwaysCopiesSampleData = NO;
	[reader addOutput:out];
	if (![reader startReading]) {
		fprintf(stderr, "vt-probe: startReading failed: %s\n", reader.error.localizedDescription.UTF8String);
		return 4;
	}

	__block NSArray *descs = nil;
	dispatch_semaphore_t descSem = dispatch_semaphore_create(0);
	[track loadValuesAsynchronouslyForKeys:@[@"formatDescriptions"] completionHandler:^{
		descs = track.formatDescriptions;
		dispatch_semaphore_signal(descSem);
	}];
	dispatch_semaphore_wait(descSem, DISPATCH_TIME_FOREVER);
	if (descs.count == 0) {
		fprintf(stderr, "vt-probe: empty formatDescriptions\n");
		return 5;
	}
	CMFormatDescriptionRef fmt = (__bridge CMFormatDescriptionRef)descs.firstObject;

	CFMutableDictionaryRef spec = CFDictionaryCreateMutable(kCFAllocatorDefault, 2,
	    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	if (require_hw) {
		CFDictionarySetValue(spec,
		    kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder,
		    kCFBooleanTrue);
	}

	__block DecodeStats stats = {0};
	VTDecompressionSessionRef sess = NULL;
	OSStatus st = VTDecompressionSessionCreate(kCFAllocatorDefault, fmt, spec, NULL, NULL, &sess);
	CFRelease(spec);
	if (st != noErr || !sess) {
		fprintf(stderr, "vt-probe: VTDecompressionSessionCreate failed (%d)\n", (int)st);
		return 6;
	}

	CFBooleanRef usingHW = kCFBooleanFalse;
	VTSessionCopyProperty(sess, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
	    kCFAllocatorDefault, &usingHW);
	printf("VT_USING_HW=%s\n", (usingHW && CFBooleanGetValue(usingHW)) ? "YES" : "NO");
	if (usingHW) CFRelease(usingHW);

	double t0 = now_ms();
	CMSampleBufferRef sbuf = NULL;
	while ((sbuf = [out copyNextSampleBuffer]) != NULL) {
		CMItemCount nsamples = CMSampleBufferGetNumSamples(sbuf);
		CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sbuf);
		if (nsamples <= 0 || !bb) {
			CFRelease(sbuf);
			continue;
		}
		for (CMItemIndex idx = 0; idx < nsamples; idx++) {
			CMSampleBufferRef one = NULL;
			if (nsamples == 1) {
				one = (CMSampleBufferRef)CFRetain(sbuf);
			} else {
				OSStatus cpst = CMSampleBufferCopySampleBufferForRange(
				    kCFAllocatorDefault, sbuf, CFRangeMake(idx, 1), &one);
				if (cpst != noErr || !one) continue;
			}
			VTDecodeInfoFlags infoFlags = 0;
			st = VTDecompressionSessionDecodeFrameWithOutputHandler(sess, one, 0, &infoFlags,
			    ^(OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef imageBuffer,
			      CMTime pts, CMTime dur) {
				(void)flags; (void)pts; (void)dur;
				if (status == noErr && imageBuffer) {
					stats.decoded_frames++;
					if (CVPixelBufferLockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
						size_t h = CVPixelBufferGetHeight(imageBuffer);
						size_t w = CVPixelBufferGetWidth(imageBuffer);
						const uint8_t *y = CVPixelBufferIsPlanar(imageBuffer)
						    ? CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 0)
						    : CVPixelBufferGetBaseAddress(imageBuffer);
						size_t stride = CVPixelBufferIsPlanar(imageBuffer)
						    ? CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 0)
						    : CVPixelBufferGetBytesPerRow(imageBuffer);
						if (y && h > 0 && w > 0) {
							for (size_t r = 0; r < h; r += 8) {
								for (size_t c = 0; c < w; c += 16) {
									if (y[r * stride + c] > 24) {
										stats.nonzero_luma = 1;
										break;
									}
								}
								if (stats.nonzero_luma) break;
							}
						}
						CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
					}
				} else {
					stats.failed_frames++;
				}
			});
			CFRelease(one);
			if (st != noErr) {
				fprintf(stderr, "vt-probe: DecodeFrame returned %d\n", (int)st);
				break;
			}
		}
		CFRelease(sbuf);
		if (st != noErr) break;
	}
	VTDecompressionSessionFinishDelayedFrames(sess);
	VTDecompressionSessionWaitForAsynchronousFrames(sess);
	double elapsed = now_ms() - t0;
	VTDecompressionSessionInvalidate(sess);
	CFRelease(sess);

	double fps = elapsed > 0.0 ? (stats.decoded_frames * 1000.0 / elapsed) : 0.0;
	printf("VT_DECODE_RESULT frames=%d failed=%d nonzero_luma=%d elapsed_ms=%.2f fps=%.2f\n",
	    stats.decoded_frames, stats.failed_frames, stats.nonzero_luma, elapsed, fps);
	return (stats.decoded_frames > 0 && stats.failed_frames == 0 && stats.nonzero_luma) ? 0 : 7;
}

int main(int argc, char **argv)
{
	@autoreleasepool {
		check_hw_support();
		if (argc >= 2) {
			int require_hw = 1;
			if (argc >= 3 && strcmp(argv[2], "--allow-sw") == 0)
				require_hw = 0;
			return decode_movie(argv[1], require_hw);
		}
		return 0;
	}
}
