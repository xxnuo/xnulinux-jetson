// SPDX-License-Identifier: GPL-2.0-only
/*
 * Minimal macOS CoreAudio AudioServerPlugIn ("XNU Hosted Audio").
 * Presents a single 48 kHz stereo s16le output stream and forwards non-silent
 * PCM frames over non-blocking UDP to Linux (default 192.168.77.1:47130).
 */
#include <CoreAudio/AudioHardware.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

enum {
	kObjectID_PlugIn = kAudioObjectPlugInObject, /* 1 */
	kObjectID_Device = 2,
	kObjectID_Stream_Output = 3,
};

#define XNU_AUDIO_BUNDLE_ID     "org.xnulinux.audio.XnuAudio"
#define XNU_AUDIO_DEVICE_UID    "org.xnulinux.audio.XnuAudio.device"
#define XNU_AUDIO_MODEL_UID     "org.xnulinux.audio.XnuAudio.model"
#define XNU_AUDIO_DEVICE_NAME   "XNU Hosted Audio"
#define XNU_AUDIO_MANUFACTURER  "xnulinux"
#define XNU_AUDIO_DEFAULT_HOST  "192.168.77.1"
#define XNU_AUDIO_DEFAULT_PORT  47130
#define XNU_AUDIO_SAMPLE_RATE   48000.0
#define XNU_AUDIO_CHANNELS      2u
#define XNU_AUDIO_RING_FRAMES   16384u /* >= 10923 per AudioServerPlugIn.h */
#define XNU_AUDIO_MIN_FRAMES    240u   /* 5 ms @ 48 kHz (960 bytes = 1 UDP packet) */
#define XNU_AUDIO_MAX_FRAMES    960u   /* 20 ms @ 48 kHz */
#define XNU_AUDIO_DEFAULT_FRAMES 240u
#define XNU_AUDIO_UDP_MAX_BYTES 1400u  /* 350 stereo s16le frames; avoids IP fragmentation */
#define XNU_AUDIO_SILENCE_TAIL_CYCLES 4u /* ~20 ms zero-PCM tail before gating off UDP */

static const AudioStreamBasicDescription kStreamFormat = {
	.mSampleRate       = XNU_AUDIO_SAMPLE_RATE,
	.mFormatID         = kAudioFormatLinearPCM,
	.mFormatFlags      = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
	.mBytesPerPacket   = XNU_AUDIO_CHANNELS * sizeof(int16_t),
	.mFramesPerPacket  = 1,
	.mBytesPerFrame    = XNU_AUDIO_CHANNELS * sizeof(int16_t),
	.mChannelsPerFrame = XNU_AUDIO_CHANNELS,
	.mBitsPerChannel   = 16,
	.mReserved         = 0,
};

static struct {
	pthread_mutex_t lock;
	AudioServerPlugInHostRef host;
	uint32_t ref_count;
	uint32_t io_clients;
	UInt32 buffer_frames;
	uint64_t anchor_host_time;
	Float64 host_ticks_per_frame;
	int udp_fd;
	struct sockaddr_in dst;
	uint32_t silence_tail;
} g_state = {
	.lock = PTHREAD_MUTEX_INITIALIZER,
	.ref_count = 1,
	.buffer_frames = XNU_AUDIO_DEFAULT_FRAMES,
	.udp_fd = -1,
};

static AudioServerPlugInDriverInterface g_driver_iface;
static AudioServerPlugInDriverInterface *g_driver_ptr = &g_driver_iface;

static void init_udp_target(void)
{
	char host_buf[64] = XNU_AUDIO_DEFAULT_HOST;
	int port = XNU_AUDIO_DEFAULT_PORT;

	CFBundleRef bundle = CFBundleGetBundleWithIdentifier(CFSTR(XNU_AUDIO_BUNDLE_ID));
	if (bundle) {
		CFTypeRef v_host = CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("XnuAudioHost"));
		if (v_host && CFGetTypeID(v_host) == CFStringGetTypeID())
			CFStringGetCString((CFStringRef)v_host, host_buf, sizeof(host_buf), kCFStringEncodingUTF8);
		CFTypeRef v_port = CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("XnuAudioPort"));
		if (v_port && CFGetTypeID(v_port) == CFNumberGetTypeID()) {
			int p = 0;
			if (CFNumberGetValue((CFNumberRef)v_port, kCFNumberIntType, &p) && p > 0 && p <= 65535)
				port = p;
		}
	}

	const char *env_host = getenv("XNU_AUDIO_HOST");
	if (env_host && env_host[0]) {
		strncpy(host_buf, env_host, sizeof(host_buf) - 1);
		host_buf[sizeof(host_buf) - 1] = '\0';
	}
	const char *env_port = getenv("XNU_AUDIO_PORT");
	if (env_port && env_port[0]) {
		int p = atoi(env_port);
		if (p > 0 && p <= 65535)
			port = p;
	}

	memset(&g_state.dst, 0, sizeof(g_state.dst));
	g_state.dst.sin_family = AF_INET;
	g_state.dst.sin_port = htons((uint16_t)port);
	if (inet_pton(AF_INET, host_buf, &g_state.dst.sin_addr) != 1)
		inet_pton(AF_INET, XNU_AUDIO_DEFAULT_HOST, &g_state.dst.sin_addr);

	int fd = socket(AF_INET, SOCK_DGRAM, 0);
	if (fd >= 0) {
		int flags = fcntl(fd, F_GETFL, 0);
		if (flags >= 0)
			fcntl(fd, F_SETFL, flags | O_NONBLOCK);
		g_state.udp_fd = fd;
	}
}

static Boolean has_non_silent_pcm(const uint8_t *buf, size_t len)
{
	size_t i = 0;
	if (((uintptr_t)buf & (sizeof(uint64_t) - 1)) == 0) {
		for (; i + sizeof(uint64_t) <= len; i += sizeof(uint64_t)) {
			uint64_t w;
			memcpy(&w, buf + i, sizeof(w));
			if (w != 0)
				return true;
		}
	}
	for (; i < len; i++) {
		if (buf[i] != 0)
			return true;
	}
	return false;
}

static HRESULT STDMETHODCALLTYPE xnu_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface)
{
	if (!outInterface)
		return kAudioHardwareBadObjectError;
	*outInterface = NULL;

	CFUUIDRef req = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
	if (!req)
		return E_UNEXPECTED;
	Boolean match = CFEqual(req, IUnknownUUID) || CFEqual(req, kAudioServerPlugInDriverInterfaceUUID);
	CFRelease(req);
	if (!match)
		return E_NOINTERFACE;

	g_driver_iface.AddRef(inDriver);
	*outInterface = inDriver;
	return S_OK;
}

static ULONG STDMETHODCALLTYPE xnu_AddRef(void *inDriver)
{
	(void)inDriver;
	pthread_mutex_lock(&g_state.lock);
	uint32_t r = ++g_state.ref_count;
	pthread_mutex_unlock(&g_state.lock);
	return r;
}

static ULONG STDMETHODCALLTYPE xnu_Release(void *inDriver)
{
	(void)inDriver;
	pthread_mutex_lock(&g_state.lock);
	uint32_t r = g_state.ref_count > 1 ? --g_state.ref_count : 1;
	pthread_mutex_unlock(&g_state.lock);
	return r;
}

static OSStatus STDMETHODCALLTYPE xnu_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost)
{
	(void)inDriver;
	pthread_mutex_lock(&g_state.lock);
	g_state.host = inHost;
	mach_timebase_info_data_t tb = {0};
	mach_timebase_info(&tb);
	Float64 ns_per_tick = tb.denom ? ((Float64)tb.numer / (Float64)tb.denom) : 1.0;
	g_state.host_ticks_per_frame = (1000000000.0 / XNU_AUDIO_SAMPLE_RATE) / ns_per_tick;
	if (g_state.udp_fd < 0)
		init_udp_target();
	pthread_mutex_unlock(&g_state.lock);
	return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE xnu_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                                                   const AudioServerPlugInClientInfo *inClientInfo,
                                                   AudioObjectID *outDeviceObjectID)
{
	(void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
	return kAudioHardwareUnsupportedOperationError;
}

static OSStatus STDMETHODCALLTYPE xnu_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID)
{
	(void)inDriver; (void)inDeviceObjectID;
	return kAudioHardwareUnsupportedOperationError;
}

static OSStatus STDMETHODCALLTYPE xnu_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                      const AudioServerPlugInClientInfo *inClientInfo)
{
	(void)inDriver; (void)inClientInfo;
	return (inDeviceObjectID == kObjectID_Device) ? kAudioHardwareNoError : kAudioHardwareBadDeviceError;
}

static OSStatus STDMETHODCALLTYPE xnu_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                         const AudioServerPlugInClientInfo *inClientInfo)
{
	(void)inDriver; (void)inClientInfo;
	return (inDeviceObjectID == kObjectID_Device) ? kAudioHardwareNoError : kAudioHardwareBadDeviceError;
}

static OSStatus STDMETHODCALLTYPE xnu_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                                     AudioObjectID inDeviceObjectID,
                                                                     UInt64 inChangeAction, void *inChangeInfo)
{
	(void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
	return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE xnu_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                                   AudioObjectID inDeviceObjectID,
                                                                   UInt64 inChangeAction, void *inChangeInfo)
{
	(void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
	return kAudioHardwareNoError;
}

static Boolean qualifier_matches_class(UInt32 q_size, const void *q_data, AudioClassID target)
{
	if (q_size == 0 || !q_data)
		return true;
	UInt32 n = q_size / sizeof(AudioClassID);
	const AudioClassID *cls = (const AudioClassID *)q_data;
	for (UInt32 i = 0; i < n; i++) {
		if (cls[i] == target || cls[i] == kAudioObjectClassID || cls[i] == kAudioObjectClassIDWildcard)
			return true;
	}
	return false;
}

static Boolean STDMETHODCALLTYPE xnu_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                                 pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress)
{
	(void)inDriver; (void)inClientProcessID;
	if (!inAddress)
		return false;

	switch (inObjectID) {
	case kObjectID_PlugIn:
		switch (inAddress->mSelector) {
		case kAudioObjectPropertyBaseClass:
		case kAudioObjectPropertyClass:
		case kAudioObjectPropertyOwner:
		case kAudioObjectPropertyManufacturer:
		case kAudioObjectPropertyOwnedObjects:
		case kAudioObjectPropertyCustomPropertyInfoList:
		case kAudioPlugInPropertyBundleID:
		case kAudioPlugInPropertyDeviceList:
		case kAudioPlugInPropertyTranslateUIDToDevice:
		case kAudioPlugInPropertyBoxList:
		case kAudioPlugInPropertyTranslateUIDToBox:
		case kAudioPlugInPropertyClockDeviceList:
		case kAudioPlugInPropertyTranslateUIDToClockDevice:
		case kAudioPlugInPropertyResourceBundle:
			return true;
		default:
			return false;
		}
	case kObjectID_Device:
		switch (inAddress->mSelector) {
		case kAudioObjectPropertyBaseClass:
		case kAudioObjectPropertyClass:
		case kAudioObjectPropertyOwner:
		case kAudioObjectPropertyName:
		case kAudioObjectPropertyModelName:
		case kAudioObjectPropertyManufacturer:
		case kAudioObjectPropertySerialNumber:
		case kAudioObjectPropertyFirmwareVersion:
		case kAudioObjectPropertyOwnedObjects:
		case kAudioObjectPropertyControlList:
		case kAudioObjectPropertyCustomPropertyInfoList:
		case kAudioDevicePropertyDeviceUID:
		case kAudioDevicePropertyModelUID:
		case kAudioDevicePropertyTransportType:
		case kAudioDevicePropertyRelatedDevices:
		case kAudioDevicePropertyClockDomain:
		case kAudioDevicePropertyDeviceIsAlive:
		case kAudioDevicePropertyDeviceIsRunning:
		case kAudioDevicePropertyDeviceCanBeDefaultDevice:
		case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
		case kAudioDevicePropertyLatency:
		case kAudioDevicePropertyBufferFrameSize:
		case kAudioDevicePropertyBufferFrameSizeRange:
		case kAudioDevicePropertyStreams:
		case kAudioDevicePropertySafetyOffset:
		case kAudioDevicePropertyNominalSampleRate:
		case kAudioDevicePropertyAvailableNominalSampleRates:
		case kAudioDevicePropertyIsHidden:
		case kAudioDevicePropertyZeroTimeStampPeriod:
		case kAudioDevicePropertyClockAlgorithm:
		case kAudioDevicePropertyClockIsStable:
		case kAudioDevicePropertyPreferredChannelsForStereo:
		case kAudioDevicePropertyPreferredChannelLayout:
		case kAudioDevicePropertyWantsControlsRestored:
			return true;
		default:
			return false;
		}
	case kObjectID_Stream_Output:
		switch (inAddress->mSelector) {
		case kAudioObjectPropertyBaseClass:
		case kAudioObjectPropertyClass:
		case kAudioObjectPropertyOwner:
		case kAudioObjectPropertyCustomPropertyInfoList:
		case kAudioStreamPropertyIsActive:
		case kAudioStreamPropertyDirection:
		case kAudioStreamPropertyTerminalType:
		case kAudioStreamPropertyStartingChannel:
		case kAudioStreamPropertyLatency:
		case kAudioStreamPropertyVirtualFormat:
		case kAudioStreamPropertyAvailableVirtualFormats:
		case kAudioStreamPropertyPhysicalFormat:
		case kAudioStreamPropertyAvailablePhysicalFormats:
			return true;
		default:
			return false;
		}
	default:
		return false;
	}
}

static OSStatus STDMETHODCALLTYPE xnu_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                                        pid_t inClientProcessID,
                                                        const AudioObjectPropertyAddress *inAddress,
                                                        Boolean *outIsSettable)
{
	if (!inAddress || !outIsSettable)
		return kAudioHardwareIllegalOperationError;
	if (!xnu_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress))
		return kAudioHardwareUnknownPropertyError;
	*outIsSettable = (inObjectID == kObjectID_Device &&
	                  inAddress->mSelector == kAudioDevicePropertyBufferFrameSize) ? true : false;
	return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE xnu_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                                         pid_t inClientProcessID,
                                                         const AudioObjectPropertyAddress *inAddress,
                                                         UInt32 inQualifierDataSize, const void *inQualifierData,
                                                         UInt32 *outDataSize)
{
	(void)inDriver; (void)inClientProcessID;
	if (!inAddress || !outDataSize)
		return kAudioHardwareIllegalOperationError;

	switch (inObjectID) {
	case kObjectID_PlugIn:
		switch (inAddress->mSelector) {
		case kAudioObjectPropertyBaseClass:
		case kAudioObjectPropertyClass:
			*outDataSize = sizeof(AudioClassID);
			return kAudioHardwareNoError;
		case kAudioObjectPropertyOwner:
		case kAudioPlugInPropertyTranslateUIDToDevice:
		case kAudioPlugInPropertyTranslateUIDToBox:
		case kAudioPlugInPropertyTranslateUIDToClockDevice:
			*outDataSize = sizeof(AudioObjectID);
			return kAudioHardwareNoError;
		case kAudioObjectPropertyManufacturer:
		case kAudioPlugInPropertyBundleID:
		case kAudioPlugInPropertyResourceBundle:
			*outDataSize = sizeof(CFStringRef);
			return kAudioHardwareNoError;
		case kAudioObjectPropertyOwnedObjects:
			*outDataSize = qualifier_matches_class(inQualifierDataSize, inQualifierData, kAudioDeviceClassID)
				? sizeof(AudioObjectID) : 0;
			return kAudioHardwareNoError;
		case kAudioPlugInPropertyDeviceList:
			*outDataSize = sizeof(AudioObjectID);
			return kAudioHardwareNoError;
		case kAudioObjectPropertyCustomPropertyInfoList:
		case kAudioPlugInPropertyBoxList:
		case kAudioPlugInPropertyClockDeviceList:
			*outDataSize = 0;
			return kAudioHardwareNoError;
		default:
			return kAudioHardwareUnknownPropertyError;
		}
	case kObjectID_Device:
		switch (inAddress->mSelector) {
		case kAudioObjectPropertyBaseClass:
		case kAudioObjectPropertyClass:
			*outDataSize = sizeof(AudioClassID);
			return kAudioHardwareNoError;
		case kAudioObjectPropertyOwner:
		case kAudioDevicePropertyRelatedDevices:
			*outDataSize = sizeof(AudioObjectID);
			return kAudioHardwareNoError;
		case kAudioObjectPropertyName:
		case kAudioObjectPropertyModelName:
		case kAudioObjectPropertyManufacturer:
		case kAudioObjectPropertySerialNumber:
		case kAudioObjectPropertyFirmwareVersion:
		case kAudioDevicePropertyDeviceUID:
		case kAudioDevicePropertyModelUID:
			*outDataSize = sizeof(CFStringRef);
			return kAudioHardwareNoError;
		case kAudioObjectPropertyOwnedObjects:
			*outDataSize = (inAddress->mScope != kAudioObjectPropertyScopeInput &&
			                qualifier_matches_class(inQualifierDataSize, inQualifierData, kAudioStreamClassID))
				? sizeof(AudioObjectID) : 0;
			return kAudioHardwareNoError;
		case kAudioDevicePropertyStreams:
			*outDataSize = (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 0 : sizeof(AudioObjectID);
			return kAudioHardwareNoError;
		case kAudioObjectPropertyControlList:
		case kAudioObjectPropertyCustomPropertyInfoList:
			*outDataSize = 0;
			return kAudioHardwareNoError;
		case kAudioDevicePropertyTransportType:
		case kAudioDevicePropertyClockDomain:
		case kAudioDevicePropertyDeviceIsAlive:
		case kAudioDevicePropertyDeviceIsRunning:
		case kAudioDevicePropertyDeviceCanBeDefaultDevice:
		case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
		case kAudioDevicePropertyLatency:
		case kAudioDevicePropertySafetyOffset:
		case kAudioDevicePropertyIsHidden:
		case kAudioDevicePropertyZeroTimeStampPeriod:
		case kAudioDevicePropertyClockAlgorithm:
		case kAudioDevicePropertyClockIsStable:
		case kAudioDevicePropertyWantsControlsRestored:
		case kAudioDevicePropertyBufferFrameSize:
			*outDataSize = sizeof(UInt32);
			return kAudioHardwareNoError;
		case kAudioDevicePropertyNominalSampleRate:
			*outDataSize = sizeof(Float64);
			return kAudioHardwareNoError;
		case kAudioDevicePropertyAvailableNominalSampleRates:
		case kAudioDevicePropertyBufferFrameSizeRange:
			*outDataSize = sizeof(AudioValueRange);
			return kAudioHardwareNoError;
		case kAudioDevicePropertyPreferredChannelsForStereo:
			*outDataSize = sizeof(UInt32) * 2;
			return kAudioHardwareNoError;
		case kAudioDevicePropertyPreferredChannelLayout:
			*outDataSize = offsetof(AudioChannelLayout, mChannelDescriptions);
			return kAudioHardwareNoError;
		default:
			return kAudioHardwareUnknownPropertyError;
		}
	case kObjectID_Stream_Output:
		switch (inAddress->mSelector) {
		case kAudioObjectPropertyBaseClass:
		case kAudioObjectPropertyClass:
			*outDataSize = sizeof(AudioClassID);
			return kAudioHardwareNoError;
		case kAudioObjectPropertyOwner:
			*outDataSize = sizeof(AudioObjectID);
			return kAudioHardwareNoError;
		case kAudioObjectPropertyCustomPropertyInfoList:
			*outDataSize = 0;
			return kAudioHardwareNoError;
		case kAudioStreamPropertyIsActive:
		case kAudioStreamPropertyDirection:
		case kAudioStreamPropertyTerminalType:
		case kAudioStreamPropertyStartingChannel:
		case kAudioStreamPropertyLatency:
			*outDataSize = sizeof(UInt32);
			return kAudioHardwareNoError;
		case kAudioStreamPropertyVirtualFormat:
		case kAudioStreamPropertyPhysicalFormat:
			*outDataSize = sizeof(AudioStreamBasicDescription);
			return kAudioHardwareNoError;
		case kAudioStreamPropertyAvailableVirtualFormats:
		case kAudioStreamPropertyAvailablePhysicalFormats:
			*outDataSize = sizeof(AudioStreamRangedDescription);
			return kAudioHardwareNoError;
		default:
			return kAudioHardwareUnknownPropertyError;
		}
	default:
		return kAudioHardwareBadObjectError;
	}
}

static OSStatus write_u32(UInt32 in_size, UInt32 *out_size, void *out_data, UInt32 val)
{
	if (in_size < sizeof(UInt32))
		return kAudioHardwareBadPropertySizeError;
	*(UInt32 *)out_data = val;
	*out_size = sizeof(UInt32);
	return kAudioHardwareNoError;
}

static OSStatus write_cfstr(UInt32 in_size, UInt32 *out_size, void *out_data, CFStringRef str)
{
	if (in_size < sizeof(CFStringRef))
		return kAudioHardwareBadPropertySizeError;
	CFRetain(str);
	*(CFStringRef *)out_data = str;
	*out_size = sizeof(CFStringRef);
	return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE xnu_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                                     pid_t inClientProcessID,
                                                     const AudioObjectPropertyAddress *inAddress,
                                                     UInt32 inQualifierDataSize, const void *inQualifierData,
                                                     UInt32 inDataSize, UInt32 *outDataSize, void *outData)
{
	(void)inDriver; (void)inClientProcessID;
	if (!inAddress || !outDataSize || (!outData && inDataSize > 0))
		return kAudioHardwareIllegalOperationError;

	switch (inObjectID) {
	case kObjectID_PlugIn:
		switch (inAddress->mSelector) {
		case kAudioObjectPropertyBaseClass:
			return write_u32(inDataSize, outDataSize, outData, kAudioObjectClassID);
		case kAudioObjectPropertyClass:
			return write_u32(inDataSize, outDataSize, outData, kAudioPlugInClassID);
		case kAudioObjectPropertyOwner:
		case kAudioPlugInPropertyTranslateUIDToBox:
		case kAudioPlugInPropertyTranslateUIDToClockDevice:
			return write_u32(inDataSize, outDataSize, outData, kAudioObjectUnknown);
		case kAudioObjectPropertyManufacturer:
			return write_cfstr(inDataSize, outDataSize, outData, CFSTR(XNU_AUDIO_MANUFACTURER));
		case kAudioPlugInPropertyBundleID:
			return write_cfstr(inDataSize, outDataSize, outData, CFSTR(XNU_AUDIO_BUNDLE_ID));
		case kAudioPlugInPropertyResourceBundle:
			return write_cfstr(inDataSize, outDataSize, outData, CFSTR(""));
		case kAudioObjectPropertyOwnedObjects:
			if (!qualifier_matches_class(inQualifierDataSize, inQualifierData, kAudioDeviceClassID)) {
				*outDataSize = 0;
				return kAudioHardwareNoError;
			}
			return write_u32(inDataSize, outDataSize, outData, kObjectID_Device);
		case kAudioPlugInPropertyDeviceList:
			return write_u32(inDataSize, outDataSize, outData, kObjectID_Device);
		case kAudioPlugInPropertyTranslateUIDToDevice: {
			AudioObjectID dev = kAudioObjectUnknown;
			if (inQualifierDataSize == sizeof(CFStringRef) && inQualifierData &&
			    *(const CFStringRef *)inQualifierData &&
			    CFEqual(*(const CFStringRef *)inQualifierData, CFSTR(XNU_AUDIO_DEVICE_UID)))
				dev = kObjectID_Device;
			return write_u32(inDataSize, outDataSize, outData, dev);
		}
		case kAudioObjectPropertyCustomPropertyInfoList:
		case kAudioPlugInPropertyBoxList:
		case kAudioPlugInPropertyClockDeviceList:
			*outDataSize = 0;
			return kAudioHardwareNoError;
		default:
			return kAudioHardwareUnknownPropertyError;
		}
	case kObjectID_Device:
		switch (inAddress->mSelector) {
		case kAudioObjectPropertyBaseClass:
			return write_u32(inDataSize, outDataSize, outData, kAudioObjectClassID);
		case kAudioObjectPropertyClass:
			return write_u32(inDataSize, outDataSize, outData, kAudioDeviceClassID);
		case kAudioObjectPropertyOwner:
			return write_u32(inDataSize, outDataSize, outData, kObjectID_PlugIn);
		case kAudioObjectPropertyName:
		case kAudioObjectPropertyModelName:
			return write_cfstr(inDataSize, outDataSize, outData, CFSTR(XNU_AUDIO_DEVICE_NAME));
		case kAudioObjectPropertyManufacturer:
			return write_cfstr(inDataSize, outDataSize, outData, CFSTR(XNU_AUDIO_MANUFACTURER));
		case kAudioObjectPropertySerialNumber:
			return write_cfstr(inDataSize, outDataSize, outData, CFSTR("XNU-AUDIO-01"));
		case kAudioObjectPropertyFirmwareVersion:
			return write_cfstr(inDataSize, outDataSize, outData, CFSTR("1.0"));
		case kAudioDevicePropertyDeviceUID:
			return write_cfstr(inDataSize, outDataSize, outData, CFSTR(XNU_AUDIO_DEVICE_UID));
		case kAudioDevicePropertyModelUID:
			return write_cfstr(inDataSize, outDataSize, outData, CFSTR(XNU_AUDIO_MODEL_UID));
		case kAudioObjectPropertyOwnedObjects:
			if (inAddress->mScope == kAudioObjectPropertyScopeInput ||
			    !qualifier_matches_class(inQualifierDataSize, inQualifierData, kAudioStreamClassID)) {
				*outDataSize = 0;
				return kAudioHardwareNoError;
			}
			return write_u32(inDataSize, outDataSize, outData, kObjectID_Stream_Output);
		case kAudioDevicePropertyStreams:
			if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
				*outDataSize = 0;
				return kAudioHardwareNoError;
			}
			return write_u32(inDataSize, outDataSize, outData, kObjectID_Stream_Output);
		case kAudioObjectPropertyControlList:
		case kAudioObjectPropertyCustomPropertyInfoList:
			*outDataSize = 0;
			return kAudioHardwareNoError;
		case kAudioDevicePropertyTransportType:
			return write_u32(inDataSize, outDataSize, outData, kAudioDeviceTransportTypeBuiltIn);
		case kAudioDevicePropertyRelatedDevices:
			return write_u32(inDataSize, outDataSize, outData, kObjectID_Device);
		case kAudioDevicePropertyClockDomain:
		case kAudioDevicePropertyLatency:
		case kAudioDevicePropertySafetyOffset:
		case kAudioDevicePropertyIsHidden:
		case kAudioDevicePropertyWantsControlsRestored:
			return write_u32(inDataSize, outDataSize, outData, 0);
		case kAudioDevicePropertyDeviceIsAlive:
		case kAudioDevicePropertyClockIsStable:
			return write_u32(inDataSize, outDataSize, outData, 1);
		case kAudioDevicePropertyDeviceIsRunning: {
			pthread_mutex_lock(&g_state.lock);
			UInt32 running = g_state.io_clients > 0 ? 1u : 0u;
			pthread_mutex_unlock(&g_state.lock);
			return write_u32(inDataSize, outDataSize, outData, running);
		}
		case kAudioDevicePropertyDeviceCanBeDefaultDevice:
		case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
			return write_u32(inDataSize, outDataSize, outData,
			                 inAddress->mScope == kAudioObjectPropertyScopeInput ? 0u : 1u);
		case kAudioDevicePropertyZeroTimeStampPeriod:
			return write_u32(inDataSize, outDataSize, outData, XNU_AUDIO_RING_FRAMES);
		case kAudioDevicePropertyBufferFrameSize: {
			pthread_mutex_lock(&g_state.lock);
			UInt32 frames = g_state.buffer_frames;
			pthread_mutex_unlock(&g_state.lock);
			return write_u32(inDataSize, outDataSize, outData, frames);
		}
		case kAudioDevicePropertyBufferFrameSizeRange:
			if (inDataSize < sizeof(AudioValueRange))
				return kAudioHardwareBadPropertySizeError;
			*(AudioValueRange *)outData = (AudioValueRange){
				(Float64)XNU_AUDIO_MIN_FRAMES,
				(Float64)XNU_AUDIO_MAX_FRAMES,
			};
			*outDataSize = sizeof(AudioValueRange);
			return kAudioHardwareNoError;
		case kAudioDevicePropertyClockAlgorithm:
			return write_u32(inDataSize, outDataSize, outData, kAudioDeviceClockAlgorithmRaw);
		case kAudioDevicePropertyNominalSampleRate:
			if (inDataSize < sizeof(Float64))
				return kAudioHardwareBadPropertySizeError;
			*(Float64 *)outData = XNU_AUDIO_SAMPLE_RATE;
			*outDataSize = sizeof(Float64);
			return kAudioHardwareNoError;
		case kAudioDevicePropertyAvailableNominalSampleRates:
			if (inDataSize < sizeof(AudioValueRange))
				return kAudioHardwareBadPropertySizeError;
			*(AudioValueRange *)outData = (AudioValueRange){ XNU_AUDIO_SAMPLE_RATE, XNU_AUDIO_SAMPLE_RATE };
			*outDataSize = sizeof(AudioValueRange);
			return kAudioHardwareNoError;
		case kAudioDevicePropertyPreferredChannelsForStereo: {
			if (inDataSize < sizeof(UInt32) * 2)
				return kAudioHardwareBadPropertySizeError;
			UInt32 *ch = (UInt32 *)outData;
			ch[0] = 1;
			ch[1] = 2;
			*outDataSize = sizeof(UInt32) * 2;
			return kAudioHardwareNoError;
		}
		case kAudioDevicePropertyPreferredChannelLayout: {
			UInt32 need = offsetof(AudioChannelLayout, mChannelDescriptions);
			if (inDataSize < need)
				return kAudioHardwareBadPropertySizeError;
			AudioChannelLayout *acl = (AudioChannelLayout *)outData;
			memset(acl, 0, need);
			acl->mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
			*outDataSize = need;
			return kAudioHardwareNoError;
		}
		default:
			return kAudioHardwareUnknownPropertyError;
		}
	case kObjectID_Stream_Output:
		switch (inAddress->mSelector) {
		case kAudioObjectPropertyBaseClass:
			return write_u32(inDataSize, outDataSize, outData, kAudioObjectClassID);
		case kAudioObjectPropertyClass:
			return write_u32(inDataSize, outDataSize, outData, kAudioStreamClassID);
		case kAudioObjectPropertyOwner:
			return write_u32(inDataSize, outDataSize, outData, kObjectID_Device);
		case kAudioObjectPropertyCustomPropertyInfoList:
			*outDataSize = 0;
			return kAudioHardwareNoError;
		case kAudioStreamPropertyIsActive:
		case kAudioStreamPropertyStartingChannel:
			return write_u32(inDataSize, outDataSize, outData, 1);
		case kAudioStreamPropertyDirection:
		case kAudioStreamPropertyLatency:
			return write_u32(inDataSize, outDataSize, outData, 0);
		case kAudioStreamPropertyTerminalType:
			return write_u32(inDataSize, outDataSize, outData, kAudioStreamTerminalTypeSpeaker);
		case kAudioStreamPropertyVirtualFormat:
		case kAudioStreamPropertyPhysicalFormat:
			if (inDataSize < sizeof(AudioStreamBasicDescription))
				return kAudioHardwareBadPropertySizeError;
			*(AudioStreamBasicDescription *)outData = kStreamFormat;
			*outDataSize = sizeof(AudioStreamBasicDescription);
			return kAudioHardwareNoError;
		case kAudioStreamPropertyAvailableVirtualFormats:
		case kAudioStreamPropertyAvailablePhysicalFormats:
			if (inDataSize < sizeof(AudioStreamRangedDescription))
				return kAudioHardwareBadPropertySizeError;
			*(AudioStreamRangedDescription *)outData = (AudioStreamRangedDescription){
				.mFormat = kStreamFormat,
				.mSampleRateRange = { XNU_AUDIO_SAMPLE_RATE, XNU_AUDIO_SAMPLE_RATE },
			};
			*outDataSize = sizeof(AudioStreamRangedDescription);
			return kAudioHardwareNoError;
		default:
			return kAudioHardwareUnknownPropertyError;
		}
	default:
		return kAudioHardwareBadObjectError;
	}
}

static OSStatus STDMETHODCALLTYPE xnu_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                                     pid_t inClientProcessID,
                                                     const AudioObjectPropertyAddress *inAddress,
                                                     UInt32 inQualifierDataSize, const void *inQualifierData,
                                                     UInt32 inDataSize, const void *inData)
{
	(void)inDriver; (void)inClientProcessID;
	(void)inQualifierDataSize; (void)inQualifierData;
	if (!inAddress)
		return kAudioHardwareIllegalOperationError;
	if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyBufferFrameSize) {
		if (!inData || inDataSize < sizeof(UInt32))
			return kAudioHardwareBadPropertySizeError;
		UInt32 req = *(const UInt32 *)inData;
		if (req < XNU_AUDIO_MIN_FRAMES)
			req = XNU_AUDIO_MIN_FRAMES;
		else if (req > XNU_AUDIO_MAX_FRAMES)
			req = XNU_AUDIO_MAX_FRAMES;
		AudioServerPlugInHostRef host = NULL;
		Boolean changed = false;
		pthread_mutex_lock(&g_state.lock);
		if (g_state.buffer_frames != req) {
			g_state.buffer_frames = req;
			host = g_state.host;
			changed = true;
		}
		pthread_mutex_unlock(&g_state.lock);
		if (changed && host && host->PropertiesChanged) {
			AudioObjectPropertyAddress addr = *inAddress;
			host->PropertiesChanged(host, kObjectID_Device, 1, &addr);
		}
		return kAudioHardwareNoError;
	}
	return kAudioHardwareUnsupportedOperationError;
}

static OSStatus STDMETHODCALLTYPE xnu_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                             UInt32 inClientID)
{
	(void)inDriver; (void)inClientID;
	if (inDeviceObjectID != kObjectID_Device)
		return kAudioHardwareBadDeviceError;
	pthread_mutex_lock(&g_state.lock);
	if (g_state.io_clients == 0) {
		g_state.anchor_host_time = mach_absolute_time();
		g_state.silence_tail = 0;
	}
	g_state.io_clients++;
	if (g_state.udp_fd < 0)
		init_udp_target();
	pthread_mutex_unlock(&g_state.lock);
	return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE xnu_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                            UInt32 inClientID)
{
	(void)inDriver; (void)inClientID;
	if (inDeviceObjectID != kObjectID_Device)
		return kAudioHardwareBadDeviceError;
	pthread_mutex_lock(&g_state.lock);
	if (g_state.io_clients > 0)
		g_state.io_clients--;
	pthread_mutex_unlock(&g_state.lock);
	return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE xnu_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver,
                                                      AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                                      Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed)
{
	(void)inDriver; (void)inClientID;
	if (inDeviceObjectID != kObjectID_Device)
		return kAudioHardwareBadDeviceError;
	if (!outSampleTime || !outHostTime || !outSeed)
		return kAudioHardwareIllegalOperationError;

	uint64_t now = mach_absolute_time();
	uint64_t anchor = g_state.anchor_host_time;
	Float64 ticks_per_ring = g_state.host_ticks_per_frame * (Float64)XNU_AUDIO_RING_FRAMES;
	uint64_t elapsed = (now >= anchor) ? (now - anchor) : 0;
	uint64_t cycles = (ticks_per_ring > 0.0) ? (uint64_t)((Float64)elapsed / ticks_per_ring) : 0;

	*outSampleTime = (Float64)(cycles * XNU_AUDIO_RING_FRAMES);
	*outHostTime = anchor + (uint64_t)((Float64)cycles * ticks_per_ring);
	*outSeed = 1;
	return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE xnu_WillDoIOOperation(AudioServerPlugInDriverRef inDriver,
                                                       AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                                       UInt32 inOperationID, Boolean *outWillDo,
                                                       Boolean *outWillDoInPlace)
{
	(void)inDriver; (void)inClientID;
	if (inDeviceObjectID != kObjectID_Device)
		return kAudioHardwareBadDeviceError;
	if (!outWillDo || !outWillDoInPlace)
		return kAudioHardwareIllegalOperationError;

	*outWillDo = (inOperationID == kAudioServerPlugInIOOperationWriteMix) ? true : false;
	*outWillDoInPlace = true;
	return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE xnu_BeginIOOperation(AudioServerPlugInDriverRef inDriver,
                                                      AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                                      UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                                      const AudioServerPlugInIOCycleInfo *inIOCycleInfo)
{
	(void)inDriver; (void)inDeviceObjectID; (void)inClientID;
	(void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
	return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE xnu_DoIOOperation(AudioServerPlugInDriverRef inDriver,
                                                   AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID,
                                                   UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                                   const AudioServerPlugInIOCycleInfo *inIOCycleInfo,
                                                   void *ioMainBuffer, void *ioSecondaryBuffer)
{
	(void)inDriver; (void)inClientID; (void)inIOCycleInfo; (void)ioSecondaryBuffer;
	if (inDeviceObjectID != kObjectID_Device)
		return kAudioHardwareBadDeviceError;
	if (inStreamObjectID != kObjectID_Stream_Output)
		return kAudioHardwareBadStreamError;
	if (inOperationID != kAudioServerPlugInIOOperationWriteMix || !ioMainBuffer || inIOBufferFrameSize == 0)
		return kAudioHardwareNoError;

	int fd = g_state.udp_fd;
	if (fd < 0)
		return kAudioHardwareNoError;

	const uint8_t *pcm = (const uint8_t *)ioMainBuffer;
	size_t total = (size_t)inIOBufferFrameSize * kStreamFormat.mBytesPerFrame;
	if (has_non_silent_pcm(pcm, total)) {
		g_state.silence_tail = XNU_AUDIO_SILENCE_TAIL_CYCLES;
	} else if (g_state.silence_tail > 0) {
		g_state.silence_tail--;
	} else {
		return kAudioHardwareNoError;
	}

	size_t off = 0;
	while (off < total) {
		size_t chunk = total - off;
		if (chunk > XNU_AUDIO_UDP_MAX_BYTES)
			chunk = XNU_AUDIO_UDP_MAX_BYTES;
		(void)sendto(fd, pcm + off, chunk, 0,
		             (const struct sockaddr *)&g_state.dst, sizeof(g_state.dst));
		off += chunk;
	}
	return kAudioHardwareNoError;
}

static OSStatus STDMETHODCALLTYPE xnu_EndIOOperation(AudioServerPlugInDriverRef inDriver,
                                                    AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                                    UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                                    const AudioServerPlugInIOCycleInfo *inIOCycleInfo)
{
	(void)inDriver; (void)inDeviceObjectID; (void)inClientID;
	(void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
	return kAudioHardwareNoError;
}

static AudioServerPlugInDriverInterface g_driver_iface = {
	._reserved                        = NULL,
	.QueryInterface                   = xnu_QueryInterface,
	.AddRef                           = xnu_AddRef,
	.Release                          = xnu_Release,
	.Initialize                       = xnu_Initialize,
	.CreateDevice                     = xnu_CreateDevice,
	.DestroyDevice                    = xnu_DestroyDevice,
	.AddDeviceClient                  = xnu_AddDeviceClient,
	.RemoveDeviceClient               = xnu_RemoveDeviceClient,
	.PerformDeviceConfigurationChange = xnu_PerformDeviceConfigurationChange,
	.AbortDeviceConfigurationChange   = xnu_AbortDeviceConfigurationChange,
	.HasProperty                      = xnu_HasProperty,
	.IsPropertySettable               = xnu_IsPropertySettable,
	.GetPropertyDataSize              = xnu_GetPropertyDataSize,
	.GetPropertyData                  = xnu_GetPropertyData,
	.SetPropertyData                  = xnu_SetPropertyData,
	.StartIO                          = xnu_StartIO,
	.StopIO                           = xnu_StopIO,
	.GetZeroTimeStamp                 = xnu_GetZeroTimeStamp,
	.WillDoIOOperation                = xnu_WillDoIOOperation,
	.BeginIOOperation                 = xnu_BeginIOOperation,
	.DoIOOperation                    = xnu_DoIOOperation,
	.EndIOOperation                   = xnu_EndIOOperation,
};

__attribute__((visibility("default")))
void *XnuAudioPlugInCreate(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID)
{
	(void)allocator;
	if (!requestedTypeUUID || !CFEqual(requestedTypeUUID, kAudioServerPlugInTypeUUID))
		return NULL;
	return &g_driver_ptr;
}
