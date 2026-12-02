// SPDX-License-Identifier: GPL-2.0-or-later
#include <os/lock.h>
#include <objc/message.h>
// XnuCpuMetal.bundle — Pure-CPU Metal plugin for xnulinux (macOS 27).
// Principal class: XnuCpuMetalDevice (subclass of IOGPUMetalDevice).
// Backend: libxnu_m2v.dylib (steelbrain/metal2vulkan) -> libvulkan.1.dylib -> Mesa lavapipe (libvulkan_lvp.dylib).

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#import <IOKit/IOKitLib.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <os/log.h>
#include <CommonCrypto/CommonDigest.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <atomic>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <deque>
#include <functional>
#include <list>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "xnu_m2v.h"
#include "XnuCpuMetalShim.h"

@interface IOGPUMetalDevice : NSObject
@end

@protocol XcmOriginalStitching
- (NSString *)newDagStringWithGraphs:(NSArray<MTLFunctionStitchingGraph *> *)graphs;
@end

@interface MTLFunctionConstantValues (XcmPrivateAccess)
- (NSArray *)newIndexedConstantArray;
- (NSArray *)newNamedConstantArray;
@end

@protocol XcmPrivateConstantValue
- (NSUInteger)dataType;
- (void *)data;
- (NSUInteger)index;
- (NSString *)name;
@end

@protocol XcmTextureViewDescriptor   // MTLTextureViewDescriptor (macOS 26) by its getters: an older SDK has no such class
- (MTLPixelFormat)pixelFormat;
- (MTLTextureType)textureType;
- (NSRange)levelRange;
- (NSRange)sliceRange;
- (MTLTextureSwizzleChannels)swizzle;
@end

static bool xcmTraceOn() { static bool on = getenv("XNU_CPU_METAL_TRACE") != nullptr; return on; }

static NSError *xcmError(NSString *domain, NSInteger code, const char *fallback) {
    const char *msg = xm2v_last_error();
    NSString *desc = (msg && msg[0]) ? [NSString stringWithUTF8String:msg]
                                     : [NSString stringWithUTF8String:(fallback ?: "XnuCpuMetal error")];
    return [NSError errorWithDomain:domain code:code userInfo:@{NSLocalizedDescriptionKey: desc}];
}

static uint64_t xcmConstantBytes(uint64_t type) {
    switch (type) {
        case 3: case 29: case 33: return 4;
        case 4: case 30: case 34: return 8;
        case 5: case 31: case 35: return 12;
        case 6: case 32: case 36: return 16;
        case 16: case 37: case 41: case 121: return 2;
        case 17: case 38: case 42: case 122: return 4;
        case 18: case 39: case 43: case 123: return 6;
        case 19: case 40: case 44: case 124: return 8;
        case 45: case 49: case 53: return 1;
        case 46: case 50: case 54: return 2;
        case 47: case 51: case 55: return 3;
        case 48: case 52: case 56: return 4;
        case 81: case 85: return 8;
        case 82: case 86: return 16;
        case 83: case 87: return 24;
        case 84: case 88: return 32;
        default: return 0;
    }
}

/* ======================== MTLCompiler CodeGen (Stitched Libraries) ======================== */

typedef void (^XcmCodeGenReply)(int32_t status, const void *reply, size_t length, const char *message);

static void *xcmRunBlock(void *block) {
    @autoreleasepool { ((__bridge void (^)(void))block)(); }
    return nullptr;
}

static void xcmOnLargeStack(void (^body)(void)) {
    pthread_attr_t attr;
    pthread_t thread;
    if (pthread_attr_init(&attr)) { body(); return; }
    bool made = !pthread_attr_setstacksize(&attr, 16u << 20) &&
                !pthread_create(&thread, &attr, xcmRunBlock, (__bridge void *)body);
    pthread_attr_destroy(&attr);
    if (made) pthread_join(thread, nullptr);
    else body();
}

static NSData *xcmCodeGenRequest(uint32_t type, const std::vector<uint8_t> &request, NSString **failure) {
    static void *service = nullptr;
    static void (*build)(void *, void *, uint32_t, const void *, size_t, XcmCodeGenReply) = nullptr;
    static dispatch_once_t once;
    static std::mutex lock;
    dispatch_once(&once, ^{
        static const char kFramework[] = "/System/Library/PrivateFrameworks/MTLCompiler.framework";
        std::string path = std::string(kFramework) + "/MTLCompiler";
        void *lib = dlopen(path.c_str(), RTLD_NOW);
        if (!lib) {
            static const char kPrefix[] = "/System/Library/PrivateFrameworks/MTLCompiler.framework/Versions/";
            for (uint32_t i = 0, n = _dyld_image_count(); i < n && !lib; i++) {
                const char *name = _dyld_get_image_name(i);
                if (!name || !strstr(name, "/Metal.framework/") || strcmp(strrchr(name, '/'), "/Metal")) continue;
                unsigned long size = 0;
                const char *strings = (const char *)getsectiondata(
                    (const struct mach_header_64 *)_dyld_get_image_header(i), "__TEXT", "__cstring", &size);
                for (unsigned long at = 0; strings && at + sizeof(kPrefix) < size;) {
                    const char *text = strings + at;
                    size_t len = strnlen(text, size - at);
                    if (!strncmp(text, kPrefix, sizeof(kPrefix) - 1) && len > sizeof(kPrefix) &&
                        !strcmp(text + len - 12, "/MTLCompiler")) {
                        path.assign(text, len);
                        lib = dlopen(path.c_str(), RTLD_NOW);
                        break;
                    }
                    at += len + 1;
                }
            }
        }
        if (!lib) {
            path = std::string(kFramework) + "/Versions/Current/MTLCompiler";
            lib = dlopen(path.c_str(), RTLD_NOW);
        }
        if (!lib) {
            unsigned long highest = 0;
            for (NSString *entry in [[NSFileManager defaultManager]
                     contentsOfDirectoryAtPath:[@(kFramework) stringByAppendingString:@"/Versions"] error:nil]) {
                unsigned long ver = strtoul(entry.UTF8String, nullptr, 10);
                if (ver > highest && [entry isEqualToString:[NSString stringWithFormat:@"%lu", ver]]) highest = ver;
            }
            if (highest) {
                path = std::string(kFramework) + "/Versions/" + std::to_string(highest) + "/MTLCompiler";
                lib = dlopen(path.c_str(), RTLD_NOW);
            }
        }
        auto create = lib ? (void *(*)(const char *))dlsym(lib, "MTLCodeGenServiceCreate") : nullptr;
        build = lib ? (void (*)(void *, void *, uint32_t, const void *, size_t, XcmCodeGenReply))
                          dlsym(lib, "MTLCodeGenServiceBuildRequest")
                    : nullptr;
        service = (create && build) ? create("xnu-cpu-metal") : nullptr;
    });
    if (!service) {
        if (failure) *failure = @"MTLCompiler.framework not available";
        return nil;
    }
    __block NSData *metallib = nil;
    __block NSString *message = nil;
    __block bool called = false;
    {
        std::lock_guard<std::mutex> guard(lock);
        xcmOnLargeStack(^{
            build(service, nullptr, type, request.data(), request.size(),
                  ^(int32_t status, const void *reply, size_t length, const char *why) {
                      called = true;
                      uint32_t hdr = 0, warn = 0;
                      if (reply && length >= 16) {
                          memcpy(&hdr, (const uint8_t *)reply + 8, 4);
                          memcpy(&warn, (const uint8_t *)reply + 12, 4);
                      }
                      if (status || !reply || length < 16 || (uint64_t)hdr + warn > length) {
                          message = (why && *why) ? @(why)
                                                  : [NSString stringWithFormat:@"MTLCompiler failed (status %d)", status];
                          return;
                      }
                      metallib = [NSData dataWithBytes:(const uint8_t *)reply + hdr + warn
                                                length:length - hdr - warn];
                  });
        });
    }
    if (!called) message = @"MTLCompiler did not respond";
    if (failure) *failure = message;
    return metallib;
}

/* ======================== Base Object ======================== */

@class XcmCommandBuffer;

static constexpr int kXcmInlineCmdBufs = 8;

@interface XcmObject : NSObject {
    os_unfair_lock _cbLock;
    __weak XcmCommandBuffer *_cmdBufs[kXcmInlineCmdBufs];
    NSPointerArray *_overflowCmdBufs;
}
@property (nonatomic, copy) NSString *label;
@end
@interface XcmObject (Completion)
- (void)xcmNoteCommandBuffer:(XcmCommandBuffer *)cb;
- (void)xcmWaitUntilCompleteForFallbackExcept:(XcmCommandBuffer *)skipCb;
- (BOOL)xcmHasPendingOrActiveCB;
@end
@implementation XcmObject
- (instancetype)init {
    if ((self = [super init])) _cbLock = OS_UNFAIR_LOCK_INIT;
    return self;
}
- (uint64_t)globalTraceObjectID { return 0; }
@end

/* ======================== Buffer ======================== */

static std::atomic<uint64_t> gNoCopyAliased{0};
static std::atomic<uint64_t> gNoCopyFallbackNoDeallocator{0};
static std::atomic<uint64_t> gNoCopyFallbackUnaligned{0};
static std::atomic<uint64_t> gNoCopyFallbackReadOnly{0};
static std::atomic<uint64_t> gNoCopyFallbackRemapErr{0};
static std::atomic<uint64_t> gNoCopyCommitSyncCopies{0};
static std::atomic<uint64_t> gNoCopyCommitSyncBytes{0};
static std::atomic<uint64_t> gNoCopyMaxAliasedLen{0};
static std::atomic<uint64_t> gNoCopyMaxNoDeallocLen{0};
static std::atomic<uint64_t> gNoCopyLastLogNs{0};

static void xcmAtomicMax(std::atomic<uint64_t> &slot, uint64_t val) {
    uint64_t cur = slot.load(std::memory_order_relaxed);
    while (val > cur && !slot.compare_exchange_weak(cur, val, std::memory_order_relaxed)) {}
}

static void xcmMaybeLogNoCopyStats(void) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    uint64_t prev = gNoCopyLastLogNs.load(std::memory_order_relaxed);
    if (prev != 0 && now - prev < 15ULL * 1000000000ULL) return;
    if (!gNoCopyLastLogNs.compare_exchange_strong(prev, now, std::memory_order_relaxed)) return;
    os_log_info(OS_LOG_DEFAULT,
                "XnuCpuMetal: NoCopy stats aliased=%llu(max=%llu) noDealloc=%llu(max=%llu) ro=%llu unal=%llu remapErr=%llu commitSyncCopies=%llu commitSyncBytes=%llu",
                (unsigned long long)gNoCopyAliased.load(std::memory_order_relaxed),
                (unsigned long long)gNoCopyMaxAliasedLen.load(std::memory_order_relaxed),
                (unsigned long long)gNoCopyFallbackNoDeallocator.load(std::memory_order_relaxed),
                (unsigned long long)gNoCopyMaxNoDeallocLen.load(std::memory_order_relaxed),
                (unsigned long long)gNoCopyFallbackReadOnly.load(std::memory_order_relaxed),
                (unsigned long long)gNoCopyFallbackUnaligned.load(std::memory_order_relaxed),
                (unsigned long long)gNoCopyFallbackRemapErr.load(std::memory_order_relaxed),
                (unsigned long long)gNoCopyCommitSyncCopies.load(std::memory_order_relaxed),
                (unsigned long long)gNoCopyCommitSyncBytes.load(std::memory_order_relaxed));
}

static BOOL xcmRangeIsFullyWritable(void *ptr, size_t len) {
    if (!ptr || len == 0) return NO;
    mach_vm_address_t cur = (mach_vm_address_t)ptr;
    mach_vm_address_t end = cur + (mach_vm_size_t)len;
    if (end < cur) return NO;
    while (cur < end) {
        mach_vm_address_t regAddr = cur;
        mach_vm_size_t regSize = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = mach_vm_region(mach_task_self(), &regAddr, &regSize,
                                          VM_REGION_BASIC_INFO_64,
                                          (vm_region_info_t)&info, &count, &obj);
        if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
        if (kr != KERN_SUCCESS || regSize == 0 || regAddr > cur) return NO;
        if ((info.protection & VM_PROT_WRITE) == 0) return NO;
        mach_vm_address_t next = regAddr + regSize;
        if (next <= cur) return NO;
        cur = next;
    }
    return YES;
}

static inline void xcmHashPage128(const void *data, size_t len, uint64_t out[2]) {
    const uint8_t *bytes = (const uint8_t *)data;
    uint64_t h0 = 0x9e3779b97f4a7c15ULL ^ (uint64_t)len;
    uint64_t h1 = 0xbf58476d1ce4e5b9ULL ^ ((uint64_t)len * 0x94d049bb133111ebULL);
    size_t n8 = len >> 3, i = 0;
    const uint64_t *w = (const uint64_t *)bytes;
    for (; i + 2 <= n8; i += 2) {
        uint64_t v0, v1;
        memcpy(&v0, &w[i], 8);
        memcpy(&v1, &w[i + 1], 8);
        h0 = (h0 ^ v0) * 0x9e3779b97f4a7c15ULL;
        h0 ^= h0 >> 31;
        h1 = (h1 ^ v1) * 0xbf58476d1ce4e5b9ULL;
        h1 ^= h1 >> 29;
    }
    if (i < n8) {
        uint64_t v0;
        memcpy(&v0, &w[i], 8);
        h0 = (h0 ^ v0) * 0x9e3779b97f4a7c15ULL;
    }
    for (size_t b = n8 << 3; b < len; b++) {
        h1 = (h1 ^ bytes[b]) * 0x94d049bb133111ebULL;
    }
    h0 ^= h1 >> 33; h0 *= 0xff51afd7ed558ccdULL; h0 ^= h0 >> 33;
    h1 ^= h0 >> 33; h1 *= 0xc4ceb9fe1a85ec53ULL; h1 ^= h1 >> 33;
    out[0] = h0;
    out[1] = h1;
}

@interface XcmBuffer : XcmObject {
@public
    Xm2vBuffer *_handle;
    id _device;
    MTLResourceOptions _options;
    uint64_t _length;
    MTLPurgeableState _purgeable;
    void (^_fallbackDeallocator)(void *, NSUInteger);
    void *_fallbackPtr;
    NSUInteger _fallbackLen;
    BOOL _fallbackAliased;
    BOOL _fallbackReadOnly;
    BOOL _contentsAccessed;
    BOOL _gpuWritten;
    os_unfair_lock _fallbackSyncLock;
    uint64_t *_fallbackPageTags;
    size_t _fallbackPageCount;
    BOOL _fallbackDiverged;
}
- (instancetype)initWithHandle:(Xm2vBuffer *)h device:(id)dev options:(MTLResourceOptions)opts;
- (BOOL)needsFallbackHostSync;
- (void)snapshotFallbackBaseline;
- (void)syncFromFallbackHostMemoryExcept:(XcmCommandBuffer *)skipCb;
- (void)syncFromFallbackHostMemory;
@end

@implementation XcmBuffer
- (instancetype)initWithHandle:(Xm2vBuffer *)h device:(id)dev options:(MTLResourceOptions)opts {
    if ((self = [super init])) {
        _handle = h;
        _device = dev;
        _options = opts;
        _length = xm2v_buffer_length(h);
        _purgeable = MTLPurgeableStateNonVolatile;
        _fallbackSyncLock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}
- (void)dealloc {
    if (_fallbackAliased && _fallbackDeallocator && _fallbackPtr && _fallbackLen) {
        // Detach caller's VA from the GPU blob's physical pages BEFORE releasing _handle
        // (XnuDrm::doUnmap releases the Linux physical pages immediately on XNUDRM_UNMAP).
        // Aliasing is only enabled when `_fallbackDeallocator != nil`, so the Metal NoCopy
        // contract guarantees `_fallbackPtr` remains mapped and exclusively owned by this
        // buffer until `_fallbackDeallocator` is invoked below.
        mach_vm_address_t addr = (mach_vm_address_t)_fallbackPtr;
        if (xcmRangeIsFullyWritable(_fallbackPtr, _fallbackLen)) {
            // The memory is the caller's and keeps what it holds, as on Metal: its deallocator may only drop a
            // reference to it, and a program reads what the GPU wrote there after the buffer is gone. Pages of its
            // own with the buffer's bytes take the place of the GPU's in one step; zero-filled ones, as it was for
            // every buffer, only where those cannot be had.
            mach_vm_size_t len = (mach_vm_size_t)_fallbackLen;
            mach_vm_address_t kept = 0;
            vm_prot_t curProt = 0, maxProt = 0;
            bool moved = false;
            if (mach_vm_allocate(mach_task_self(), &kept, len, VM_FLAGS_ANYWHERE) == KERN_SUCCESS) {
                memcpy((void *)kept, _fallbackPtr, _fallbackLen);
                moved = mach_vm_remap(mach_task_self(), &addr, len, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                                      mach_task_self(), kept, FALSE, &curProt, &maxProt, VM_INHERIT_DEFAULT) == KERN_SUCCESS;
                mach_vm_deallocate(mach_task_self(), kept, len);
            }
            if (!moved) {
                addr = (mach_vm_address_t)_fallbackPtr;
                mach_vm_allocate(mach_task_self(), &addr, len, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE);
            }
        }
        _fallbackAliased = NO;
    }
    if (_fallbackPageTags) { free(_fallbackPageTags); _fallbackPageTags = nullptr; }
    if (_handle) { xm2v_buffer_release(_handle); _handle = nullptr; }
    if (_fallbackDeallocator) {
        void (^d)(void *, NSUInteger) = _fallbackDeallocator;
        _fallbackDeallocator = nil;
        d(_fallbackPtr, (NSUInteger)_length);
    }
}
- (BOOL)needsFallbackHostSync {
    return (!_fallbackAliased && !_fallbackReadOnly &&
            _fallbackPtr != nullptr && _fallbackLen > 0 && _handle != nullptr);
}
- (void)snapshotFallbackBaseline {
    os_unfair_lock_lock(&_fallbackSyncLock);
    if (_fallbackDiverged || _fallbackAliased || _fallbackReadOnly ||
        !_fallbackPtr || _fallbackLen == 0 || !_handle) {
        os_unfair_lock_unlock(&_fallbackSyncLock);
        return;
    }
    size_t pages = ((size_t)_fallbackLen + 4095u) >> 12;
    uint64_t *tags = (uint64_t *)calloc(pages * 2, sizeof(uint64_t));
    if (!tags) {
        os_unfair_lock_unlock(&_fallbackSyncLock);
        return;
    }
    uint8_t chunk[16384];
    for (size_t off = 0; off < (size_t)_fallbackLen; ) {
        size_t chunkLen = (size_t)_fallbackLen - off;
        if (chunkLen > sizeof(chunk)) chunkLen = sizeof(chunk);
        mach_vm_size_t outSz = 0;
        kern_return_t kr = mach_vm_read_overwrite(
            mach_task_self(),
            (mach_vm_address_t)((const uint8_t *)_fallbackPtr + off),
            (mach_vm_size_t)chunkLen,
            (mach_vm_address_t)chunk,
            &outSz);
        if (kr != KERN_SUCCESS || outSz != (mach_vm_size_t)chunkLen) {
            free(tags);
            _fallbackPtr = nullptr;
            _fallbackLen = 0;
            os_unfair_lock_unlock(&_fallbackSyncLock);
            return;
        }
        for (size_t sub = 0; sub < chunkLen; ) {
            size_t pageIdx = (off + sub) >> 12;
            size_t pageLen = chunkLen - sub;
            if (pageLen > 4096u) pageLen = 4096u;
            xcmHashPage128(chunk + sub, pageLen, &tags[pageIdx * 2]);
            sub += pageLen;
        }
        off += chunkLen;
    }
    _fallbackPageTags = tags;
    _fallbackPageCount = pages;
    _fallbackDiverged = YES;
    _gpuWritten = YES;
    os_unfair_lock_unlock(&_fallbackSyncLock);
}
- (void)syncFromFallbackHostMemory {
    [self syncFromFallbackHostMemoryExcept:nil];
}
- (void)syncFromFallbackHostMemoryExcept:(XcmCommandBuffer *)skipCb {
    if (![self needsFallbackHostSync]) return;
    os_unfair_lock_lock(&_fallbackSyncLock);
    if (_fallbackAliased || _fallbackReadOnly || !_fallbackPtr || _fallbackLen == 0 || !_handle) {
        os_unfair_lock_unlock(&_fallbackSyncLock);
        return;
    }
    void *dst = xm2v_buffer_contents(_handle);
    if (!dst || dst == _fallbackPtr) {
        os_unfair_lock_unlock(&_fallbackSyncLock);
        return;
    }
    bool waited = false;
    uint64_t copiedBytes = 0;
    size_t minDirty = (size_t)-1;
    size_t maxDirty = 0;
    uint8_t chunk[16384];
    for (size_t off = 0; off < (size_t)_fallbackLen; ) {
        size_t chunkLen = (size_t)_fallbackLen - off;
        if (chunkLen > sizeof(chunk)) chunkLen = sizeof(chunk);
        mach_vm_size_t outSz = 0;
        kern_return_t kr = mach_vm_read_overwrite(
            mach_task_self(),
            (mach_vm_address_t)((const uint8_t *)_fallbackPtr + off),
            (mach_vm_size_t)chunkLen,
            (mach_vm_address_t)chunk,
            &outSz);
        if (kr != KERN_SUCCESS || outSz != (mach_vm_size_t)chunkLen) {
            // Caller unmapped or shrunk deallocator:nil backing memory; stop reading it to avoid SIGSEGV.
            _fallbackPtr = nullptr;
            _fallbackLen = 0;
            os_unfair_lock_unlock(&_fallbackSyncLock);
            return;
        }
        for (size_t sub = 0; sub < chunkLen; ) {
            size_t pageOff = off + sub;
            size_t pageIdx = pageOff >> 12;
            size_t pageLen = chunkLen - sub;
            if (pageLen > 4096u) pageLen = 4096u;
            uint64_t tag[2] = {0, 0};
            bool dirty = false;
            if (!_fallbackDiverged) {
                dirty = (memcmp((const uint8_t *)dst + pageOff, chunk + sub, pageLen) != 0);
            } else if (_fallbackPageTags && pageIdx < _fallbackPageCount) {
                xcmHashPage128(chunk + sub, pageLen, tag);
                dirty = (tag[0] != _fallbackPageTags[pageIdx * 2] || tag[1] != _fallbackPageTags[pageIdx * 2 + 1]);
            } else {
                dirty = true;
            }
            if (dirty) {
                if (!waited) {
                    waited = true;
                    os_unfair_lock_unlock(&_fallbackSyncLock);
                    [self xcmWaitUntilCompleteForFallbackExcept:skipCb];
                    os_unfair_lock_lock(&_fallbackSyncLock);
                    if (_fallbackAliased || _fallbackReadOnly || !_fallbackPtr || _fallbackLen == 0 || !_handle) {
                        os_unfair_lock_unlock(&_fallbackSyncLock);
                        return;
                    }
                    dst = xm2v_buffer_contents(_handle);
                    if (!dst || dst == _fallbackPtr) {
                        os_unfair_lock_unlock(&_fallbackSyncLock);
                        return;
                    }
                    kr = mach_vm_read_overwrite(
                        mach_task_self(),
                        (mach_vm_address_t)((const uint8_t *)_fallbackPtr + off),
                        (mach_vm_size_t)chunkLen,
                        (mach_vm_address_t)chunk,
                        &outSz);
                    if (kr != KERN_SUCCESS || outSz != (mach_vm_size_t)chunkLen) {
                        _fallbackPtr = nullptr;
                        _fallbackLen = 0;
                        os_unfair_lock_unlock(&_fallbackSyncLock);
                        return;
                    }
                    if (!_fallbackDiverged) {
                        dirty = (memcmp((const uint8_t *)dst + pageOff, chunk + sub, pageLen) != 0);
                    } else if (_fallbackPageTags && pageIdx < _fallbackPageCount) {
                        xcmHashPage128(chunk + sub, pageLen, tag);
                        dirty = (tag[0] != _fallbackPageTags[pageIdx * 2] || tag[1] != _fallbackPageTags[pageIdx * 2 + 1]);
                    }
                }
                if (dirty) {
                    memcpy((uint8_t *)dst + pageOff, chunk + sub, pageLen);
                    if (_fallbackDiverged && _fallbackPageTags && pageIdx < _fallbackPageCount) {
                        _fallbackPageTags[pageIdx * 2] = tag[0];
                        _fallbackPageTags[pageIdx * 2 + 1] = tag[1];
                    }
                    copiedBytes += (uint64_t)pageLen;
                    if (pageOff < minDirty) minDirty = pageOff;
                    if (pageOff + pageLen > maxDirty) maxDirty = pageOff + pageLen;
                }
            }
            sub += pageLen;
        }
        off += chunkLen;
    }
    if (copiedBytes > 0) {
        gNoCopyCommitSyncCopies.fetch_add(1, std::memory_order_relaxed);
        gNoCopyCommitSyncBytes.fetch_add(copiedBytes, std::memory_order_relaxed);
        xcmMaybeLogNoCopyStats();
        if (self.storageMode == MTLStorageModeManaged && minDirty < maxDirty) {
            xm2v_buffer_did_modify_range(_handle, minDirty, maxDirty - minDirty);
        }
    }
    os_unfair_lock_unlock(&_fallbackSyncLock);
}
- (id<MTLDevice>)device { return _device; }
- (void *)contents {
    if (_fallbackAliased) return _fallbackPtr;
    if (!_fallbackReadOnly && _fallbackPtr && _fallbackLen > 0) {
        [self snapshotFallbackBaseline];
    }
    _contentsAccessed = YES;
    return _handle ? xm2v_buffer_contents(_handle) : nullptr;
}
- (NSUInteger)length { return (NSUInteger)_length; }
- (uint64_t)gpuAddress { return _handle ? xm2v_buffer_gpu_address(_handle) : 0; }
- (void)didModifyRange:(NSRange)range {
    [self syncFromFallbackHostMemory];
    if (_handle) xm2v_buffer_did_modify_range(_handle, range.location, range.length);
}
- (MTLResourceOptions)resourceOptions { return _options; }
- (MTLStorageMode)storageMode { return (MTLStorageMode)((_options & MTLResourceStorageModeMask) >> MTLResourceStorageModeShift); }
- (MTLCPUCacheMode)cpuCacheMode { return (MTLCPUCacheMode)((_options & MTLResourceCPUCacheModeMask) >> MTLResourceCPUCacheModeShift); }
- (MTLHazardTrackingMode)hazardTrackingMode { return (MTLHazardTrackingMode)((_options & MTLResourceHazardTrackingModeMask) >> MTLResourceHazardTrackingModeShift); }
- (NSUInteger)allocatedSize { return (NSUInteger)_length; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
    MTLPurgeableState prev = _purgeable;
    if (state != MTLPurgeableStateKeepCurrent) _purgeable = state;
    return prev;
}
@end

/* ======================== Texture (with IOSurface bidirectional sync) ======================== */

static Xm2vBuffer *xcmAllocSharedReadbackBuffer(size_t len);
static bool xcmIsLinearDirectCopyFormat(MTLPixelFormat fmt);

@protocol XcmSurfaceWriter   // XcmCommandBuffer, to a texture that reads a surface it wrote
- (void)waitForSurfaces;
- (void)forceFlushAllSurfaces;
@end

@interface XcmTexture : XcmObject {
@public
    Xm2vTexture *_handle;
    id _device;
    MTLTextureType _textureType;
    MTLPixelFormat _pixelFormat;
    NSUInteger _width, _height, _depth, _mipLevels, _sampleCount, _arrayLength;
    MTLTextureUsage _usage;
    MTLTextureSwizzleChannels _swizzle;
    MTLResourceOptions _options;
    MTLPurgeableState _purgeable;
    IOSurfaceRef _iosurface;
    NSUInteger _iosurfacePlane;
    uint32_t _iosurfaceSeed;
    BOOL _iosurfaceSyncedIn;
    BOOL _iosurfaceIsYCbCrBacking;
    BOOL _iosurfaceIsLinearBufferBacked;
    BOOL _isGLDrawableSurface;
    BOOL _glDrawableComposited;
    uint64_t _glDrawableCheckedNs;
    BOOL _displayFenced;
    uint64_t _displayFenceChecked;
    XcmBuffer *_buffer;
    NSUInteger _bufferOffset;
    NSUInteger _bufferBytesPerRow;
    XcmTexture *_parent;   // of a view: the texture it was made from, and its first level and slice there
    NSUInteger _parentLevel, _parentSlice;
    // Persistent 2-slot host-visible readback ring for fused single-submit syncToIOSurface.
    XcmBuffer *_readbackBufs[2];
    size_t _readbackBpr[2];
    size_t _readbackLen[2];
    BOOL _readbackInUse[2];
    os_unfair_lock _readbackLock;
    uint64_t _lastFlushedSerial;
}
- (instancetype)initWithHandle:(Xm2vTexture *)h device:(id)dev descriptor:(MTLTextureDescriptor *)desc;
- (void)syncFromIOSurfaceIfNeeded;
- (void)syncToIOSurfaceWithSerial:(uint64_t)serial;
- (void)syncToIOSurface;
- (BOOL)shouldSkipUncompositedGLDrawableFlush;
- (BOOL)canUseStagedReadback;
- (int)acquireReadbackBuffer:(XcmBuffer * __strong *)outBuf bytesPerRow:(size_t *)outBpr;
- (void)releaseReadbackSlot:(int)slotIdx;
- (BOOL)syncToIOSurfaceFromStagedBuffer:(XcmBuffer *)buf bytesPerRow:(size_t)stagedBpr serial:(uint64_t)serial;
- (BOOL)displayFenced;
- (void)displayWritePending;
- (void)displayWriteDone;
@end

// MTLTextureSwizzleChannels as xnu_m2v.h takes it: a byte each, red lowest
static uint32_t xcmSwizzleWord(MTLTextureSwizzleChannels c) {
    return (uint32_t)c.red | (uint32_t)c.green << 8 | (uint32_t)c.blue << 16 | (uint32_t)c.alpha << 24;
}

@implementation XcmTexture
- (instancetype)initWithHandle:(Xm2vTexture *)h device:(id)dev descriptor:(MTLTextureDescriptor *)desc {
    if ((self = [super init])) {
        _handle = h;
        _device = dev;
        _textureType = desc.textureType;
        _pixelFormat = desc.pixelFormat;
        _width = desc.width;
        _height = desc.height;
        _depth = desc.depth;
        _mipLevels = desc.mipmapLevelCount;
        _sampleCount = desc.sampleCount;
        _arrayLength = desc.arrayLength;
        _usage = desc.usage;
        _swizzle = desc.swizzle;
        _options = desc.resourceOptions;
        _purgeable = MTLPurgeableStateNonVolatile;
        _readbackLock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}
- (void)dealloc {
    if (_handle) { xm2v_texture_release(_handle); _handle = nullptr; }
    if (_iosurface) { CFRelease(_iosurface); _iosurface = nullptr; }
}
static std::mutex gIOSurfaceWriterLock;
static std::unordered_map<uint32_t, __weak id> gIOSurfaceLastWriter;
static std::unordered_map<uint32_t, __weak id> gIOSurfaceLastWrittenTexture;
// A surface's writers before its last one that may not have written their pixels back yet: a frame that is not waited
// for (-waitUntilScheduled) is still in flight when the next writer of its surface registers.
static std::unordered_map<uint32_t, std::vector<__weak id>> gIOSurfaceEarlierWriters;
// Striped per-surface copy locks so concurrent IOSurface textures do not serialize each other.
static std::mutex gIOSurfaceCopyLocks[16];
static std::unordered_map<uint32_t, uint64_t> gIOSurfaceLastFlushedSerials[16];
static std::mutex &xcmIOSurfaceCopyLock(IOSurfaceRef surf) {
    return gIOSurfaceCopyLocks[IOSurfaceGetID(surf) & 15u];
}
static uint64_t &xcmIOSurfaceFlushedSerialSlot(IOSurfaceRef surf) {
    uint32_t sid = IOSurfaceGetID(surf);
    auto &m = gIOSurfaceLastFlushedSerials[sid & 15u];
    if (m.size() > 1024) m.clear();
    return m[sid];
}

static void xcmRecordIOSurfaceWriter(IOSurfaceRef surf, id cmdBuf, id texture) {
    if (!surf || !cmdBuf) return;
    uint32_t sid = IOSurfaceGetID(surf);
    if (!sid) return;
    std::lock_guard<std::mutex> lk(gIOSurfaceWriterLock);
    if (gIOSurfaceLastWriter.size() > 256) {
        for (auto it = gIOSurfaceLastWriter.begin(); it != gIOSurfaceLastWriter.end(); ) {
            id w = it->second;
            if (!w) it = gIOSurfaceLastWriter.erase(it);
            else ++it;
        }
        for (auto it = gIOSurfaceLastWrittenTexture.begin(); it != gIOSurfaceLastWrittenTexture.end(); ) {
            id t = it->second;
            if (!t) it = gIOSurfaceLastWrittenTexture.erase(it);
            else ++it;
        }
    }
    id previous = gIOSurfaceLastWriter[sid];
    if (previous && previous != cmdBuf) {
        auto &earlier = gIOSurfaceEarlierWriters[sid];
        for (auto it = earlier.begin(); it != earlier.end(); ) {
            id w = *it;
            if (!w) it = earlier.erase(it);
            else ++it;
        }
        if (earlier.size() >= 4) earlier.erase(earlier.begin());
        earlier.push_back(previous);
    }
    gIOSurfaceLastWriter[sid] = cmdBuf;
    gIOSurfaceLastWrittenTexture[sid] = texture;
}

static XcmTexture *xcmRootTexture(id tex) {
    if (!tex || ![tex isKindOfClass:[XcmTexture class]]) return nil;
    XcmTexture *cur = (XcmTexture *)tex;
    while (cur->_parent) cur = cur->_parent;
    return cur;
}

// Per-IOSurfaceID write count for XcmGLDrawable surfaces (shared across views of the same surface).
// The first 2 commits always flush to IOSurface so classic CGLSetSurface apps (where WindowServer
// attaches on the first SLSFlushSurface) always present valid pixels; once WindowServer calls
// newTextureWithSurface:buffer:, it sets "XcmGLDrawableComposited" = true so all subsequent frames
// flush. Layer-backed apps (like lzc-player) blit Pair A -> Pair B in-process and WindowServer
// never attaches to Pair A, so frames 3+ skip the wasted 16.8 MB GPU->CPU readback completely.
static std::mutex gGLDrawableStateLock;
static std::unordered_map<uint32_t, uint32_t> gGLDrawableWriteCounts;

static bool xcmGLDrawableSkipDisabled(void) {
    static bool off = getenv("XNU_CPU_METAL_NO_SKIP_GL_DRAWABLE") != nullptr;
    return off;
}
static bool xcmStagedReadbackDisabled(void) {
    static bool off = getenv("XNU_CPU_METAL_NO_STAGED_READBACK") != nullptr;
    return off;
}
static bool xcmIOSurfCacheDisabled(void) {
    static bool off = getenv("XNU_CPU_METAL_NO_IOSURF_CACHE") != nullptr;
    return off;
}
static bool xcmLinearIOSurfDisabled(void) {
    static bool off = getenv("XNU_CPU_METAL_NO_LINEAR_IOSURF") != nullptr;
    return off;
}

static bool xcmCheckIOSurfaceBoolValue(IOSurfaceRef surf, CFStringRef key) {
    if (!surf) return false;
    CFTypeRef val = IOSurfaceCopyValue(surf, key);
    if (!val) return false;
    bool res = (val == kCFBooleanTrue);
    CFRelease(val);
    return res;
}

static void xcmInitGLDrawableFlags(XcmTexture *tex, IOSurfaceRef surf) {
    if (!tex || !surf) return;
    if (xcmCheckIOSurfaceBoolValue(surf, CFSTR("XcmGLDrawableSurface"))) {
        tex->_isGLDrawableSurface = YES;
        tex->_glDrawableComposited = xcmCheckIOSurfaceBoolValue(surf, CFSTR("XcmGLDrawableComposited")) ? YES : NO;
        tex->_glDrawableCheckedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    }
}

// The command buffer that last drew into `surf` through `texture` (or any view sharing the same
// root XcmTexture / VkImage), nil when the surface's last writer drew through another VkImage.
static id xcmIOSurfaceWriterThrough(IOSurfaceRef surf, id texture) {
    uint32_t sid = surf ? IOSurfaceGetID(surf) : 0;
    if (!sid) return nil;
    XcmTexture *reqRoot = xcmRootTexture(texture);
    std::lock_guard<std::mutex> lk(gIOSurfaceWriterLock);
    auto t = gIOSurfaceLastWrittenTexture.find(sid);
    if (t == gIOSurfaceLastWrittenTexture.end()) return nil;
    id last = t->second;
    if (last != texture && (!reqRoot || xcmRootTexture(last) != reqRoot)) return nil;
    auto w = gIOSurfaceLastWriter.find(sid);
    return w == gIOSurfaceLastWriter.end() ? nil : (id)w->second;
}

static BOOL xcmCommandBufferFlushedIOSurfaces(id cmdBuf);
static bool xcmCommandBufferSubmitted(id cmdBuf);

static void xcmFlushIOSurfaceWriter(IOSurfaceRef surf) {
    if (!surf) return;
    uint32_t sid = IOSurfaceGetID(surf);
    if (!sid) return;
    NSMutableArray *writers = [NSMutableArray array];   // the earlier ones first
    {
        std::lock_guard<std::mutex> lk(gIOSurfaceWriterLock);
        auto e = gIOSurfaceEarlierWriters.find(sid);
        if (e != gIOSurfaceEarlierWriters.end()) {
            for (auto &weak : e->second) {
                id w = weak;
                if (w) [writers addObject:w];
            }
        }
        auto it = gIOSurfaceLastWriter.find(sid);
        if (it != gIOSurfaceLastWriter.end()) {
            id w = it->second;
            if (w) [writers addObject:w];
        }
    }
    for (id writer in writers) {
        // Not one that waits in its queue's line (enqueue): it runs after command buffers that are not committed yet.
        // And for what it drew only: its handlers keep their turn, which may be behind one that wants a lock the caller holds.
        if ([writer respondsToSelector:@selector(forceFlushAllSurfaces)] && xcmCommandBufferSubmitted(writer)) {
            [(id<XcmSurfaceWriter>)writer forceFlushAllSurfaces];
        } else if ([writer respondsToSelector:@selector(waitForSurfaces)] && xcmCommandBufferSubmitted(writer)) {
            [(id<XcmSurfaceWriter>)writer waitForSurfaces];
        }
    }
    if (writers.count > 1) {
        std::lock_guard<std::mutex> lk(gIOSurfaceWriterLock);
        auto e = gIOSurfaceEarlierWriters.find(sid);
        if (e != gIOSurfaceEarlierWriters.end()) {
            auto &earlier = e->second;
            for (auto it = earlier.begin(); it != earlier.end(); ) {
                id w = *it;
                if (!w || xcmCommandBufferFlushedIOSurfaces(w)) it = earlier.erase(it);
                else ++it;
            }
            if (earlier.empty()) gIOSurfaceEarlierWriters.erase(e);
        }
    }
}

static NSUInteger xcmPixelFormatBpp(MTLPixelFormat fmt) {
    switch (fmt) {
        case MTLPixelFormatA8Unorm: case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Snorm:
        case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint: case MTLPixelFormatStencil8:
        case MTLPixelFormatR8Unorm_sRGB:
            return 1;
        case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Snorm: case MTLPixelFormatR16Uint:
        case MTLPixelFormatR16Sint: case MTLPixelFormatR16Float: case MTLPixelFormatRG8Unorm:
        case MTLPixelFormatRG8Snorm: case MTLPixelFormatRG8Uint: case MTLPixelFormatRG8Sint:
        case MTLPixelFormatDepth16Unorm: case MTLPixelFormatRG8Unorm_sRGB:
        case MTLPixelFormatB5G6R5Unorm: case MTLPixelFormatA1BGR5Unorm: case MTLPixelFormatABGR4Unorm:
        case MTLPixelFormatBGR5A1Unorm: case MTLPixelFormatGBGR422: case MTLPixelFormatBGRG422:
            return 2;
        case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRGBA16Snorm: case MTLPixelFormatRGBA16Uint:
        case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRGBA16Float:
        case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRG32Float:
        case MTLPixelFormatDepth32Float_Stencil8:
        case MTLPixelFormatBGRA10_XR: case MTLPixelFormatBGRA10_XR_sRGB:
            return 8;
        case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: case MTLPixelFormatRGBA32Float:
            return 16;
        default:
            return 4;
    }
}

// Resolve linear base pointer and bytes-per-row for an IOSurface plane (while locked),
// treating '&'-prefixed lossless-compressed formats (&BGA, &b3a, &RhA, &R10, etc.) as linear
// uncompressed rows and computing 64-byte aligned planes for 2-plane b3a8/&b3a when bpr==0.
static bool xcmIOSurfacePlaneLayout(IOSurfaceRef surf, NSUInteger plane, NSUInteger width, NSUInteger height,
                                    MTLPixelFormat fmt, void **outBase, size_t *outBpr) {
    if (!surf || !width || !height) return false;
    void *rootBase = IOSurfaceGetBaseAddress(surf);
    size_t allocSz = IOSurfaceGetAllocSize(surf);
    size_t planeCount = IOSurfaceGetPlaneCount(surf);
    bool usePlane = (planeCount > 0 && plane < planeCount);
    void *base = usePlane ? IOSurfaceGetBaseAddressOfPlane(surf, plane) : rootBase;
    size_t bpr = usePlane ? IOSurfaceGetBytesPerRowOfPlane(surf, plane) : IOSurfaceGetBytesPerRow(surf);

    if (bpr == 0) {
        uint32_t pf = IOSurfaceGetPixelFormat(surf);
        // 2-plane RGB10A8_2P_XR10 ('b3a8' or compressed '&b3a') reporting 0 plane row bytes.
        if ((pf == 0x62336138u || pf == 0x26623361u) && plane < 2 && rootBase) {
            size_t sw = IOSurfaceGetWidth(surf), sh = IOSurfaceGetHeight(surf);
            size_t row0 = (sw * 4 + 63) & ~(size_t)63;
            size_t row1 = (sw + 63) & ~(size_t)63;
            if (sw && sh && row0 * sh + row1 * sh <= allocSz) {
                base = (uint8_t *)rootBase + (plane == 0 ? 0 : row0 * sh);
                bpr = (plane == 0) ? row0 : row1;
            }
        }
        if (bpr == 0) {
            if (!base) base = rootBase;
            bpr = IOSurfaceGetBytesPerRow(surf);
        }
        if (bpr == 0) {
            bpr = ((size_t)width * xcmPixelFormatBpp(fmt) + 63) & ~(size_t)63;
        }
    }
    if (!base || bpr == 0) return false;
    if (rootBase && allocSz > 0) {
        uintptr_t r = (uintptr_t)rootBase, b = (uintptr_t)base;
        if (b < r || (b - r) + bpr * (size_t)height > allocSz) {
            // Clamp to unaligned width*bpp if padded bpr slightly exceeds allocSz on last row.
            size_t minBpr = (size_t)width * xcmPixelFormatBpp(fmt);
            if (b < r || (b - r) + minBpr * (size_t)height > allocSz) return false;
        }
    }
    *outBase = base;
    *outBpr = bpr;
    return true;
}

static bool xcmParallelCopyDisabled(void) {
    static bool off = getenv("XNU_CPU_METAL_NO_PAR_COPY") != nullptr;
    return off;
}

static inline void xcmStoreBarrierAfterMemcpy(void) {
#if defined(__aarch64__)
    __asm__ volatile("dmb ishst" ::: "memory");
#else
    std::atomic_thread_fence(std::memory_order_release);
#endif
}

static inline void xcmFullInnerShareableSync(void) {
#if defined(__aarch64__)
    __asm__ volatile("dsb ish" ::: "memory");
#else
    std::atomic_thread_fence(std::memory_order_seq_cst);
#endif
}

static void xcmCopy2D(void *dstBase, size_t dstBpr, const void *srcBase, size_t srcBpr,
                      size_t rowBytes, size_t height) {
    if (!dstBase || !srcBase || rowBytes == 0 || height == 0) return;
    const size_t totalBytes = rowBytes * height;
    // Engage 4-way GCD parallel memcpy for large surfaces (>= 4 MiB, >= 64 rows) so 16.8 MB Pair B
    // and 33.2 MB 4K framebuffer transfers use idle ARM64 cores without adding overhead to tiny copies.
    if (!xcmParallelCopyDisabled() && totalBytes >= (4ULL * 1024ULL * 1024ULL) && height >= 64) {
        const size_t stripes = 4;
        uint8_t *d = (uint8_t *)dstBase;
        const uint8_t *s = (const uint8_t *)srcBase;
        const size_t rowsPer = (height + stripes - 1) / stripes;
        if (dstBpr == srcBpr) {
            dispatch_apply(stripes, DISPATCH_APPLY_AUTO, ^(size_t i) {
                size_t y0 = i * rowsPer;
                if (y0 >= height) return;
                size_t y1 = y0 + rowsPer;
                if (y1 > height) y1 = height;
                size_t rows = y1 - y0;
                size_t bytes = (y1 == height) ? ((rows - 1) * dstBpr + rowBytes) : (rows * dstBpr);
                memcpy(d + y0 * dstBpr, s + y0 * srcBpr, bytes);
                xcmStoreBarrierAfterMemcpy();
            });
            return;
        }
        dispatch_apply(stripes, DISPATCH_APPLY_AUTO, ^(size_t i) {
            size_t y0 = i * rowsPer;
            if (y0 >= height) return;
            size_t y1 = y0 + rowsPer;
            if (y1 > height) y1 = height;
            for (size_t y = y0; y < y1; y++) {
                memcpy(d + y * dstBpr, s + y * srcBpr, rowBytes);
            }
            xcmStoreBarrierAfterMemcpy();
        });
        return;
    }
    if (dstBpr == srcBpr) {
        size_t bytes = (height - 1) * dstBpr + rowBytes;
        memcpy(dstBase, srcBase, bytes);
        xcmStoreBarrierAfterMemcpy();
    } else {
        uint8_t *d = (uint8_t *)dstBase;
        const uint8_t *s = (const uint8_t *)srcBase;
        for (size_t y = 0; y < height; y++) {
            memcpy(d + y * dstBpr, s + y * srcBpr, rowBytes);
        }
        xcmStoreBarrierAfterMemcpy();
    }
}

- (void)syncFromIOSurfaceIfNeeded {
    if (!_iosurface || !_handle) return;
    XcmTexture *root = xcmRootTexture(self) ?: self;
    if (!root->_iosurface || !root->_handle) return;
    // The surface's last writer drew through this texture (or a view of the same VkImage) and
    // has not written the pixels back yet: the texture is ahead of the surface, nothing to pull.
    id writer = xcmIOSurfaceWriterThrough(root->_iosurface, root);
    if (writer && !xcmCommandBufferFlushedIOSurfaces(writer)) return;
    xcmFlushIOSurfaceWriter(root->_iosurface);
    uint32_t curSeed = IOSurfaceGetSeed(root->_iosurface);
    if (!root->_iosurfaceSyncedIn || curSeed != root->_iosurfaceSeed) {
        // Ensure no in-flight CB is still sampling this texture's VkImage or linear buffer before overwriting it.
        [root xcmWaitUntilCompleteForFallbackExcept:nil];
        if (root != self) [self xcmWaitUntilCompleteForFallbackExcept:nil];
        if (root->_buffer) [root->_buffer xcmWaitUntilCompleteForFallbackExcept:nil];
    }
    BOOL syncedNow = NO;
    uint32_t finalSeed = 0;
    @synchronized(root) {
        if (!root->_iosurface || !root->_handle) return;
        uint32_t seed = IOSurfaceGetSeed(root->_iosurface);
        if (root->_iosurfaceSyncedIn && seed == root->_iosurfaceSeed) {
            finalSeed = seed;
            syncedNow = YES;
        } else if (IOSurfaceLock(root->_iosurface, kIOSurfaceLockReadOnly, nullptr) == kIOReturnSuccess) {
            if (root->_iosurfaceIsYCbCrBacking && root->_buffer && root->_buffer->_handle) {
                void *src = IOSurfaceGetBaseAddress(root->_iosurface);
                size_t allocSz = IOSurfaceGetAllocSize(root->_iosurface);
                void *dst = xm2v_buffer_contents(root->_buffer->_handle);
                size_t copySz = allocSz < (size_t)root->_buffer->_length ? allocSz : (size_t)root->_buffer->_length;
                if (src && dst && copySz > 0) memcpy(dst, src, copySz);
            } else if (root->_iosurfaceIsLinearBufferBacked && root->_buffer && root->_buffer->_handle) {
                void *base = nullptr;
                size_t surfBpr = 0;
                void *dst = xm2v_buffer_contents(root->_buffer->_handle);
                if (xcmIOSurfacePlaneLayout(root->_iosurface, root->_iosurfacePlane, root->_width, root->_height, root->_pixelFormat, &base, &surfBpr)) {
                    std::lock_guard<std::mutex> copy(xcmIOSurfaceCopyLock(root->_iosurface));
                    size_t bpp = (size_t)xcmPixelFormatBpp(root->_pixelFormat);
                    size_t rowBytes = (size_t)root->_width * bpp;
                    if (dst && rowBytes <= root->_bufferBytesPerRow &&
                        root->_bufferBytesPerRow * (size_t)root->_height <= (size_t)root->_buffer->_length) {
                        xcmCopy2D(dst, root->_bufferBytesPerRow, base, surfBpr, rowBytes, (size_t)root->_height);
                    } else {
                        xm2v_texture_replace_region(root->_handle, 0, 0, 0, root->_width, root->_height, 1, 0, 0, base, surfBpr, 0);
                    }
                }
            } else {
                void *base = nullptr;
                size_t bpr = 0;
                if (xcmIOSurfacePlaneLayout(root->_iosurface, root->_iosurfacePlane, root->_width, root->_height, root->_pixelFormat, &base, &bpr)) {
                    std::lock_guard<std::mutex> copy(xcmIOSurfaceCopyLock(root->_iosurface));
                    xm2v_texture_replace_region(root->_handle, 0, 0, 0, root->_width, root->_height, 1, 0, 0, base, bpr, 0);
                }
            }
            IOSurfaceUnlock(root->_iosurface, kIOSurfaceLockReadOnly, nullptr);
            root->_iosurfaceSeed = seed;
            root->_iosurfaceSyncedIn = YES;
            finalSeed = seed;
            syncedNow = YES;
        }
    }
    if (syncedNow && root != self) {
        @synchronized(self) {
            _iosurfaceSeed = finalSeed;
            _iosurfaceSyncedIn = YES;
        }
    }
}
- (BOOL)shouldSkipUncompositedGLDrawableFlush {
    if (!_iosurface || !_isGLDrawableSurface || xcmGLDrawableSkipDisabled()) return NO;
    XcmTexture *root = xcmRootTexture(self) ?: self;
    if (root->_glDrawableComposited) return NO;
    uint32_t sid = IOSurfaceGetID(_iosurface);
    if (!sid) return NO;
    uint32_t writes = 0;
    {
        std::lock_guard<std::mutex> lk(gGLDrawableStateLock);
        if (gGLDrawableWriteCounts.size() > 512) gGLDrawableWriteCounts.clear();
        writes = ++gGLDrawableWriteCounts[sid];
    }
    // Always flush the first 2 frames so classic CGLSetSurface apps (where WindowServer opens
    // the surface on the first SLSFlushSurface) present valid pixels and mark it composited.
    if (writes <= 2) return NO;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!root->_glDrawableCheckedNs || now - root->_glDrawableCheckedNs >= 250000000ULL || writes == 3) {
        root->_glDrawableCheckedNs = now;
        if (xcmCheckIOSurfaceBoolValue(_iosurface, CFSTR("XcmGLDrawableComposited"))) {
            root->_glDrawableComposited = YES;
            _glDrawableComposited = YES;
            return NO;
        }
    }
    // Keep root texture seed synced with current IOSurface seed so subsequent in-process GPU
    // sampling of this surface (e.g., Pair A -> Pair B blit) never overwrites fresh GPU pixels.
    uint32_t curSeed = IOSurfaceGetSeed(_iosurface);
    @synchronized(root) {
        root->_iosurfaceSeed = curSeed;
        root->_iosurfaceSyncedIn = YES;
    }
    if (root != self) {
        @synchronized(self) {
            _iosurfaceSeed = curSeed;
            _iosurfaceSyncedIn = YES;
        }
    }
    return YES;
}
- (BOOL)canUseStagedReadback {
    if (xcmStagedReadbackDisabled()) return NO;
    if (!_iosurface || !_handle) return NO;
    if (_iosurfaceIsYCbCrBacking || _iosurfaceIsLinearBufferBacked) return NO;
    if (_textureType != MTLTextureType2D || _sampleCount != 1 || _width == 0 || _height == 0) return NO;
    return xcmIsLinearDirectCopyFormat(_pixelFormat) ? YES : NO;
}
- (int)acquireReadbackBuffer:(XcmBuffer * __strong *)outBuf bytesPerRow:(size_t *)outBpr {
    if (!outBuf || !outBpr || ![self canUseStagedReadback]) return -1;
    XcmTexture *owner = xcmRootTexture(self) ?: self;
    size_t bpp = (size_t)xcmPixelFormatBpp(_pixelFormat);
    size_t minRow = (size_t)_width * bpp;
    size_t planeCount = IOSurfaceGetPlaneCount(_iosurface);
    size_t surfBpr = (planeCount > 0 && _iosurfacePlane < planeCount)
        ? IOSurfaceGetBytesPerRowOfPlane(_iosurface, _iosurfacePlane)
        : IOSurfaceGetBytesPerRow(_iosurface);
    size_t stagedBpr = (surfBpr >= minRow && (surfBpr % bpp) == 0 && (surfBpr & 15u) == 0)
        ? surfBpr
        : ((minRow + 63u) & ~(size_t)63u);
    size_t needed = stagedBpr * (size_t)_height;
    if (needed == 0) return -1;

    int chosen = -1;
    XcmBuffer *existing = nil;
    os_unfair_lock_lock(&owner->_readbackLock);
    for (int i = 0; i < 2; i++) {
        if (!owner->_readbackInUse[i] && owner->_readbackBufs[i] && owner->_readbackLen[i] >= needed) {
            owner->_readbackInUse[i] = YES;
            owner->_readbackBpr[i] = stagedBpr;
            existing = owner->_readbackBufs[i];
            chosen = i;
            break;
        }
    }
    if (chosen < 0) {
        for (int i = 0; i < 2; i++) {
            if (!owner->_readbackInUse[i]) {
                owner->_readbackInUse[i] = YES;
                chosen = i;
                break;
            }
        }
    }
    os_unfair_lock_unlock(&owner->_readbackLock);
    if (chosen < 0) return -1;

    if (!existing) {
        Xm2vBuffer *bh = xcmAllocSharedReadbackBuffer(needed);
        if (!bh) {
            os_unfair_lock_lock(&owner->_readbackLock);
            owner->_readbackInUse[chosen] = NO;
            os_unfair_lock_unlock(&owner->_readbackLock);
            return -1;
        }
        existing = [[XcmBuffer alloc] initWithHandle:bh device:_device options:MTLResourceStorageModeShared];
        if (!existing) {
            xm2v_buffer_release(bh);
            os_unfair_lock_lock(&owner->_readbackLock);
            owner->_readbackInUse[chosen] = NO;
            os_unfair_lock_unlock(&owner->_readbackLock);
            return -1;
        }
        os_unfair_lock_lock(&owner->_readbackLock);
        owner->_readbackBufs[chosen] = existing;
        owner->_readbackLen[chosen] = needed;
        owner->_readbackBpr[chosen] = stagedBpr;
        os_unfair_lock_unlock(&owner->_readbackLock);
    }
    *outBuf = existing;
    *outBpr = stagedBpr;
    return chosen;
}
- (void)releaseReadbackSlot:(int)slotIdx {
    if (slotIdx < 0 || slotIdx >= 2) return;
    XcmTexture *owner = xcmRootTexture(self) ?: self;
    os_unfair_lock_lock(&owner->_readbackLock);
    owner->_readbackInUse[slotIdx] = NO;
    os_unfair_lock_unlock(&owner->_readbackLock);
}
- (BOOL)syncToIOSurfaceFromStagedBuffer:(XcmBuffer *)buf bytesPerRow:(size_t)stagedBpr serial:(uint64_t)serial {
    if (!buf || !buf->_handle || stagedBpr == 0) return NO;
    void *src = xm2v_buffer_contents(buf->_handle);
    if (!src) return NO;
    size_t bpp = (size_t)xcmPixelFormatBpp(_pixelFormat);
    size_t rowBytes = (size_t)_width * bpp;
    if (stagedBpr < rowBytes || stagedBpr * (size_t)_height > (size_t)buf->_length) return NO;
    XcmTexture *root = xcmRootTexture(self) ?: self;
    BOOL ok = NO;
    uint32_t newSeed = 0;
    @synchronized(root) {
        if (!_iosurface || !_handle) return NO;
        if (IOSurfaceLock(_iosurface, 0, nullptr) == kIOReturnSuccess) {
            void *base = nullptr;
            size_t dstBpr = 0;
            if (xcmIOSurfacePlaneLayout(_iosurface, _iosurfacePlane, _width, _height, _pixelFormat, &base, &dstBpr) &&
                dstBpr >= rowBytes) {
                std::lock_guard<std::mutex> copy(xcmIOSurfaceCopyLock(_iosurface));
                uint64_t &surfSerial = xcmIOSurfaceFlushedSerialSlot(_iosurface);
                if (serial == 0 || (serial >= surfSerial && serial >= root->_lastFlushedSerial)) {
                    xcmCopy2D(base, dstBpr, src, stagedBpr, rowBytes, (size_t)_height);
                    if (serial > root->_lastFlushedSerial) root->_lastFlushedSerial = serial;
                    if (serial > surfSerial) surfSerial = serial;
                }
                ok = YES;
                if (xcmTraceOn()) {
                    const uint8_t *p = (const uint8_t *)base;
                    size_t nz = 0;
                    for (size_t i = 0; i < dstBpr * _height; i++) if (p[i]) nz++;
                    fprintf(stderr, "XCM syncToIOSurface[staged](%p surf=%p fmt=%lu %lux%lu bpr=%zu) ok=1 nz=%zu/%zu\n",
                            (__bridge void *)self, _iosurface, (unsigned long)_pixelFormat,
                            (unsigned long)_width, (unsigned long)_height, dstBpr, nz, dstBpr * _height);
                }
            }
            IOSurfaceUnlock(_iosurface, 0, nullptr);
            if (ok) {
                newSeed = IOSurfaceGetSeed(_iosurface);
                root->_iosurfaceSeed = newSeed;
                root->_iosurfaceSyncedIn = YES;
            }
        }
    }
    if (ok && root != self) {
        @synchronized(self) {
            _iosurfaceSeed = newSeed;
            _iosurfaceSyncedIn = YES;
        }
    }
    return ok;
}
- (void)syncToIOSurfaceWithSerial:(uint64_t)serial {
    XcmTexture *root = xcmRootTexture(self) ?: self;
    BOOL okSync = NO;
    uint32_t newSeed = 0;
    @synchronized(root) {
        if (!_iosurface || !_handle) return;
        if (IOSurfaceLock(_iosurface, 0, nullptr) == kIOReturnSuccess) {
            void *base = nullptr;
            size_t bpr = 0;
            if (xcmIOSurfacePlaneLayout(_iosurface, _iosurfacePlane, _width, _height, _pixelFormat, &base, &bpr)) {
                bool ok = true;
                {
                    std::lock_guard<std::mutex> copy(xcmIOSurfaceCopyLock(_iosurface));
                    uint64_t &surfSerial = xcmIOSurfaceFlushedSerialSlot(_iosurface);
                    if (serial == 0 || (serial >= surfSerial && serial >= root->_lastFlushedSerial)) {
                        ok = xm2v_texture_get_bytes(_handle, base, bpr, 0, 0, 0, 0, _width, _height, 1, 0, 0);
                        if (ok) {
                            if (serial > root->_lastFlushedSerial) root->_lastFlushedSerial = serial;
                            if (serial > surfSerial) surfSerial = serial;
                        }
                    }
                }
                if (!ok) {
                    static int sSyncFailLogs = 0;
                    if (sSyncFailLogs < 10) {
                        sSyncFailLogs++;
                        os_log_error(OS_LOG_DEFAULT,
                                     "XnuCpuMetal: syncToIOSurface failed (sid=0x%x surfFmt=0x%x fmt=%lu %lux%lu bpr=%zu): %{public}s",
                                     IOSurfaceGetID(_iosurface), IOSurfaceGetPixelFormat(_iosurface),
                                     (unsigned long)_pixelFormat, (unsigned long)_width, (unsigned long)_height,
                                     bpr, xm2v_last_error() ?: "?");
                    }
                }
                if (xcmTraceOn() || !ok) {
                    const uint8_t *p = (const uint8_t *)base;
                    size_t nz = 0;
                    for (size_t i = 0; i < bpr * _height; i++) if (p[i]) nz++;
                    fprintf(stderr, "XCM syncToIOSurface(%p surf=%p fmt=%lu %lux%lu bpr=%zu) ok=%d nz=%zu/%zu err=%s\n",
                            (__bridge void *)self, _iosurface, (unsigned long)_pixelFormat,
                            (unsigned long)_width, (unsigned long)_height, bpr, ok, nz, bpr * _height,
                            ok ? "ok" : xm2v_last_error());
                }
            }
            IOSurfaceUnlock(_iosurface, 0, nullptr);
            newSeed = IOSurfaceGetSeed(_iosurface);
            root->_iosurfaceSeed = newSeed;
            root->_iosurfaceSyncedIn = YES;
            okSync = YES;
        }
    }
    if (okSync && root != self) {
        @synchronized(self) {
            _iosurfaceSeed = newSeed;
            _iosurfaceSyncedIn = YES;
        }
    }
}
- (void)syncToIOSurface {
    [self syncToIOSurfaceWithSerial:0];
}
// XnuDisplay shows a framebuffer it is swapped only once the frame's pixels are in the surface, and says so on the
// surfaces it has been swapped ("XnuDisplayFence"): the frame that draws one need not be waited for. It is told through
// "XnuDisplayPending", true from the frame's commit until its pixels are written back.
- (BOOL)displayFenced {
    if (!_iosurface) return NO;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    // To compare: while the file /var/tmp/xnu-cpu-metal-wait-frames exists, every frame is waited for as before.
    static std::atomic<uint64_t> sFileChecked{0};
    static std::atomic<bool> sWaitFrames{false};
    if (now - sFileChecked.load(std::memory_order_relaxed) > 250000000ull) {
        sFileChecked.store(now, std::memory_order_relaxed);
        sWaitFrames.store(access("/var/tmp/xnu-cpu-metal-wait-frames", F_OK) == 0, std::memory_order_relaxed);
    }
    if (sWaitFrames.load(std::memory_order_relaxed)) return NO;
    if (_displayFenced) return YES;
    if (_displayFenceChecked && now - _displayFenceChecked < 250000000ull) return NO;
    _displayFenceChecked = now;
    CFTypeRef value = IOSurfaceCopyValue(_iosurface, CFSTR("XnuDisplayFence"));
    if (value) {
        _displayFenced = (value == kCFBooleanTrue);
        CFRelease(value);
    }
    return _displayFenced;
}
// The count is the surface's, not this object's: two textures of one surface can each have a frame in flight, and the
// surface is pending until the last of them is written back.
static std::mutex gDisplayPendingLock;
static std::unordered_map<uint32_t, int> gDisplayPending;   // by surface id; absent: none
- (void)displayWritePending {
    if (!_iosurface) return;
    std::lock_guard<std::mutex> lk(gDisplayPendingLock);
    if (gDisplayPending[IOSurfaceGetID(_iosurface)]++ == 0) IOSurfaceSetValue(_iosurface, CFSTR("XnuDisplayPending"), kCFBooleanTrue);
}
- (void)displayWriteDone {
    if (!_iosurface) return;
    std::lock_guard<std::mutex> lk(gDisplayPendingLock);
    auto it = gDisplayPending.find(IOSurfaceGetID(_iosurface));
    if (it == gDisplayPending.end()) return;
    if (--it->second > 0) return;
    gDisplayPending.erase(it);
    xcmFullInnerShareableSync();
    IOSurfaceSetValue(_iosurface, CFSTR("XnuDisplayPending"), kCFBooleanFalse);
}
- (id<MTLDevice>)device { return _device; }
- (MTLTextureType)textureType { return _textureType; }
- (MTLPixelFormat)pixelFormat { return _pixelFormat; }
- (NSUInteger)width { return _width; }
- (NSUInteger)height { return _height; }
- (NSUInteger)depth { return _depth; }
- (NSUInteger)mipmapLevelCount { return _mipLevels; }
- (NSUInteger)sampleCount { return _sampleCount; }
- (NSUInteger)arrayLength { return _arrayLength; }
- (MTLTextureUsage)usage { return _usage; }
- (MTLResourceOptions)resourceOptions { return _options; }
- (MTLStorageMode)storageMode { return (MTLStorageMode)((_options & MTLResourceStorageModeMask) >> MTLResourceStorageModeShift); }
- (MTLCPUCacheMode)cpuCacheMode { return (MTLCPUCacheMode)((_options & MTLResourceCPUCacheModeMask) >> MTLResourceCPUCacheModeShift); }
- (MTLHazardTrackingMode)hazardTrackingMode { return (MTLHazardTrackingMode)((_options & MTLResourceHazardTrackingModeMask) >> MTLResourceHazardTrackingModeShift); }
- (BOOL)isFramebufferOnly { return NO; }
- (BOOL)allowGPUOptimizedContents { return YES; }
- (BOOL)isDrawable { return NO; }
- (NSUInteger)protectionOptions { return 0; }
- (NSUInteger)allocatedSize {
    NSUInteger bpp = xcmPixelFormatBpp(_pixelFormat);
    NSUInteger sz = MAX(1ul, _width) * MAX(1ul, _height) * MAX(1ul, _depth) * MAX(1ul, _arrayLength) * MAX(1ul, _sampleCount) * bpp;
    return (sz + 255ul) & ~255ul;
}
- (id<MTLTexture>)parentTexture { return (id<MTLTexture>)_parent; }
- (NSUInteger)parentRelativeLevel { return _parentLevel; }
- (NSUInteger)parentRelativeSlice { return _parentSlice; }
- (id<MTLBuffer>)buffer { return (id<MTLBuffer>)_buffer; }
- (NSUInteger)bufferOffset { return _bufferOffset; }
- (NSUInteger)bufferBytesPerRow { return _bufferBytesPerRow; }
- (IOSurfaceRef)iosurface { return _iosurface; }
- (NSUInteger)iosurfacePlane { return _iosurfacePlane; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
    MTLPurgeableState prev = _purgeable;
    if (state != MTLPurgeableStateKeepCurrent) _purgeable = state;
    return prev;
}
static bool xcmIsLinearDirectCopyFormat(MTLPixelFormat fmt) {
    switch (fmt) {
        case MTLPixelFormatA8Unorm: case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Snorm:
        case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint:
        case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Snorm: case MTLPixelFormatR16Uint:
        case MTLPixelFormatR16Sint: case MTLPixelFormatR16Float:
        case MTLPixelFormatRG8Unorm: case MTLPixelFormatRG8Snorm: case MTLPixelFormatRG8Uint: case MTLPixelFormatRG8Sint:
        case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Snorm: case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGBA8Sint:
        case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatRGB10A2Uint:
        case MTLPixelFormatBGR10A2Unorm: case MTLPixelFormatRG11B10Float: case MTLPixelFormatRGB9E5Float:
        case MTLPixelFormatRG16Unorm: case MTLPixelFormatRG16Snorm: case MTLPixelFormatRG16Uint:
        case MTLPixelFormatRG16Sint: case MTLPixelFormatRG16Float:
        case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: case MTLPixelFormatR32Float:
        case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRGBA16Snorm: case MTLPixelFormatRGBA16Uint:
        case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRGBA16Float:
        case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRG32Float:
        case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: case MTLPixelFormatRGBA32Float:
            return true;
        default:
            return false;
    }
}
- (void)replaceRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice
            withBytes:(const void *)pixelBytes bytesPerRow:(NSUInteger)bytesPerRow bytesPerImage:(NSUInteger)bytesPerImage {
    if (_handle) {
        bool isSurfaceBase = (_iosurface && level == 0 && slice == 0);
        bool full2D = (region.origin.x == 0 && region.origin.y == 0 && region.origin.z == 0 &&
                       region.size.width == _width && region.size.height == _height && region.size.depth == 1);
        XcmTexture *root = isSurfaceBase ? (xcmRootTexture(self) ?: self) : self;
        // Partial writes only need existing IOSurface contents if the texture has not yet been synced in.
        if (isSurfaceBase && !full2D) [self syncFromIOSurfaceIfNeeded];
        if (isSurfaceBase) {
            [root xcmWaitUntilCompleteForFallbackExcept:nil];
            if (root != self) [self xcmWaitUntilCompleteForFallbackExcept:nil];
            if (root->_buffer) [root->_buffer xcmWaitUntilCompleteForFallbackExcept:nil];
        }
        xm2v_texture_replace_region(_handle,
            region.origin.x, region.origin.y, region.origin.z,
            region.size.width, region.size.height, region.size.depth,
            level, slice, pixelBytes, bytesPerRow, bytesPerImage);
        if (isSurfaceBase) {
            bool copiedDirect = false;
            uint32_t newSeed = 0;
            if (pixelBytes && !_iosurfaceIsYCbCrBacking && xcmIsLinearDirectCopyFormat(_pixelFormat) &&
                region.size.depth == 1 && region.origin.x + region.size.width <= _width &&
                region.origin.y + region.size.height <= _height) {
                size_t bpp = (size_t)xcmPixelFormatBpp(_pixelFormat);
                size_t rowBytes = (size_t)region.size.width * bpp;
                size_t srcStride = bytesPerRow ? (size_t)bytesPerRow : rowBytes;
                if (srcStride >= rowBytes) {
                    @synchronized(root) {
                        if (_iosurface && IOSurfaceLock(_iosurface, 0, nullptr) == kIOReturnSuccess) {
                            void *base = nullptr;
                            size_t dstStride = 0;
                            if (xcmIOSurfacePlaneLayout(_iosurface, _iosurfacePlane, _width, _height, _pixelFormat, &base, &dstStride) &&
                                dstStride >= (size_t)(region.origin.x + region.size.width) * bpp) {
                                std::lock_guard<std::mutex> copy(xcmIOSurfaceCopyLock(_iosurface));
                                const uint8_t *src = (const uint8_t *)pixelBytes;
                                uint8_t *dst = (uint8_t *)base + (size_t)region.origin.y * dstStride + (size_t)region.origin.x * bpp;
                                if (full2D && srcStride == dstStride) {
                                    memcpy(dst, src, dstStride * (size_t)region.size.height);
                                } else {
                                    for (NSUInteger y = 0; y < region.size.height; y++)
                                        memcpy(dst + y * dstStride, src + y * srcStride, rowBytes);
                                }
                                copiedDirect = true;
                            }
                            IOSurfaceUnlock(_iosurface, 0, nullptr);
                            if (copiedDirect) {
                                newSeed = IOSurfaceGetSeed(_iosurface);
                                root->_iosurfaceSeed = newSeed;
                                root->_iosurfaceSyncedIn = YES;
                            }
                        }
                    }
                }
            }
            if (copiedDirect && root != self) {
                @synchronized(self) {
                    _iosurfaceSeed = newSeed;
                    _iosurfaceSyncedIn = YES;
                }
            }
            if (!copiedDirect) [self syncToIOSurface];
        }
    }
}
- (void)replaceRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level
            withBytes:(const void *)pixelBytes bytesPerRow:(NSUInteger)bytesPerRow {
    [self replaceRegion:region mipmapLevel:level slice:0 withBytes:pixelBytes bytesPerRow:bytesPerRow bytesPerImage:0];
}
- (void)getBytes:(void *)pixelBytes bytesPerRow:(NSUInteger)bytesPerRow bytesPerImage:(NSUInteger)bytesPerImage
      fromRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice {
    if (_handle) {
        if (_iosurface && level == 0 && slice == 0) [self syncFromIOSurfaceIfNeeded];
        xm2v_texture_get_bytes(_handle, pixelBytes, bytesPerRow, bytesPerImage,
            region.origin.x, region.origin.y, region.origin.z,
            region.size.width, region.size.height, region.size.depth,
            level, slice);
    }
}
- (void)getBytes:(void *)pixelBytes bytesPerRow:(NSUInteger)bytesPerRow
      fromRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level {
    [self getBytes:pixelBytes bytesPerRow:bytesPerRow bytesPerImage:0 fromRegion:region mipmapLevel:level slice:0];
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat
                                    textureType:(MTLTextureType)textureType
                                         levels:(NSRange)levelRange
                                         slices:(NSRange)sliceRange {
    return [self xcmViewWithPixelFormat:pixelFormat textureType:textureType levels:levelRange slices:sliceRange swizzle:nullptr];
}
// A view without a swizzle of its own (nullptr) reads through this texture's
- (id<MTLTexture>)xcmViewWithPixelFormat:(MTLPixelFormat)pixelFormat
                             textureType:(MTLTextureType)textureType
                                  levels:(NSRange)levelRange
                                  slices:(NSRange)sliceRange
                                 swizzle:(const MTLTextureSwizzleChannels *)swizzle {
    if (!_handle) return nil;
    Xm2vTexture *vh = swizzle
        ? xm2v_texture_new_view_with_swizzle(_handle, (uint64_t)pixelFormat, (uint64_t)textureType,
                                             levelRange.location, levelRange.length,
                                             sliceRange.location, sliceRange.length, xcmSwizzleWord(*swizzle))
        : xm2v_texture_new_view(_handle, (uint64_t)pixelFormat, (uint64_t)textureType,
                                levelRange.location, levelRange.length,
                                sliceRange.location, sliceRange.length);
    if (!vh) return nil;
    MTLTextureDescriptor *desc = [[MTLTextureDescriptor alloc] init];
    desc.textureType = textureType;
    desc.pixelFormat = pixelFormat;
    desc.width = MAX(1ul, _width >> levelRange.location);
    desc.height = MAX(1ul, _height >> levelRange.location);
    desc.depth = MAX(1ul, _depth >> levelRange.location);
    desc.mipmapLevelCount = levelRange.length;
    desc.sampleCount = _sampleCount;
    // arrayLength counts cubes for a cube type, and a cube is six of the slices
    bool cubes = textureType == MTLTextureTypeCube || textureType == MTLTextureTypeCubeArray;
    desc.arrayLength = cubes ? MAX(1ul, sliceRange.length / 6) : sliceRange.length;
    desc.usage = _usage;
    desc.swizzle = swizzle ? *swizzle : _swizzle;
    desc.resourceOptions = _options;
    XcmTexture *view = [[XcmTexture alloc] initWithHandle:vh device:_device descriptor:desc];
    if (view) {   // as Metal's view, it keeps the texture it was made from
        view->_parent = self;
        view->_parentLevel = levelRange.location;
        view->_parentSlice = sliceRange.location;
    }
    if (view && _iosurface && levelRange.location == 0 && sliceRange.location == 0) {
        CFRetain(_iosurface);
        view->_iosurface = _iosurface;
        view->_iosurfacePlane = _iosurfacePlane;
        view->_iosurfaceSeed = _iosurfaceSeed;
        view->_iosurfaceSyncedIn = _iosurfaceSyncedIn;
        view->_iosurfaceIsYCbCrBacking = _iosurfaceIsYCbCrBacking;
        if (_iosurfaceIsLinearBufferBacked && xcmPixelFormatBpp(pixelFormat) == xcmPixelFormatBpp(_pixelFormat)) {
            view->_iosurfaceIsLinearBufferBacked = YES;
        }
        view->_isGLDrawableSurface = _isGLDrawableSurface;
        view->_glDrawableComposited = _glDrawableComposited;
        view->_glDrawableCheckedNs = _glDrawableCheckedNs;
    }
    if (view && _buffer && levelRange.location == 0 && sliceRange.location == 0) {
        view->_buffer = _buffer;
        view->_bufferOffset = _bufferOffset;
        view->_bufferBytesPerRow = _bufferBytesPerRow;
    }
    return (id<MTLTexture>)view;
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat {
    bool cubes = _textureType == MTLTextureTypeCube || _textureType == MTLTextureTypeCubeArray;   // six slices each
    return [self newTextureViewWithPixelFormat:pixelFormat textureType:_textureType
                                        levels:NSMakeRange(0, _mipLevels)
                                        slices:NSMakeRange(0, cubes ? _arrayLength * 6 : _arrayLength)];
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat
                                    textureType:(MTLTextureType)textureType
                                         levels:(NSRange)levelRange
                                         slices:(NSRange)sliceRange
                                        swizzle:(MTLTextureSwizzleChannels)swizzle {
    return [self xcmViewWithPixelFormat:pixelFormat textureType:textureType levels:levelRange slices:sliceRange swizzle:&swizzle];
}
- (id<MTLTexture>)newTextureViewWithDescriptor:(id<XcmTextureViewDescriptor>)d {   // macOS 26's form of the same call
    if (!d) return nil;
    return [self newTextureViewWithPixelFormat:d.pixelFormat textureType:d.textureType levels:d.levelRange slices:d.sliceRange
                                       swizzle:d.swizzle];
}
- (id<MTLHeap>)heap { return nil; }
- (NSUInteger)heapOffset { return 0; }
- (BOOL)isAliasable { return NO; }
- (MTLTextureSwizzleChannels)swizzle { return _swizzle; }
- (uint32_t)swizzleKey {
    MTLTextureSwizzleChannels s = [self swizzle];
    return ((uint32_t)s.red & 0xffu) | (((uint32_t)s.green & 0xffu) << 8) |
           (((uint32_t)s.blue & 0xffu) << 16) | (((uint32_t)s.alpha & 0xffu) << 24);
}
// AppleMetalOpenGLRenderer's gldGenerateTexMipmaps aborts in the CPU path when an MTLTexture exists;
// returning NO routes mipmap generation through [MTLBlitCommandEncoder generateMipmapsForTexture:].
- (BOOL)canGenerateMipmapLevels { return NO; }
- (void)generateMipmapLevel:(NSUInteger)level slice:(NSUInteger)slice { (void)level; (void)slice; }
- (MTLResourceID)gpuResourceID {
    MTLResourceID rid = { _handle ? xm2v_texture_gpu_resource_id(_handle) : 0 };
    return rid;
}
@end

static void xcmFillTextureDesc(MTLTextureDescriptor *desc, Xm2vTextureDesc &td) {
    td = {};
    td.texture_type = (uint64_t)desc.textureType;
    td.pixel_format = (uint64_t)desc.pixelFormat;
    td.width = desc.width;
    td.height = desc.height;
    td.depth = desc.depth;
    td.mipmap_level_count = desc.mipmapLevelCount;
    td.sample_count = desc.sampleCount;
    td.array_length = desc.arrayLength;
    td.resource_options = (uint64_t)desc.resourceOptions;
    td.usage = (uint64_t)desc.usage;
    td.swizzle = xcmSwizzleWord(desc.swizzle);
}

@implementation XcmBuffer (LinearTextures)
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc offset:(NSUInteger)offset bytesPerRow:(NSUInteger)bytesPerRow {
    if (!_handle || !desc) return nil;
    [self syncFromFallbackHostMemory];
    Xm2vTextureDesc td;
    xcmFillTextureDesc(desc, td);
    Xm2vTexture *t = xm2v_buffer_new_texture(_handle, &td, offset, bytesPerRow);
    if (!t) {
        const char *err = xm2v_last_error();
        os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: buffer newTexture failed (fmt=%lu %lux%lu off=%lu bpr=%lu len=%llu): %{public}s",
                     (unsigned long)desc.pixelFormat, (unsigned long)desc.width, (unsigned long)desc.height,
                     (unsigned long)offset, (unsigned long)bytesPerRow, (unsigned long long)_length, err ?: "?");
        return nil;
    }
    XcmTexture *tex = [[XcmTexture alloc] initWithHandle:t device:_device descriptor:desc];
    if (tex) {
        tex->_buffer = self;
        tex->_bufferOffset = offset;
        tex->_bufferBytesPerRow = bytesPerRow;
    }
    return (id<MTLTexture>)tex;
}
- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)desc offset:(NSUInteger)offset bytesPerRow:(NSUInteger)bytesPerRow bytesPerImage:(NSUInteger)bytesPerImage {
    if (!_handle || !desc) return nil;
    [self syncFromFallbackHostMemory];
    Xm2vTextureDesc td;
    xcmFillTextureDesc(desc, td);
    Xm2vTexture *t = xm2v_buffer_new_linear_texture(_handle, &td, offset, bytesPerRow, bytesPerImage);
    if (!t) {
        const char *err = xm2v_last_error();
        os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: buffer newLinearTexture failed (fmt=%lu %lux%lu off=%lu bpr=%lu bpi=%lu len=%llu): %{public}s",
                     (unsigned long)desc.pixelFormat, (unsigned long)desc.width, (unsigned long)desc.height,
                     (unsigned long)offset, (unsigned long)bytesPerRow, (unsigned long)bytesPerImage,
                     (unsigned long long)_length, err ?: "?");
        return nil;
    }
    XcmTexture *tex = [[XcmTexture alloc] initWithHandle:t device:_device descriptor:desc];
    if (tex) {
        tex->_buffer = self;
        tex->_bufferOffset = offset;
        tex->_bufferBytesPerRow = bytesPerRow;
    }
    return (id<MTLTexture>)tex;
}
@end

/* ======================== Function & Library ======================== */

@class XcmLibrary;

@interface XcmArgumentEncoder : XcmObject {
@public
    Xm2vArgumentEncoder *_handle;
    id _device;
    id _argumentBuffer;
}
- (instancetype)initWithHandle:(Xm2vArgumentEncoder *)h device:(id)dev;
@end

struct XcmGLArgInfo {
    std::string name;
    MTLArgumentType type = MTLArgumentTypeBuffer;
    NSUInteger index = 0;
    NSUInteger bufferSize = 0;
    MTLTextureType textureType = MTLTextureType2D;
    MTLDataType textureDataType = MTLDataTypeFloat;
    BOOL isDepthTexture = NO;
};

@interface XcmFunction : XcmObject {
@public
    Xm2vFunction *_handle;
    id _device;
    XcmLibrary *_library;
    NSString *_name;
    NSString *_sourceName;
    MTLFunctionType _functionType;
    MTLFunctionConstantValues *_constantValues;
    std::vector<XcmGLArgInfo> _glArgs;
    NSData *_glPluginData;
}
- (instancetype)initWithHandle:(Xm2vFunction *)h device:(id)dev library:(XcmLibrary *)lib name:(NSString *)name type:(MTLFunctionType)type;
- (id)newFunctionWithPluginData:(NSData *)pluginData bitcodeType:(NSInteger)bitcodeType NS_RETURNS_RETAINED;
@end

@implementation XcmFunction
- (instancetype)initWithHandle:(Xm2vFunction *)h device:(id)dev library:(XcmLibrary *)lib name:(NSString *)name type:(MTLFunctionType)type {
    if ((self = [super init])) {
        _handle = h;
        _device = dev;
        _library = lib;
        _name = [name copy];
        _sourceName = [name copy];
        _functionType = h ? (MTLFunctionType)xm2v_function_type(h) : type;
    }
    return self;
}
- (id)newFunctionWithPluginData:(NSData *)pluginData bitcodeType:(NSInteger)bitcodeType {
    (void)bitcodeType;
    _glPluginData = [pluginData copy];
    return self;
}
- (void)dealloc {
    if (_handle) { xm2v_function_release(_handle); _handle = nullptr; }
}
- (id<MTLDevice>)device { return _device; }
- (NSString *)name { return _name; }
- (MTLFunctionType)functionType { return _functionType; }
- (NSArray *)vertexAttributes { return @[]; }
- (NSArray *)stageInputAttributes { return @[]; }
- (NSDictionary *)functionConstantsDictionary { return @{}; }
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex {
    if (!_handle) return nil;
    Xm2vArgumentEncoder *enc = xm2v_function_new_argument_encoder(_handle, (uint32_t)bufferIndex);
    if (!enc) {
        if (xcmTraceOn()) fprintf(stderr, "XCM newArgumentEncoderWithBufferIndex:%lu (%s) FAILED: %s\n",
                                  (unsigned long)bufferIndex, _name.UTF8String ?: "?", xm2v_last_error());
        return nil;
    }
    return (id<MTLArgumentEncoder>)[[XcmArgumentEncoder alloc] initWithHandle:enc device:_device];
}
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex
                                                 reflection:(MTLAutoreleasedArgument *)reflection {
    if (reflection) *reflection = nil;
    return [self newArgumentEncoderWithBufferIndex:bufferIndex];
}
@end

@interface XcmLibrary : XcmObject {
@public
    Xm2vLibrary *_handle;
    id _device;
    NSData *_metallibData;
}
- (instancetype)initWithHandle:(Xm2vLibrary *)h device:(id)dev data:(NSData *)data;
@end

static bool xcmForEachMetallibEntry(NSData *data, const std::function<bool(const std::string &, int)> &visit) {
    if (!data || data.length < 88) return false;
    const uint8_t *file = (const uint8_t *)data.bytes;
    size_t length = data.length;
    if (memcmp(file, "MTLB", 4) != 0) return false;
    uint64_t listAt = 0;
    memcpy(&listAt, file + 24, 8);
    if (listAt > length - 4) return false;
    uint32_t count = 0;
    memcpy(&count, file + listAt, 4);
    size_t at = listAt + 4;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t size = 0;
        if (at > length - 4) return false;
        memcpy(&size, file + at, 4);
        if (size < 8 || size > length - at) return false;
        size_t end = at + size;
        std::string entry;
        int type = -1;
        for (size_t t = at + 4; t + 4 <= end && memcmp(file + t, "ENDT", 4) != 0;) {
            if (t + 6 > end) return false;
            uint16_t n = 0;
            memcpy(&n, file + t + 4, 2);
            const uint8_t *v = file + t + 6;
            if (n > end - (t + 6)) return false;
            if (!memcmp(file + t, "NAME", 4)) entry.assign((const char *)v, strnlen((const char *)v, n));
            else if (!memcmp(file + t, "TYPE", 4) && n >= 1) type = v[0];
            t += 6 + n;
        }
        if (!visit(entry, type)) return true;
        at = end;
    }
    return true;
}

static NSData *xcmExtractFunctionBitcode(XcmFunction *fn) {
    if (!fn || !fn->_library || !fn->_library->_metallibData) return nil;
    NSData *data = fn->_library->_metallibData;
    const uint8_t *file = (const uint8_t *)data.bytes;
    size_t length = data.length;
    const char *wanted = (fn->_sourceName ?: fn->_name).UTF8String;
    if (!file || !wanted || length < 88 || memcmp(file, "MTLB", 4) != 0) return nil;
    uint64_t listAt = 0, bitcodeAt = 0, bitcodeSize = 0;
    memcpy(&listAt, file + 24, 8);
    memcpy(&bitcodeAt, file + 72, 8);
    memcpy(&bitcodeSize, file + 80, 8);
    if (listAt > length - 4 || bitcodeAt > length || bitcodeSize > length - bitcodeAt) return nil;
    uint32_t count = 0;
    memcpy(&count, file + listAt, 4);
    size_t at = listAt + 4;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t size = 0;
        if (at > length - 4) return nil;
        memcpy(&size, file + at, 4);
        if (size < 8 || size > length - at) return nil;
        size_t end = at + size;
        std::string name;
        uint64_t bytes = 0, offset = 0;
        bool sized = false, placed = false;
        for (size_t t = at + 4; t + 4 <= end && memcmp(file + t, "ENDT", 4) != 0;) {
            if (t + 6 > end) return nil;
            uint16_t n = 0;
            memcpy(&n, file + t + 4, 2);
            const uint8_t *v = file + t + 6;
            if (n > end - (t + 6)) return nil;
            if (!memcmp(file + t, "NAME", 4)) name.assign((const char *)v, strnlen((const char *)v, n));
            else if (!memcmp(file + t, "MDSZ", 4) && n >= 8) { memcpy(&bytes, v, 8); sized = true; }
            else if (!memcmp(file + t, "OFFT", 4) && n >= 24) { memcpy(&offset, v + 16, 8); placed = true; }
            t += 6 + n;
        }
        if (name == wanted) {
            if (!sized || !placed || offset > bitcodeSize || bytes > bitcodeSize - offset) return nil;
            return [NSData dataWithBytes:file + bitcodeAt + offset length:(NSUInteger)bytes];
        }
        at = end;
    }
    return nil;
}

static XcmFunction *xcmLookupCIKernelFunction(XcmLibrary *lib, NSString *name) {
    if (!lib || !lib->_metallibData || !name || lib->_metallibData.length < 88) return nil;
    const uint8_t *file = (const uint8_t *)lib->_metallibData.bytes;
    if (file[10] != 1) return nil; // file_type 1 = CoreImage / dynamic kernel library
    const char *wanted = name.UTF8String;
    if (!wanted) return nil;
    XcmFunction *found = nil;
    xcmForEachMetallibEntry(lib->_metallibData, [&](const std::string &entry, int type) {
        if (entry != wanted) return true;
        if (type == 5) {
            found = [[XcmFunction alloc] initWithHandle:nullptr device:lib->_device library:lib name:name type:(MTLFunctionType)4];
        }
        return false;
    });
    return found;
}

@implementation XcmLibrary
- (instancetype)initWithHandle:(Xm2vLibrary *)h device:(id)dev data:(NSData *)data {
    if ((self = [super init])) {
        _handle = h;
        _device = dev;
        _metallibData = data;
    }
    return self;
}
- (void)dealloc {
    if (_handle) { xm2v_library_release(_handle); _handle = nullptr; }
}
- (id<MTLDevice>)device { return _device; }
- (MTLLibraryType)type { return MTLLibraryTypeExecutable; }
- (NSString *)installName { return nil; }
- (NSArray<NSString *> *)functionNames {
    NSMutableArray<NSString *> *arr = [NSMutableArray array];
    if (!_handle) return arr;
    size_t count = xm2v_library_function_count(_handle);
    char buf[512];
    for (size_t i = 0; i < count; i++) {
        size_t len = xm2v_library_function_name_at(_handle, i, buf, sizeof(buf));
        if (len > 0) [arr addObject:[NSString stringWithUTF8String:buf]];
    }
    return arr;
}
- (NSArray<NSString *> *)externFunctionNames {
    NSMutableArray<NSString *> *arr = [NSMutableArray array];
    if (_handle) {
        size_t count = xm2v_library_extern_function_count(_handle);
        char buf[512];
        for (size_t i = 0; i < count; i++) {
            size_t len = xm2v_library_extern_function_name_at(_handle, i, buf, sizeof(buf));
            if (len > 0) [arr addObject:[NSString stringWithUTF8String:buf]];
        }
    }
    if (arr.count == 0 && _metallibData) {
        xcmForEachMetallibEntry(_metallibData, [&](const std::string &entry, int type) {
            if (type == 5 && !entry.empty()) [arr addObject:@(entry.c_str())];
            return true;
        });
    }
    return arr;
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)functionName {
    if (!functionName) return nil;
    if (XcmFunction *ciFn = xcmLookupCIKernelFunction(self, functionName))
        return (id<MTLFunction>)ciFn;
    if (!_handle) return nil;
    Xm2vFunction *fn = xm2v_library_new_function(_handle, functionName.UTF8String);
    if (!fn) fn = xm2v_library_new_extern_function(_handle, functionName.UTF8String);
    if (!fn) return nil;
    return (id<MTLFunction>)[[XcmFunction alloc] initWithHandle:fn device:_device library:self name:functionName type:MTLFunctionTypeKernel];
}
static void xcmExtractConstants(MTLFunctionConstantValues *constantValues,
                                std::vector<Xm2vConstant> &constants,
                                std::deque<std::string> &nameStorage,
                                std::deque<std::vector<uint8_t>> &byteStorage) {
    if (!constantValues) return;
    MTLFunctionConstantValues *snap = [constantValues copy];
    NSArray *indexed = [snap respondsToSelector:@selector(newIndexedConstantArray)] ? [snap newIndexedConstantArray] : nil;
    NSArray *named = [snap respondsToSelector:@selector(newNamedConstantArray)] ? [snap newNamedConstantArray] : nil;
    for (int grp = 0; grp < 2; grp++) {
        for (id<XcmPrivateConstantValue> v in (grp ? named : indexed)) {
            uint64_t dt = v.dataType;
            uint64_t sz = xcmConstantBytes(dt);
            void *ptr = v.data;
            if (!sz || !ptr) continue;
            byteStorage.emplace_back((const uint8_t *)ptr, (const uint8_t *)ptr + (size_t)sz);
            Xm2vConstant c = {};
            c.data_type = dt;
            if (grp == 0) {
                c.index = (uint32_t)v.index;
                c.name = nullptr;
            } else {
                nameStorage.emplace_back(v.name.UTF8String ?: "");
                c.name = nameStorage.back().c_str();
            }
            c.bytes = byteStorage.back().data();
            c.length = (size_t)sz;
            constants.push_back(c);
        }
    }
}

- (id<MTLFunction>)newFunctionWithName:(NSString *)name
                        constantValues:(MTLFunctionConstantValues *)constantValues
                                 error:(NSError **)error {
    if (!name) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorFunctionNotFound, "Nil function name");
        return nil;
    }
    if (XcmFunction *ciFn = xcmLookupCIKernelFunction(self, name)) {
        if (error) *error = nil;
        return (id<MTLFunction>)ciFn;
    }
    if (!_handle) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorInternal, "Null library");
        return nil;
    }
    std::vector<Xm2vConstant> constants;
    std::deque<std::string> nameStorage;
    std::deque<std::vector<uint8_t>> byteStorage;
    xcmExtractConstants(constantValues, constants, nameStorage, byteStorage);
    Xm2vFunction *fn = constants.empty()
        ? xm2v_library_new_function(_handle, name.UTF8String)
        : xm2v_library_new_function_specialized(_handle, name.UTF8String, constants.data(), (uint32_t)constants.size());
    if (!fn) fn = xm2v_library_new_extern_function(_handle, name.UTF8String);
    if (!fn) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorFunctionNotFound, "Function not found");
        return nil;
    }
    if (error) *error = nil;
    XcmFunction *out = [[XcmFunction alloc] initWithHandle:fn device:_device library:self name:name type:MTLFunctionTypeKernel];
    if (constantValues) out->_constantValues = [constantValues copy];
    return (id<MTLFunction>)out;
}
- (void)newFunctionWithName:(NSString *)name
             constantValues:(MTLFunctionConstantValues *)constantValues
          completionHandler:(void (^)(id<MTLFunction>, NSError *))completionHandler {
    NSError *err = nil;
    id<MTLFunction> fn = [self newFunctionWithName:name constantValues:constantValues error:&err];
    if (completionHandler) completionHandler(fn, err);
}
- (id<MTLFunction>)newFunctionWithDescriptor:(MTLFunctionDescriptor *)d error:(NSError **)error {
    if (!d || !d.name) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorFunctionNotFound, "Missing function name");
        return nil;
    }
    if (XcmFunction *ciFn = xcmLookupCIKernelFunction(self, d.name)) {
        if (d.specializedName) ciFn->_name = [d.specializedName copy];
        if (error) *error = nil;
        return (id<MTLFunction>)ciFn;
    }
    if (!_handle) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorInternal, "Null library");
        return nil;
    }
    std::vector<Xm2vConstant> constants;
    std::deque<std::string> nameStorage;
    std::deque<std::vector<uint8_t>> byteStorage;
    xcmExtractConstants(d.constantValues, constants, nameStorage, byteStorage);
    Xm2vFunction *fn = xm2v_library_new_function_with_descriptor(
        _handle,
        d.name.UTF8String,
        d.specializedName ? d.specializedName.UTF8String : nullptr,
        constants.empty() ? nullptr : constants.data(),
        (uint32_t)constants.size(),
        (uint64_t)d.options);
    if (!fn) fn = xm2v_library_new_extern_function(_handle, d.name.UTF8String);
    if (!fn) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorFunctionNotFound, "Function not found");
        return nil;
    }
    if (error) *error = nil;
    XcmFunction *out = [[XcmFunction alloc] initWithHandle:fn device:_device library:self name:d.name type:MTLFunctionTypeKernel];
    if (d.specializedName) out->_name = [d.specializedName copy];
    if (d.constantValues) out->_constantValues = [d.constantValues copy];
    return (id<MTLFunction>)out;
}
- (void)newFunctionWithDescriptor:(MTLFunctionDescriptor *)d
                completionHandler:(void (^)(id<MTLFunction>, NSError *))completionHandler {
    NSError *err = nil;
    id<MTLFunction> fn = [self newFunctionWithDescriptor:d error:&err];
    if (completionHandler) completionHandler(fn, err);
}
@end

/* ======================== Pipelines & States ======================== */

@interface XcmComputePipeline : XcmObject {
@public
    Xm2vComputePipeline *_handle;
    id _device;
}
- (instancetype)initWithHandle:(Xm2vComputePipeline *)h device:(id)dev;
@end

@implementation XcmComputePipeline
- (instancetype)initWithHandle:(Xm2vComputePipeline *)h device:(id)dev {
    if ((self = [super init])) { _handle = h; _device = dev; }
    return self;
}
- (void)dealloc { if (_handle) { xm2v_compute_pipeline_release(_handle); _handle = nullptr; } }
- (id<MTLDevice>)device { return _device; }
- (NSUInteger)maxTotalThreadsPerThreadgroup { return _handle ? (NSUInteger)xm2v_compute_pipeline_max_threads(_handle) : 64; }
- (NSUInteger)threadExecutionWidth { return _handle ? (NSUInteger)xm2v_compute_pipeline_thread_width(_handle) : 4; }
- (NSUInteger)staticThreadgroupMemoryLength { return _handle ? (NSUInteger)xm2v_compute_pipeline_static_tg_mem(_handle) : 0; }
- (BOOL)supportIndirectCommandBuffers { return NO; }
@end

@interface XcmRenderPipeline : XcmObject {
@public
    Xm2vRenderPipeline *_handle;
    id _device;
    NSString *_vName;
    NSString *_fName;
    BOOL _blendEnabled;
    uint64_t _writeMask;
}
- (instancetype)initWithHandle:(Xm2vRenderPipeline *)h device:(id)dev;
@end

@implementation XcmRenderPipeline
- (instancetype)initWithHandle:(Xm2vRenderPipeline *)h device:(id)dev {
    if ((self = [super init])) { _handle = h; _device = dev; }
    return self;
}
- (void)dealloc { if (_handle) { xm2v_render_pipeline_release(_handle); _handle = nullptr; } }
- (id<MTLDevice>)device { return _device; }
- (BOOL)supportIndirectCommandBuffers { return NO; }
@end

@interface XcmSampler : XcmObject {
@public
    Xm2vSampler *_handle;
    id _device;
}
- (instancetype)initWithHandle:(Xm2vSampler *)h device:(id)dev;
@end
@implementation XcmSampler
- (instancetype)initWithHandle:(Xm2vSampler *)h device:(id)dev {
    if ((self = [super init])) { _handle = h; _device = dev; }
    return self;
}
- (void)dealloc { if (_handle) { xm2v_sampler_release(_handle); _handle = nullptr; } }
- (id<MTLDevice>)device { return _device; }
- (MTLResourceID)gpuResourceID {
    MTLResourceID rid = { _handle ? xm2v_sampler_gpu_resource_id(_handle) : 0 };
    return rid;
}
@end

@implementation XcmArgumentEncoder
- (instancetype)initWithHandle:(Xm2vArgumentEncoder *)h device:(id)dev {
    if ((self = [super init])) { _handle = h; _device = dev; }
    return self;
}
- (void)dealloc {
    if (_handle) { xm2v_argument_encoder_release(_handle); _handle = nullptr; }
}
- (id<MTLDevice>)device { return _device; }
- (NSUInteger)encodedLength { return _handle ? (NSUInteger)xm2v_argument_encoder_encoded_length(_handle) : 0; }
- (NSUInteger)alignment { return _handle ? (NSUInteger)xm2v_argument_encoder_alignment(_handle) : 1; }
- (void)setArgumentBuffer:(id<MTLBuffer>)argumentBuffer offset:(NSUInteger)offset {
    if (!_handle) return;
    _argumentBuffer = argumentBuffer;
    Xm2vBuffer *bh = (argumentBuffer && [argumentBuffer isKindOfClass:[XcmBuffer class]])
        ? ((XcmBuffer *)argumentBuffer)->_handle : nullptr;
    if (!xm2v_argument_encoder_set_argument_buffer(_handle, bh, offset) && xcmTraceOn())
        fprintf(stderr, "XCM argEnc setArgumentBuffer:offset:%lu FAILED: %s\n", (unsigned long)offset, xm2v_last_error());
}
- (void)setArgumentBuffer:(id<MTLBuffer>)argumentBuffer startOffset:(NSUInteger)startOffset arrayElement:(NSUInteger)arrayElement {
    if (!_handle) return;
    _argumentBuffer = argumentBuffer;
    Xm2vBuffer *bh = (argumentBuffer && [argumentBuffer isKindOfClass:[XcmBuffer class]])
        ? ((XcmBuffer *)argumentBuffer)->_handle : nullptr;
    if (!xm2v_argument_encoder_set_argument_buffer_array_element(_handle, bh, startOffset, arrayElement) && xcmTraceOn())
        fprintf(stderr, "XCM argEnc setArgumentBuffer:startOffset:%lu:arrayElement:%lu FAILED: %s\n",
                (unsigned long)startOffset, (unsigned long)arrayElement, xm2v_last_error());
}
- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vBuffer *bh = (buffer && [buffer isKindOfClass:[XcmBuffer class]]) ? ((XcmBuffer *)buffer)->_handle : nullptr;
    xm2v_argument_encoder_set_buffer(_handle, bh, offset, (uint32_t)index);
}
- (void)setBuffers:(const id<MTLBuffer> *)buffers offsets:(const NSUInteger *)offsets withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++)
        [self setBuffer:buffers[i] offset:offsets[i] atIndex:range.location + i];
}
- (void)setTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vTexture *th = nullptr;
    if (texture && [texture isKindOfClass:[XcmTexture class]]) {
        XcmTexture *xt = (XcmTexture *)texture;
        [xt syncFromIOSurfaceIfNeeded];
        th = xt->_handle;
    }
    xm2v_argument_encoder_set_texture(_handle, th, (uint32_t)index);
}
- (void)setTextures:(const id<MTLTexture> *)textures withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++)
        [self setTexture:textures[i] atIndex:range.location + i];
}
- (void)setSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vSampler *sh = (sampler && [sampler isKindOfClass:[XcmSampler class]]) ? ((XcmSampler *)sampler)->_handle : nullptr;
    xm2v_argument_encoder_set_sampler(_handle, sh, (uint32_t)index);
}
- (void)setSamplerStates:(const id<MTLSamplerState> *)samplers withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++)
        [self setSamplerState:samplers[i] atIndex:range.location + i];
}
- (void)setComputePipelineState:(id<MTLComputePipelineState>)pipeline atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vComputePipeline *ph = (pipeline && [pipeline isKindOfClass:[XcmComputePipeline class]]) ? ((XcmComputePipeline *)pipeline)->_handle : nullptr;
    xm2v_argument_encoder_set_compute_pipeline(_handle, ph, (uint32_t)index);
}
- (void)setComputePipelineStates:(const id<MTLComputePipelineState> *)pipelines withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++)
        [self setComputePipelineState:pipelines[i] atIndex:range.location + i];
}
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)pipeline atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vRenderPipeline *ph = (pipeline && [pipeline isKindOfClass:[XcmRenderPipeline class]]) ? ((XcmRenderPipeline *)pipeline)->_handle : nullptr;
    xm2v_argument_encoder_set_render_pipeline(_handle, ph, (uint32_t)index);
}
- (void)setRenderPipelineStates:(const id<MTLRenderPipelineState> *)pipelines withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++)
        [self setRenderPipelineState:pipelines[i] atIndex:range.location + i];
}
- (void *)constantDataAtIndex:(NSUInteger)index {
    return _handle ? xm2v_argument_encoder_constant_data(_handle, (uint32_t)index) : nullptr;
}
- (id<MTLArgumentEncoder>)newArgumentEncoderForBufferAtIndex:(NSUInteger)index {
    if (!_handle) return nil;
    Xm2vArgumentEncoder *nested = xm2v_argument_encoder_new_nested(_handle, (uint32_t)index);
    return nested ? (id<MTLArgumentEncoder>)[[XcmArgumentEncoder alloc] initWithHandle:nested device:_device] : nil;
}
@end

@interface XcmDepthStencil : XcmObject {
@public
    Xm2vDepthStencil *_handle;
    id _device;
    BOOL _readsDepth;
    BOOL _writesDepth;
    BOOL _readsStencil;
    BOOL _writesStencil;
}
- (instancetype)initWithHandle:(Xm2vDepthStencil *)h device:(id)dev;
@end
@implementation XcmDepthStencil
- (instancetype)initWithHandle:(Xm2vDepthStencil *)h device:(id)dev {
    if ((self = [super init])) { _handle = h; _device = dev; }
    return self;
}
- (void)dealloc { if (_handle) { xm2v_depth_stencil_release(_handle); _handle = nullptr; } }
- (id<MTLDevice>)device { return _device; }
- (BOOL)readsDepth { return _readsDepth; }
- (BOOL)writesDepth { return _writesDepth; }
- (BOOL)readsStencil { return _readsStencil; }
- (BOOL)writesStencil { return _writesStencil; }
@end

@interface XcmEvent : XcmObject {
@public
    Xm2vEvent *_handle;
    id _device;
}
- (instancetype)initWithHandle:(Xm2vEvent *)h device:(id)dev;
@end
@implementation XcmEvent
- (instancetype)initWithHandle:(Xm2vEvent *)h device:(id)dev {
    if ((self = [super init])) { _handle = h; _device = dev; }
    return self;
}
- (void)dealloc { if (_handle) { xm2v_event_release(_handle); _handle = nullptr; } }
- (id<MTLDevice>)device { return _device; }
@end

@interface XcmSharedEventHandle : NSObject {
@public
    Xm2vSharedEventHandle *_handle;
    NSString *_label;
}
- (instancetype)initWithHandle:(Xm2vSharedEventHandle *)h label:(NSString *)label;
@end

@implementation XcmSharedEventHandle
- (instancetype)initWithHandle:(Xm2vSharedEventHandle *)h label:(NSString *)label {
    if ((self = [super init])) { _handle = h; _label = [label copy]; }
    return self;
}
- (void)dealloc { if (_handle) { xm2v_shared_event_handle_release(_handle); _handle = nullptr; } }
- (NSString *)label { return _label; }
@end

@interface XcmSharedEvent : XcmObject {
@public
    Xm2vSharedEvent *_handle;
}
- (instancetype)initWithHandle:(Xm2vSharedEvent *)h;
@end

static void xcmSharedEventNotified(void *context, uint64_t value) {
    NSArray *job = (__bridge_transfer NSArray *)context;
    id<MTLSharedEvent> event = job[0];
    dispatch_queue_t queue = job[1];
    MTLSharedEventNotificationBlock block = job[2];
    dispatch_async(queue, ^{ block(event, value); });
}

@implementation XcmSharedEvent
- (instancetype)initWithHandle:(Xm2vSharedEvent *)h {
    if ((self = [super init])) { _handle = h; }
    return self;
}
- (void)dealloc { if (_handle) { xm2v_shared_event_release(_handle); _handle = nullptr; } }
- (id<MTLDevice>)device { return nil; }
- (uint64_t)signaledValue { return _handle ? xm2v_shared_event_signaled_value(_handle) : 0; }
- (void)setSignaledValue:(uint64_t)value {
    if (_handle) xm2v_shared_event_set_signaled_value(_handle, value);
}
- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)milliseconds {
    return _handle ? (xm2v_shared_event_wait_until(_handle, value, milliseconds) ? YES : NO) : NO;
}
- (void)notifyListener:(MTLSharedEventListener *)listener atValue:(uint64_t)value block:(MTLSharedEventNotificationBlock)block {
    if (!_handle || !block) return;
    dispatch_queue_t queue = listener.dispatchQueue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
    NSArray *job = @[self, queue, [block copy]];
    void *ctx = (__bridge_retained void *)job;
    if (!xm2v_shared_event_notify(_handle, value, xcmSharedEventNotified, ctx)) {
        (void)(__bridge_transfer NSArray *)ctx;
        os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: shared event notifyListener failed: %{public}s", xm2v_last_error() ?: "?");
    }
}
- (MTLSharedEventHandle *)newSharedEventHandle {
    if (!_handle) return nil;
    Xm2vSharedEventHandle *h = xm2v_shared_event_new_handle(_handle);
    return h ? (MTLSharedEventHandle *)[[XcmSharedEventHandle alloc] initWithHandle:h label:self.label] : nil;
}
@end

@interface XcmFence : XcmObject {
@public
    Xm2vFence *_handle;
    id _device;
}
- (instancetype)initWithHandle:(Xm2vFence *)h device:(id)dev;
@end
@implementation XcmFence
- (instancetype)initWithHandle:(Xm2vFence *)h device:(id)dev {
    if ((self = [super init])) { _handle = h; _device = dev; }
    return self;
}
- (void)dealloc { if (_handle) { xm2v_fence_release(_handle); _handle = nullptr; } }
- (id<MTLDevice>)device { return _device; }
@end

@interface XcmHeap : XcmObject {
@public
    id _device;
    NSUInteger _size;
    MTLStorageMode _storageMode;
    MTLCPUCacheMode _cpuCacheMode;
    MTLHazardTrackingMode _hazardTrackingMode;
    MTLHeapType _type;
    MTLPurgeableState _purgeable;
}
- (instancetype)initWithDevice:(id)dev descriptor:(MTLHeapDescriptor *)desc;
@end

@implementation XcmHeap
- (instancetype)initWithDevice:(id)dev descriptor:(MTLHeapDescriptor *)desc {
    if ((self = [super init])) {
        _device = dev;
        _size = desc.size;
        _storageMode = desc.storageMode;
        _cpuCacheMode = desc.cpuCacheMode;
        _hazardTrackingMode = desc.hazardTrackingMode;
        _type = desc.type;
        _purgeable = MTLPurgeableStateNonVolatile;
    }
    return self;
}
- (id<MTLDevice>)device { return _device; }
- (NSUInteger)size { return _size; }
- (NSUInteger)usedSize { return 0; }
- (NSUInteger)currentAllocatedSize { return _size; }
- (MTLStorageMode)storageMode { return _storageMode; }
- (MTLCPUCacheMode)cpuCacheMode { return _cpuCacheMode; }
- (MTLHazardTrackingMode)hazardTrackingMode { return _hazardTrackingMode; }
- (MTLResourceOptions)resourceOptions {
    return ((MTLResourceOptions)_storageMode << MTLResourceStorageModeShift) |
           ((MTLResourceOptions)_cpuCacheMode << MTLResourceCPUCacheModeShift) |
           ((MTLResourceOptions)_hazardTrackingMode << MTLResourceHazardTrackingModeShift);
}
- (MTLHeapType)type { return _type; }
- (NSUInteger)protectionOptions { return 0; }
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment { (void)alignment; return _size; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
    MTLPurgeableState prev = _purgeable;
    if (state != MTLPurgeableStateKeepCurrent) _purgeable = state;
    return prev;
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    return [_device newBufferWithLength:length options:options];
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(NSUInteger)offset {
    (void)offset;
    return [_device newBufferWithLength:length options:options];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc {
    return [_device newTextureWithDescriptor:desc];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc offset:(NSUInteger)offset {
    (void)offset;
    return [_device newTextureWithDescriptor:desc];
}
@end

/* ======================== Forward declaration for CommandBuffer ======================== */

@interface XcmStagedReadback : NSObject {
@public
    XcmTexture *_tex;
    XcmBuffer *_buf;
    int _slotIdx;
    size_t _bpr;
}
@end
@implementation XcmStagedReadback
@end

@interface XcmCommandBuffer : XcmObject {
@public
    Xm2vCommandBuffer *_handle;
    id _device;
    id _queue;
    NSMutableArray<MTLCommandBufferHandler> *_scheduledHandlers;
    NSMutableArray<MTLCommandBufferHandler> *_completedHandlers;
    NSMutableArray<XcmTexture *> *_dirtyIOSurfaceTextures;
    NSMutableArray<XcmTexture *> *_skippedGLDrawableTextures;
    NSMutableArray<XcmStagedReadback *> *_stagedReadbacks;
    NSMutableArray *_retainedResources;
    NSMutableArray<XcmBuffer *> *_fallbackBuffers;
    NSMutableArray<XcmBuffer *> *_gpuWrittenBuffers;
    dispatch_group_t _handlersGroup;
    dispatch_queue_t _handlerQ;   // its queue's
    dispatch_queue_t _flushQ;     // its queue's serial IOSurface flush queue
    dispatch_group_t _turnGroup;  // entered while its waiter is in that queue: its handlers have not had their turn
    BOOL _hasTurn;
    BOOL _schedFired;      // its scheduled handlers, which a waitUntilScheduled may run before that turn
    uint64_t _serial;      // its place among its queue's commits
    uint64_t _flushSerial; // monotonic global commit serial for cross-queue IOSurface flush ordering
    pthread_t _schedThread;
    dispatch_group_t _schedGroup;
    pthread_t _handlersThread;
    BOOL _committed;
    BOOL _handlersFired;
    BOOL _iosurfaceFlushed;
    std::atomic<bool> _iosurfaceFlushDone;
    BOOL _hasDirtySync;
    BOOL _syncCallerWillFlush;
    BOOL _retainedReleased;
    BOOL _displayOnly;   // every surface it draws is a framebuffer the display waits for by itself (-[XcmTexture displayFenced])
    NSUInteger _protectionOptions;
    BOOL _inLine, _wantsCommit;    // its place in its queue's line (XcmQueue), under the queue's lock
    dispatch_group_t _lineGroup;   // entered from its commit until the bridge has it
}
- (instancetype)initWithHandle:(Xm2vCommandBuffer *)h device:(id)dev queue:(id)q;
- (void)markDirtyIOSurfaceTexture:(XcmTexture *)tex;
- (void)markGPUWrittenBuffer:(XcmBuffer *)buf;
- (void)retainResource:(id)obj;
- (void)commitNow;
- (void)waitForSurfaces;
- (void)forceFlushAllSurfaces;
- (void)_fireScheduledOnce;
@end
static thread_local const void *tXcmHandlerLine;   // the XcmQueue (its _handlerQ) whose handler this thread is running, if any
@protocol XcmCommandLine   // XcmQueue
- (void)xcmEnqueue:(XcmCommandBuffer *)cb;
- (void)xcmCommit:(XcmCommandBuffer *)cb;
- (void)xcmScheduledLater:(XcmCommandBuffer *)cb;
- (void)xcmRunScheduledThrough:(XcmCommandBuffer *)cb;
@end
static bool xcmCommandBufferSubmitted(id cmdBuf) {
    if (![cmdBuf isKindOfClass:[XcmCommandBuffer class]]) return true;
    Xm2vCommandBuffer *h = ((XcmCommandBuffer *)cmdBuf)->_handle;
    return !h || xm2v_command_buffer_status(h) >= MTLCommandBufferStatusCommitted;
}

/* ======================== Encoders ======================== */

@interface XcmComputeEncoder : XcmObject {
@public
    Xm2vComputeEncoder *_handle;
    id _device;
    XcmCommandBuffer *_cmdBuf;
    NSMutableArray *_retained;
    id _boundBuffers[31];
}
- (instancetype)initWithHandle:(Xm2vComputeEncoder *)h device:(id)dev commandBuffer:(XcmCommandBuffer *)cb;
@end

@implementation XcmComputeEncoder
- (instancetype)initWithHandle:(Xm2vComputeEncoder *)h device:(id)dev commandBuffer:(XcmCommandBuffer *)cb {
    if ((self = [super init])) {
        _handle = h;
        _device = dev;
        _cmdBuf = cb;
        _retained = [NSMutableArray array];
    }
    return self;
}
- (void)dealloc {
    if (_handle) { xm2v_compute_encoder_end(_handle); _handle = nullptr; }
}
- (id<MTLDevice>)device { return _device; }
- (void)setComputePipelineState:(id<MTLComputePipelineState>)state {
    if (!_handle || !state || ![(id)state isKindOfClass:[XcmComputePipeline class]]) return;
    [_cmdBuf retainResource:state];
    xm2v_compute_encoder_set_pipeline(_handle, ((XcmComputePipeline *)state)->_handle);
}
- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (!_handle) return;
    if (index < 31) _boundBuffers[index] = buffer;
    Xm2vBuffer *bh = nullptr;
    if (buffer && [(id)buffer isKindOfClass:[XcmBuffer class]]) {
        [_cmdBuf retainResource:buffer];
        [_cmdBuf markGPUWrittenBuffer:(XcmBuffer *)buffer];
        bh = ((XcmBuffer *)buffer)->_handle;
    }
    xm2v_compute_encoder_set_buffer(_handle, bh, offset, (uint32_t)index);
}
- (void)setBuffers:(const id<MTLBuffer> *)buffers offsets:(const NSUInteger *)offsets withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++)
        [self setBuffer:buffers[i] offset:offsets[i] atIndex:range.location + i];
}
- (void)setBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (index < 31 && _boundBuffers[index])
        [self setBuffer:_boundBuffers[index] offset:offset atIndex:index];
}
- (void)setBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    if (_handle) xm2v_compute_encoder_set_bytes(_handle, bytes, length, (uint32_t)index);
}
- (void)setTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vTexture *th = nullptr;
    if (texture && [texture isKindOfClass:[XcmTexture class]]) {
        XcmTexture *xt = (XcmTexture *)texture;
        [_cmdBuf retainResource:xt];
        [xt syncFromIOSurfaceIfNeeded];
        if (xt->_iosurface && (xt->_usage & MTLTextureUsageShaderWrite))
            [_cmdBuf markDirtyIOSurfaceTexture:xt];
        th = xt->_handle;
    }
    xm2v_compute_encoder_set_texture(_handle, th, (uint32_t)index);
}
- (void)setTextures:(const id<MTLTexture> *)textures withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++)
        [self setTexture:textures[i] atIndex:range.location + i];
}
- (void)setSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vSampler *sh = nullptr;
    if (sampler && [(id)sampler isKindOfClass:[XcmSampler class]]) {
        [_cmdBuf retainResource:sampler];
        sh = ((XcmSampler *)sampler)->_handle;
    }
    xm2v_compute_encoder_set_sampler(_handle, sh, (uint32_t)index);
}
- (void)setSamplerStates:(const id<MTLSamplerState> *)samplers withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++)
        [self setSamplerState:samplers[i] atIndex:range.location + i];
}
- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index {
    if (_handle) xm2v_compute_encoder_set_threadgroup_memory_length(_handle, (uint32_t)length, (uint32_t)index);
}
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage {
    if (!_handle || !resource) return;
    [_cmdBuf retainResource:resource];
    if ([resource isKindOfClass:[XcmBuffer class]]) {
        if (usage & MTLResourceUsageWrite) [_cmdBuf markGPUWrittenBuffer:(XcmBuffer *)resource];
        xm2v_compute_encoder_use_buffer(_handle, ((XcmBuffer *)resource)->_handle, (uint64_t)usage);
    } else if ([resource isKindOfClass:[XcmTexture class]]) {
        XcmTexture *xt = (XcmTexture *)resource;
        if (usage & (MTLResourceUsageRead | MTLResourceUsageSample)) [xt syncFromIOSurfaceIfNeeded];
        if ((usage & MTLResourceUsageWrite) && xt->_iosurface) [_cmdBuf markDirtyIOSurfaceTexture:xt];
        xm2v_compute_encoder_use_texture(_handle, xt->_handle, (uint64_t)usage);
    }
}
- (void)useResources:(const id<MTLResource> *)resources count:(NSUInteger)count usage:(MTLResourceUsage)usage {
    for (NSUInteger i = 0; i < count; i++)
        [self useResource:resources[i] usage:usage];
}
- (void)useHeap:(id<MTLHeap>)heap { (void)heap; }
- (void)useHeaps:(const id<MTLHeap> *)heaps count:(NSUInteger)count { (void)heaps; (void)count; }
- (void)dispatchThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)indirectBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset
                         threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    if (!_handle || ![(id)indirectBuffer isKindOfClass:[XcmBuffer class]]) return;
    [_cmdBuf retainResource:indirectBuffer];
    if (!xm2v_compute_encoder_dispatch_threadgroups_indirect(_handle, ((XcmBuffer *)indirectBuffer)->_handle, indirectBufferOffset,
            threadsPerThreadgroup.width, threadsPerThreadgroup.height, threadsPerThreadgroup.depth))
        fprintf(stderr, "XCM dispatchThreadgroups(indirect) FAILED: %s\n", xm2v_last_error());
}
- (void)dispatchThreadgroups:(MTLSize)threadgroupsPerGrid threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    if (_handle) {
        xm2v_compute_encoder_dispatch_threadgroups(_handle,
            threadgroupsPerGrid.width, threadgroupsPerGrid.height, threadgroupsPerGrid.depth,
            threadsPerThreadgroup.width, threadsPerThreadgroup.height, threadsPerThreadgroup.depth);
    }
}
- (void)dispatchThreads:(MTLSize)threadsPerGrid threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    if (_handle) {
        xm2v_compute_encoder_dispatch_threads(_handle,
            threadsPerGrid.width, threadsPerGrid.height, threadsPerGrid.depth,
            threadsPerThreadgroup.width, threadsPerThreadgroup.height, threadsPerThreadgroup.depth);
    }
}
- (void)updateFence:(id<MTLFence>)fence {
    if (!_handle || !fence || ![(id)fence isKindOfClass:[XcmFence class]]) return;
    [_cmdBuf retainResource:fence];
    xm2v_compute_encoder_update_fence(_handle, ((XcmFence *)fence)->_handle);
}
- (void)waitForFence:(id<MTLFence>)fence {
    if (!_handle || !fence || ![(id)fence isKindOfClass:[XcmFence class]]) return;
    [_cmdBuf retainResource:fence];
    xm2v_compute_encoder_wait_fence(_handle, ((XcmFence *)fence)->_handle);
}
- (void)setSamplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMinClamp lodMaxClamp:(float)lodMaxClamp atIndex:(NSUInteger)index {
    (void)lodMinClamp; (void)lodMaxClamp;
    [self setSamplerState:sampler atIndex:index];
}
- (void)setStageInRegion:(MTLRegion)region { (void)region; }
- (void)setStageInRegionWithIndirectBuffer:(id<MTLBuffer>)indirectBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    (void)indirectBuffer; (void)indirectBufferOffset;
}
- (void)endEncoding {
    if (_handle) { xm2v_compute_encoder_end(_handle); _handle = nullptr; }
    [_retained removeAllObjects];
}
- (void)enableNullBufferBinds:(BOOL)enable { (void)enable; }
- (void)pushDebugGroup:(NSString *)string { (void)string; }
- (void)popDebugGroup {}
- (void)insertDebugSignpost:(NSString *)string { (void)string; }
@end

@interface XcmRenderEncoder : XcmObject {
@public
    Xm2vRenderEncoder *_handle;
    id _device;
    XcmCommandBuffer *_cmdBuf;
    NSMutableArray *_retained;
    NSMutableDictionary *_vbufs, *_fbufs;   // slot -> bound buffer (for set*BufferOffset:atIndex:)
    BOOL _hasPipeline;
    XcmRenderPipeline *_curPso;
    uint32_t _tVbufMask, _tFbufMask, _tFtexMask, _tFsampMask;
    NSUInteger _tFbytesLen;
    uint32_t _tFbytesSlot;
    uint8_t _tFbytesHead[16];
    BOOL _tHasVp, _tHasScissor;
    MTLViewport _tVp;
    MTLScissorRect _tScissor;
}
- (instancetype)initWithHandle:(Xm2vRenderEncoder *)h device:(id)dev commandBuffer:(XcmCommandBuffer *)cb;
@end

@implementation XcmRenderEncoder
- (instancetype)initWithHandle:(Xm2vRenderEncoder *)h device:(id)dev commandBuffer:(XcmCommandBuffer *)cb {
    if ((self = [super init])) { _handle = h; _device = dev; _cmdBuf = cb; _retained = [NSMutableArray array]; }
    return self;
}
- (void)dealloc { if (_handle) { xm2v_render_encoder_end(_handle); _handle = nullptr; } }
- (id<MTLDevice>)device { return _device; }
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)pipelineState {
    if (!_handle) return;
    if (!pipelineState || ![pipelineState isKindOfClass:[XcmRenderPipeline class]] || !((XcmRenderPipeline *)pipelineState)->_handle) {
        _hasPipeline = NO;
        _curPso = nil;
        return;
    }
    _hasPipeline = YES;
    _curPso = (XcmRenderPipeline *)pipelineState;
    [_cmdBuf retainResource:pipelineState];
    bool ok = xm2v_render_encoder_set_pipeline(_handle, _curPso->_handle);
    if (!ok) fprintf(stderr, "XCM setRenderPipelineState FAILED: %s\n", xm2v_last_error());
}
- (void)setDepthStencilState:(id<MTLDepthStencilState>)depthStencilState {
    if (!_handle) return;
    Xm2vDepthStencil *h = nullptr;
    if (depthStencilState && [(id)depthStencilState isKindOfClass:[XcmDepthStencil class]]) {
        [_cmdBuf retainResource:depthStencilState];
        h = ((XcmDepthStencil *)depthStencilState)->_handle;
    }
    if (xcmTraceOn()) fprintf(stderr, "XCM setDepthStencil(%p)\n", (void *)h);
    xm2v_render_encoder_set_depth_stencil(_handle, h);
}
- (void)setViewport:(MTLViewport)vp {
    if (xcmTraceOn()) { _tHasVp = YES; _tVp = vp; }
    if (_handle) xm2v_render_encoder_set_viewport(_handle, vp.originX, vp.originY, vp.width, vp.height, vp.znear, vp.zfar);
}
- (void)setScissorRect:(MTLScissorRect)r {
    if (xcmTraceOn()) { _tHasScissor = YES; _tScissor = r; }
    if (_handle) xm2v_render_encoder_set_scissor(_handle, r.x, r.y, r.width, r.height);
}
- (void)setCullMode:(MTLCullMode)cullMode {
    if (_handle) if (xcmTraceOn()) fprintf(stderr, "XCM setCullMode(%lu)\n", (unsigned long)cullMode);
    xm2v_render_encoder_set_cull_mode(_handle, (uint64_t)cullMode);
}
- (void)setFrontFacingWinding:(MTLWinding)winding {
    if (_handle) xm2v_render_encoder_set_front_facing_winding(_handle, (uint64_t)winding);
}
- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (!_handle) return;
    if (!_vbufs) _vbufs = [NSMutableDictionary dictionary];
    if (buffer) _vbufs[@(index)] = buffer; else [_vbufs removeObjectForKey:@(index)];
    Xm2vBuffer *bh = nullptr;
    if (buffer && [(id)buffer isKindOfClass:[XcmBuffer class]]) {
        [_cmdBuf retainResource:buffer];
        bh = ((XcmBuffer *)buffer)->_handle;
    }
    if (xcmTraceOn() && index < 32) { if (bh) _tVbufMask |= (1u << index); else _tVbufMask &= ~(1u << index); }
    xm2v_render_encoder_set_vertex_buffer(_handle, bh, offset, (uint32_t)index);
}
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    if (xcmTraceOn() && index < 32) _tVbufMask |= (1u << index);
    if (_handle) xm2v_render_encoder_set_vertex_bytes(_handle, bytes, length, (uint32_t)index);
}
- (void)setVertexTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vTexture *th = nullptr;
    if (texture && [texture isKindOfClass:[XcmTexture class]]) {
        [_cmdBuf retainResource:texture];
        [(XcmTexture *)texture syncFromIOSurfaceIfNeeded];
        th = ((XcmTexture *)texture)->_handle;
    }
    xm2v_render_encoder_set_vertex_texture(_handle, th, (uint32_t)index);
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vSampler *sh = nullptr;
    if (sampler && [(id)sampler isKindOfClass:[XcmSampler class]]) {
        [_cmdBuf retainResource:sampler];
        sh = ((XcmSampler *)sampler)->_handle;
    }
    xm2v_render_encoder_set_vertex_sampler(_handle, sh, (uint32_t)index);
}
- (void)setFragmentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (!_handle) return;
    if (!_fbufs) _fbufs = [NSMutableDictionary dictionary];
    if (buffer) _fbufs[@(index)] = buffer; else [_fbufs removeObjectForKey:@(index)];
    Xm2vBuffer *bh = nullptr;
    if (buffer && [(id)buffer isKindOfClass:[XcmBuffer class]]) {
        [_cmdBuf retainResource:buffer];
        bh = ((XcmBuffer *)buffer)->_handle;
    }
    if (xcmTraceOn() && index < 32) { if (bh) _tFbufMask |= (1u << index); else _tFbufMask &= ~(1u << index); }
    if (!xm2v_render_encoder_set_fragment_buffer(_handle, bh, offset, (uint32_t)index))
        fprintf(stderr, "XCM setFragmentBuffer(%lu) FAILED: %s\n", (unsigned long)index, xm2v_last_error());
}
- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    if (xcmTraceOn()) {
        if (index < 32) _tFbufMask |= (1u << index);
        _tFbytesSlot = (uint32_t)index;
        _tFbytesLen = length;
        memset(_tFbytesHead, 0, sizeof(_tFbytesHead));
        if (bytes && length) memcpy(_tFbytesHead, bytes, length < 16 ? length : 16);
    }
    if (_handle) xm2v_render_encoder_set_fragment_bytes(_handle, bytes, length, (uint32_t)index);
}
- (void)setFragmentTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vTexture *th = nullptr;
    if (texture && [texture isKindOfClass:[XcmTexture class]]) {
        [_cmdBuf retainResource:texture];
        [(XcmTexture *)texture syncFromIOSurfaceIfNeeded];
        th = ((XcmTexture *)texture)->_handle;
    }
    if (xcmTraceOn() && index < 32) { if (th) _tFtexMask |= (1u << index); else _tFtexMask &= ~(1u << index); }
    if (!xm2v_render_encoder_set_fragment_texture(_handle, th, (uint32_t)index))
        fprintf(stderr, "XCM setFragmentTexture(%lu) FAILED: %s\n", (unsigned long)index, xm2v_last_error());
}
- (void)setFragmentTextures:(const id<MTLTexture> *)textures withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++)
        [self setFragmentTexture:textures[i] atIndex:range.location + i];
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vSampler *sh = nullptr;
    if (sampler && [(id)sampler isKindOfClass:[XcmSampler class]]) {
        [_cmdBuf retainResource:sampler];
        sh = ((XcmSampler *)sampler)->_handle;
    }
    if (xcmTraceOn() && index < 32) { if (sh) _tFsampMask |= (1u << index); else _tFsampMask &= ~(1u << index); }
    xm2v_render_encoder_set_fragment_sampler(_handle, sh, (uint32_t)index);
}
- (void)setFragmentSamplerStates:(const id<MTLSamplerState> *)samplers withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++)
        [self setFragmentSamplerState:samplers[i] atIndex:range.location + i];
}
- (void)setFragmentTexture:(id<MTLTexture>)texture atTextureIndex:(NSUInteger)texIdx
              samplerState:(id<MTLSamplerState>)sampler atSamplerIndex:(NSUInteger)sampIdx {
    [self setFragmentTexture:texture atIndex:texIdx];
    [self setFragmentSamplerState:sampler atIndex:sampIdx];
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMin lodMaxClamp:(float)lodMax atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vSampler *sh = nullptr;
    if (sampler && [(id)sampler isKindOfClass:[XcmSampler class]]) {
        [_cmdBuf retainResource:sampler];
        sh = ((XcmSampler *)sampler)->_handle;
    }
    if (xcmTraceOn() && index < 32) { if (sh) _tFsampMask |= (1u << index); else _tFsampMask &= ~(1u << index); }
    xm2v_render_encoder_set_fragment_sampler_lod(_handle, sh, lodMin, lodMax, (uint32_t)index);
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMin lodMaxClamp:(float)lodMax atIndex:(NSUInteger)index {
    if (!_handle) return;
    Xm2vSampler *sh = nullptr;
    if (sampler && [(id)sampler isKindOfClass:[XcmSampler class]]) {
        [_cmdBuf retainResource:sampler];
        sh = ((XcmSampler *)sampler)->_handle;
    }
    xm2v_render_encoder_set_vertex_sampler_lod(_handle, sh, lodMin, lodMax, (uint32_t)index);
}
- (void)setFragmentTexture:(id<MTLTexture>)texture atTextureIndex:(NSUInteger)texIdx
              samplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMin lodMaxClamp:(float)lodMax
            atSamplerIndex:(NSUInteger)sampIdx {
    [self setFragmentTexture:texture atIndex:texIdx];
    [self setFragmentSamplerState:sampler lodMinClamp:lodMin lodMaxClamp:lodMax atIndex:sampIdx];
}
- (void)setVertexTexture:(id<MTLTexture>)texture atTextureIndex:(NSUInteger)texIdx
            samplerState:(id<MTLSamplerState>)sampler atSamplerIndex:(NSUInteger)sampIdx {
    [self setVertexTexture:texture atIndex:texIdx];
    [self setVertexSamplerState:sampler atIndex:sampIdx];
}
- (void)setVertexTexture:(id<MTLTexture>)texture atTextureIndex:(NSUInteger)texIdx
            samplerState:(id<MTLSamplerState>)sampler lodMinClamp:(float)lodMin lodMaxClamp:(float)lodMax
          atSamplerIndex:(NSUInteger)sampIdx {
    [self setVertexTexture:texture atIndex:texIdx];
    [self setVertexSamplerState:sampler lodMinClamp:lodMin lodMaxClamp:lodMax atIndex:sampIdx];
}
- (void)setVertexBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    id b = _vbufs[@(index)]; if (b) [self setVertexBuffer:b offset:offset atIndex:index];
}
- (void)setFragmentBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    id b = _fbufs[@(index)]; if (b) [self setFragmentBuffer:b offset:offset atIndex:index];
}
- (void)setVertexBuffers:(const id<MTLBuffer> *)buffers offsets:(const NSUInteger *)offsets withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++) [self setVertexBuffer:buffers[i] offset:offsets[i] atIndex:range.location + i];
}
- (void)setFragmentBuffers:(const id<MTLBuffer> *)buffers offsets:(const NSUInteger *)offsets withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++) [self setFragmentBuffer:buffers[i] offset:offsets[i] atIndex:range.location + i];
}
- (void)setVertexTextures:(const id<MTLTexture> *)textures withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++) [self setVertexTexture:textures[i] atIndex:range.location + i];
}
- (void)setVertexSamplerStates:(const id<MTLSamplerState> *)samplers withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++) [self setVertexSamplerState:samplers[i] atIndex:range.location + i];
}
- (void)setViewports:(const MTLViewport *)viewports count:(NSUInteger)count {
    if (count == 1) { [self setViewport:viewports[0]]; return; }
    static_assert(sizeof(MTLViewport) == sizeof(Xm2vViewport), "MTLViewport is six doubles");
    if (_handle && !xm2v_render_encoder_set_viewports(_handle, (const Xm2vViewport *)viewports, count))
        fprintf(stderr, "XCM setViewports(%lu) FAILED: %s\n", (unsigned long)count, xm2v_last_error());
}
- (void)setScissorRects:(const MTLScissorRect *)rects count:(NSUInteger)count {
    if (count == 1) { [self setScissorRect:rects[0]]; return; }
    static_assert(sizeof(MTLScissorRect) == sizeof(Xm2vScissorRect), "MTLScissorRect is four words");
    if (_handle && !xm2v_render_encoder_set_scissor_rects(_handle, (const Xm2vScissorRect *)rects, count))
        fprintf(stderr, "XCM setScissorRects(%lu) FAILED: %s\n", (unsigned long)count, xm2v_last_error());
}
// State the CPU backend keeps at its defaults (fill, clip, bias, blend constant, stencil reference) and residency hints.
- (void)setTriangleFillMode:(MTLTriangleFillMode)mode {
    if (_handle && !xm2v_render_encoder_set_triangle_fill_mode(_handle, (uint64_t)mode))
        fprintf(stderr, "XCM setTriangleFillMode(%lu) FAILED: %s\n", (unsigned long)mode, xm2v_last_error());
}
- (void)setDepthClipMode:(MTLDepthClipMode)mode {
    if (_handle && !xm2v_render_encoder_set_depth_clip_mode(_handle, (uint64_t)mode))
        fprintf(stderr, "XCM setDepthClipMode(%lu) FAILED: %s\n", (unsigned long)mode, xm2v_last_error());
}
- (void)setDepthBias:(float)b slopeScale:(float)s clamp:(float)c {
    if (_handle && !xm2v_render_encoder_set_depth_bias(_handle, b, s, c))
        fprintf(stderr, "XCM setDepthBias FAILED: %s\n", xm2v_last_error());
}
- (void)setColorStoreAction:(MTLStoreAction)action atIndex:(NSUInteger)index {
    if (_handle && !xm2v_render_encoder_set_color_store_action(_handle, (uint64_t)action, index))
        fprintf(stderr, "XCM setColorStoreAction(%lu, %lu) FAILED: %s\n", (unsigned long)action, (unsigned long)index, xm2v_last_error());
}
- (void)setDepthStoreAction:(MTLStoreAction)action {
    if (_handle && !xm2v_render_encoder_set_depth_store_action(_handle, (uint64_t)action))
        fprintf(stderr, "XCM setDepthStoreAction(%lu) FAILED: %s\n", (unsigned long)action, xm2v_last_error());
}
- (void)setStencilStoreAction:(MTLStoreAction)action {
    if (_handle && !xm2v_render_encoder_set_stencil_store_action(_handle, (uint64_t)action))
        fprintf(stderr, "XCM setStencilStoreAction(%lu) FAILED: %s\n", (unsigned long)action, xm2v_last_error());
}
- (void)drawPrimitives:(MTLPrimitiveType)primitiveType indirectBuffer:(id<MTLBuffer>)indirectBuffer
  indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    if (!_handle || !_hasPipeline || ![(id)indirectBuffer isKindOfClass:[XcmBuffer class]]) return;
    [_cmdBuf retainResource:indirectBuffer];
    if (!xm2v_render_encoder_draw_primitives_indirect(_handle, (uint64_t)primitiveType, ((XcmBuffer *)indirectBuffer)->_handle,
                                                      indirectBufferOffset))
        fprintf(stderr, "XCM drawPrimitives(indirect) FAILED: %s\n", xm2v_last_error());
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)indexBuffer indexBufferOffset:(NSUInteger)indexBufferOffset
               indirectBuffer:(id<MTLBuffer>)indirectBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset {
    if (!_handle || !_hasPipeline || ![(id)indexBuffer isKindOfClass:[XcmBuffer class]] ||
        ![(id)indirectBuffer isKindOfClass:[XcmBuffer class]]) return;
    [_cmdBuf retainResource:indexBuffer]; [_cmdBuf retainResource:indirectBuffer];
    if (!xm2v_render_encoder_draw_indexed_primitives_indirect(_handle, (uint64_t)primitiveType, (uint64_t)indexType,
            ((XcmBuffer *)indexBuffer)->_handle, indexBufferOffset, ((XcmBuffer *)indirectBuffer)->_handle, indirectBufferOffset))
        fprintf(stderr, "XCM drawIndexedPrimitives(indirect) FAILED: %s\n", xm2v_last_error());
}
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)a {
    if (_handle) xm2v_render_encoder_set_blend_color(_handle, r, g, b, a);
}
- (void)setStencilReferenceValue:(uint32_t)v {
    if (_handle) xm2v_render_encoder_set_stencil_reference_values(_handle, v, v);
}
- (void)setStencilFrontReferenceValue:(uint32_t)f backReferenceValue:(uint32_t)b {
    if (_handle) xm2v_render_encoder_set_stencil_reference_values(_handle, f, b);
}
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)mode offset:(NSUInteger)offset {
    if (_handle && !xm2v_render_encoder_set_visibility_result_mode(_handle, (uint64_t)mode, offset))
        fprintf(stderr, "XCM setVisibilityResultMode(%lu, %lu) FAILED: %s\n", (unsigned long)mode, (unsigned long)offset, xm2v_last_error());
}
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u stages:(MTLRenderStages)st {
    if (!_handle || !r) return;
    [_cmdBuf retainResource:r];
    if ([r isKindOfClass:[XcmBuffer class]]) {
        if (u & MTLResourceUsageWrite) [_cmdBuf markGPUWrittenBuffer:(XcmBuffer *)r];
        xm2v_render_encoder_use_buffer(_handle, ((XcmBuffer *)r)->_handle, (uint64_t)u, (uint64_t)st);
    } else if ([r isKindOfClass:[XcmTexture class]]) {
        XcmTexture *xt = (XcmTexture *)r;
        if (u & (MTLResourceUsageRead | MTLResourceUsageSample)) [xt syncFromIOSurfaceIfNeeded];
        if ((u & MTLResourceUsageWrite) && xt->_iosurface) [_cmdBuf markDirtyIOSurfaceTexture:xt];
        xm2v_render_encoder_use_texture(_handle, xt->_handle, (uint64_t)u, (uint64_t)st);
    }
}
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u {
    [self useResource:r usage:u stages:(MTLRenderStageVertex | MTLRenderStageFragment)];
}
- (void)useResources:(const id<MTLResource> *)r count:(NSUInteger)n usage:(MTLResourceUsage)u stages:(MTLRenderStages)st {
    for (NSUInteger i = 0; i < n; i++) [self useResource:r[i] usage:u stages:st];
}
- (void)useResources:(const id<MTLResource> *)r count:(NSUInteger)n usage:(MTLResourceUsage)u {
    [self useResources:r count:n usage:u stages:(MTLRenderStageVertex | MTLRenderStageFragment)];
}
- (void)useHeap:(id<MTLHeap>)h { (void)h; }
- (void)useHeap:(id<MTLHeap>)h stages:(MTLRenderStages)st { (void)h; (void)st; }
- (void)useHeaps:(const id<MTLHeap> *)h count:(NSUInteger)n { (void)h; (void)n; }
- (void)useHeaps:(const id<MTLHeap> *)h count:(NSUInteger)n stages:(MTLRenderStages)st { (void)h; (void)n; (void)st; }
- (void)textureBarrier {}
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope afterStages:(MTLRenderStages)after beforeStages:(MTLRenderStages)before {
    (void)scope; (void)after; (void)before;
}
- (void)memoryBarrierWithResources:(const id<MTLResource> *)resources count:(NSUInteger)count afterStages:(MTLRenderStages)after beforeStages:(MTLRenderStages)before {
    (void)resources; (void)count; (void)after; (void)before;
}
- (void)_traceDraw:(const char *)kind prim:(MTLPrimitiveType)prim start:(NSUInteger)start count:(NSUInteger)count inst:(NSUInteger)inst {
    if (!xcmTraceOn()) return;
    char fbHex[40] = "-";
    if (_tFbytesLen > 0) {
        size_t n = _tFbytesLen < 16 ? _tFbytesLen : 16;
        char *p = fbHex;
        for (size_t i = 0; i < n; i++) p += snprintf(p, 4, "%02x", _tFbytesHead[i]);
    }
    fprintf(stderr, "XCM %s(prim=%lu start=%lu cnt=%lu inst=%lu pso=%s/%s blend=%d mask=0x%llx vb=0x%x fb=0x%x ft=0x%x fs=0x%x fbytes[%u]=%lu:%s vp=%.0f,%.0f,%.0fx%.0f sc=%lu,%lu,%lux%lu)\n",
            kind, (unsigned long)prim, (unsigned long)start, (unsigned long)count, (unsigned long)inst,
            _curPso && _curPso->_vName ? _curPso->_vName.UTF8String : "?",
            _curPso && _curPso->_fName ? _curPso->_fName.UTF8String : "?",
            _curPso ? (int)_curPso->_blendEnabled : -1,
            _curPso ? (unsigned long long)_curPso->_writeMask : 0ull,
            _tVbufMask, _tFbufMask, _tFtexMask, _tFsampMask,
            _tFbytesSlot, (unsigned long)_tFbytesLen, fbHex,
            _tHasVp ? _tVp.originX : -1.0, _tHasVp ? _tVp.originY : -1.0,
            _tHasVp ? _tVp.width : 0.0, _tHasVp ? _tVp.height : 0.0,
            _tHasScissor ? (unsigned long)_tScissor.x : 0ul,
            _tHasScissor ? (unsigned long)_tScissor.y : 0ul,
            _tHasScissor ? (unsigned long)_tScissor.width : 0ul,
            _tHasScissor ? (unsigned long)_tScissor.height : 0ul);
}
- (void)drawPrimitives:(MTLPrimitiveType)primitiveType vertexStart:(NSUInteger)vertexStart
           vertexCount:(NSUInteger)vertexCount instanceCount:(NSUInteger)instanceCount
          baseInstance:(NSUInteger)baseInstance {
    if (_handle && _hasPipeline) {
        [self _traceDraw:"draw" prim:primitiveType start:vertexStart count:vertexCount inst:instanceCount];
        bool ok = xm2v_render_encoder_draw_primitives(_handle, (uint64_t)primitiveType, vertexStart, vertexCount, instanceCount, baseInstance);
        if (!ok) fprintf(stderr, "XCM drawPrimitives FAILED: %s\n", xm2v_last_error());
    }
}
- (void)drawPrimitives:(MTLPrimitiveType)primitiveType vertexStart:(NSUInteger)vertexStart vertexCount:(NSUInteger)vertexCount {
    [self drawPrimitives:primitiveType vertexStart:vertexStart vertexCount:vertexCount instanceCount:1 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)indexBufferOffset instanceCount:(NSUInteger)instanceCount
                   baseVertex:(NSInteger)baseVertex baseInstance:(NSUInteger)baseInstance {
    if (!_handle || !_hasPipeline || !indexBuffer || ![(id)indexBuffer isKindOfClass:[XcmBuffer class]]) return;
    [self _traceDraw:"drawIdx" prim:primitiveType start:indexBufferOffset count:indexCount inst:instanceCount];
    [_cmdBuf retainResource:indexBuffer];
    bool ok = xm2v_render_encoder_draw_indexed_primitives(_handle, (uint64_t)primitiveType, indexCount, (uint64_t)indexType,
        ((XcmBuffer *)indexBuffer)->_handle, indexBufferOffset, instanceCount, baseVertex, baseInstance);
    if (!ok) fprintf(stderr, "XCM drawIndexedPrimitives FAILED: %s\n", xm2v_last_error());
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)indexBufferOffset {
    [self drawIndexedPrimitives:primitiveType indexCount:indexCount indexType:indexType
                    indexBuffer:indexBuffer indexBufferOffset:indexBufferOffset
                  instanceCount:1 baseVertex:0 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)indexBufferOffset instanceCount:(NSUInteger)instanceCount {
    [self drawIndexedPrimitives:primitiveType indexCount:indexCount indexType:indexType
                    indexBuffer:indexBuffer indexBufferOffset:indexBufferOffset
                  instanceCount:instanceCount baseVertex:0 baseInstance:0];
}
- (void)drawPrimitives:(MTLPrimitiveType)primitiveType vertexStart:(NSUInteger)vertexStart
           vertexCount:(NSUInteger)vertexCount instanceCount:(NSUInteger)instanceCount {
    [self drawPrimitives:primitiveType vertexStart:vertexStart vertexCount:vertexCount instanceCount:instanceCount baseInstance:0];
}
- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLRenderStages)stages {
    if (!_handle || !fence || ![(id)fence isKindOfClass:[XcmFence class]]) return;
    [_cmdBuf retainResource:fence];
    xm2v_render_encoder_update_fence(_handle, ((XcmFence *)fence)->_handle, (uint64_t)stages);
}
- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLRenderStages)stages {
    if (!_handle || !fence || ![(id)fence isKindOfClass:[XcmFence class]]) return;
    [_cmdBuf retainResource:fence];
    xm2v_render_encoder_wait_fence(_handle, ((XcmFence *)fence)->_handle, (uint64_t)stages);
}
- (void)endEncoding {
    if (_handle) {
        bool ok = xm2v_render_encoder_end(_handle);
        if (!ok) fprintf(stderr, "XCM render endEncoding FAILED: %s\n", xm2v_last_error());
        _handle = nullptr;
    }
    [_retained removeAllObjects];
}
- (void)setLineWidth:(float)width { (void)width; }
- (void)setPointSize:(float)size { (void)size; }
- (void)setPrimitiveRestartEnabled:(BOOL)enabled index:(NSUInteger)index { (void)enabled; (void)index; }
- (void)setProvokingVertexMode:(NSUInteger)mode { (void)mode; }
- (void)setViewportTransformEnabled:(BOOL)enabled { (void)enabled; }
- (void)setDepthCleared {}
- (void)setStencilCleared {}
- (void)enableNullBufferBinds:(BOOL)enable { (void)enable; }
- (void)setCommandDataCorruptModeSPI:(NSUInteger)mode { (void)mode; }
- (void)setColorResolveTexture:(id<MTLTexture>)tex slice:(NSUInteger)slice depthPlane:(NSUInteger)dp level:(NSUInteger)lvl atIndex:(NSUInteger)idx {
    (void)tex; (void)slice; (void)dp; (void)lvl; (void)idx;
}
- (void)setColorResolveTexture:(id<MTLTexture>)tex slice:(NSUInteger)slice depthPlane:(NSUInteger)dp level:(NSUInteger)lvl yInvert:(BOOL)yInv atIndex:(NSUInteger)idx {
    (void)tex; (void)slice; (void)dp; (void)lvl; (void)yInv; (void)idx;
}
- (void)setDepthResolveTexture:(id<MTLTexture>)tex slice:(NSUInteger)slice depthPlane:(NSUInteger)dp level:(NSUInteger)lvl {
    (void)tex; (void)slice; (void)dp; (void)lvl;
}
- (void)setDepthResolveTexture:(id<MTLTexture>)tex slice:(NSUInteger)slice depthPlane:(NSUInteger)dp level:(NSUInteger)lvl yInvert:(BOOL)yInv {
    (void)tex; (void)slice; (void)dp; (void)lvl; (void)yInv;
}
- (void)setStencilResolveTexture:(id<MTLTexture>)tex slice:(NSUInteger)slice depthPlane:(NSUInteger)dp level:(NSUInteger)lvl {
    (void)tex; (void)slice; (void)dp; (void)lvl;
}
- (void)setStencilResolveTexture:(id<MTLTexture>)tex slice:(NSUInteger)slice depthPlane:(NSUInteger)dp level:(NSUInteger)lvl yInvert:(BOOL)yInv {
    (void)tex; (void)slice; (void)dp; (void)lvl; (void)yInv;
}
- (void)setTessellationFactorBuffer:(id<MTLBuffer>)buf offset:(NSUInteger)off instanceStride:(NSUInteger)stride {
    (void)buf; (void)off; (void)stride;
}
- (void)drawPatches:(NSUInteger)numberOfPatchControlPoints patchStart:(NSUInteger)patchStart patchCount:(NSUInteger)patchCount patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer patchIndexBufferOffset:(NSUInteger)patchIndexBufferOffset instanceCount:(NSUInteger)instanceCount baseInstance:(NSUInteger)baseInstance {
    (void)numberOfPatchControlPoints; (void)patchStart; (void)patchCount; (void)patchIndexBuffer;
    (void)patchIndexBufferOffset; (void)instanceCount; (void)baseInstance;
}
- (void)pushDebugGroup:(NSString *)string { (void)string; }
- (void)popDebugGroup {}
- (void)insertDebugSignpost:(NSString *)string { (void)string; }
@end

@interface XcmBlitEncoder : XcmObject {
@public
    Xm2vBlitEncoder *_handle;
    id _device;
    XcmCommandBuffer *_cmdBuf;
    NSMutableArray *_retained;
}
- (instancetype)initWithHandle:(Xm2vBlitEncoder *)h device:(id)dev commandBuffer:(XcmCommandBuffer *)cb;
@end

@implementation XcmBlitEncoder
- (instancetype)initWithHandle:(Xm2vBlitEncoder *)h device:(id)dev commandBuffer:(XcmCommandBuffer *)cb {
    if ((self = [super init])) { _handle = h; _device = dev; _cmdBuf = cb; _retained = [NSMutableArray array]; }
    return self;
}
- (void)dealloc { if (_handle) { xm2v_blit_encoder_end(_handle); _handle = nullptr; } }
- (id<MTLDevice>)device { return _device; }
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)srcOff
              toBuffer:(id<MTLBuffer>)dst destinationOffset:(NSUInteger)dstOff size:(NSUInteger)size {
    if (!_handle || !src || !dst || ![(id)src isKindOfClass:[XcmBuffer class]] || ![(id)dst isKindOfClass:[XcmBuffer class]]) return;
    [_cmdBuf retainResource:src]; [_cmdBuf retainResource:dst];
    [_cmdBuf markGPUWrittenBuffer:(XcmBuffer *)dst];
    xm2v_blit_encoder_copy_buffer_to_buffer(_handle, ((XcmBuffer *)src)->_handle, srcOff, ((XcmBuffer *)dst)->_handle, dstOff, size);
}
// The two copies between a buffer and a texture, with Metal's options (one aspect of a depth/stencil texture, PVRTC rows)
// and without. A caller of either form must find it: WebKit's ANGLE and WebGPU use the ones with options:.
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)srcOff
     sourceBytesPerRow:(NSUInteger)bpr sourceBytesPerImage:(NSUInteger)bpi
            sourceSize:(MTLSize)sz toTexture:(id<MTLTexture>)dst
      destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level destinationOrigin:(MTLOrigin)origin
               options:(MTLBlitOption)options {
    if (!_handle || !src || !dst || ![(id)src isKindOfClass:[XcmBuffer class]] || ![(id)dst isKindOfClass:[XcmTexture class]]) return;
    [_cmdBuf retainResource:src]; [_cmdBuf retainResource:dst];
    if (((XcmTexture *)dst)->_iosurface) {
        [(XcmTexture *)dst syncFromIOSurfaceIfNeeded];   // the copy may cover a part; the write-back covers all
        [_cmdBuf markDirtyIOSurfaceTexture:(XcmTexture *)dst];
    }
    xm2v_blit_encoder_copy_buffer_to_texture(_handle, ((XcmBuffer *)src)->_handle, srcOff, bpr, bpi,
        sz.width, sz.height, sz.depth, ((XcmTexture *)dst)->_handle, slice, level, origin.x, origin.y, origin.z, (uint64_t)options);
}
- (void)copyFromBuffer:(id<MTLBuffer>)src sourceOffset:(NSUInteger)srcOff
     sourceBytesPerRow:(NSUInteger)bpr sourceBytesPerImage:(NSUInteger)bpi
            sourceSize:(MTLSize)sz toTexture:(id<MTLTexture>)dst
      destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level destinationOrigin:(MTLOrigin)origin {
    [self copyFromBuffer:src sourceOffset:srcOff sourceBytesPerRow:bpr sourceBytesPerImage:bpi sourceSize:sz
               toTexture:dst destinationSlice:slice destinationLevel:level destinationOrigin:origin options:MTLBlitOptionNone];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level
           sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)sz toBuffer:(id<MTLBuffer>)dst
      destinationOffset:(NSUInteger)dstOff destinationBytesPerRow:(NSUInteger)bpr destinationBytesPerImage:(NSUInteger)bpi
                options:(MTLBlitOption)options {
    if (!_handle || !src || !dst || ![(id)src isKindOfClass:[XcmTexture class]] || ![(id)dst isKindOfClass:[XcmBuffer class]]) return;
    [_cmdBuf retainResource:src]; [_cmdBuf retainResource:dst];
    [_cmdBuf markGPUWrittenBuffer:(XcmBuffer *)dst];
    [(XcmTexture *)src syncFromIOSurfaceIfNeeded];
    xm2v_blit_encoder_copy_texture_to_buffer(_handle, ((XcmTexture *)src)->_handle, slice, level,
        origin.x, origin.y, origin.z, sz.width, sz.height, sz.depth, ((XcmBuffer *)dst)->_handle, dstOff, bpr, bpi, (uint64_t)options);
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level
           sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)sz toBuffer:(id<MTLBuffer>)dst
      destinationOffset:(NSUInteger)dstOff destinationBytesPerRow:(NSUInteger)bpr destinationBytesPerImage:(NSUInteger)bpi {
    [self copyFromTexture:src sourceSlice:slice sourceLevel:level sourceOrigin:origin sourceSize:sz
                 toBuffer:dst destinationOffset:dstOff destinationBytesPerRow:bpr destinationBytesPerImage:bpi options:MTLBlitOptionNone];
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
           sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)sz toTexture:(id<MTLTexture>)dst
       destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)do_ {
    if (!_handle || !src || !dst || ![(id)src isKindOfClass:[XcmTexture class]] || ![(id)dst isKindOfClass:[XcmTexture class]]) return;
    [_cmdBuf retainResource:src]; [_cmdBuf retainResource:dst];
    [(XcmTexture *)src syncFromIOSurfaceIfNeeded];
    if (((XcmTexture *)dst)->_iosurface) {
        [(XcmTexture *)dst syncFromIOSurfaceIfNeeded];   // the copy may cover a part; the write-back covers all
        [_cmdBuf markDirtyIOSurfaceTexture:(XcmTexture *)dst];
    }
    xm2v_blit_encoder_copy_texture_to_texture(_handle, ((XcmTexture *)src)->_handle, ss, sl,
        so.x, so.y, so.z, sz.width, sz.height, sz.depth, ((XcmTexture *)dst)->_handle, ds, dl, do_.x, do_.y, do_.z);
}
// Source and destination of a texture copy
- (BOOL)copyTakes:(id<MTLTexture>)src to:(id<MTLTexture>)dst {
    if (!_handle || !src || !dst || ![(id)src isKindOfClass:[XcmTexture class]] || ![(id)dst isKindOfClass:[XcmTexture class]]) return NO;
    [_cmdBuf retainResource:src]; [_cmdBuf retainResource:dst];
    [(XcmTexture *)src syncFromIOSurfaceIfNeeded];
    if (((XcmTexture *)dst)->_iosurface) {
        [(XcmTexture *)dst syncFromIOSurfaceIfNeeded];   // the copy may cover a part; the write-back covers all
        [_cmdBuf markDirtyIOSurfaceTexture:(XcmTexture *)dst];
    }
    return YES;
}
- (void)copyFromTexture:(id<MTLTexture>)src toTexture:(id<MTLTexture>)dst {
    if (![self copyTakes:src to:dst]) return;
    xm2v_blit_encoder_copy_texture(_handle, ((XcmTexture *)src)->_handle, ((XcmTexture *)dst)->_handle);
}
- (void)copyFromTexture:(id<MTLTexture>)src sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl
              toTexture:(id<MTLTexture>)dst destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl
             sliceCount:(NSUInteger)sliceCount levelCount:(NSUInteger)levelCount {
    if (![self copyTakes:src to:dst]) return;
    xm2v_blit_encoder_copy_texture_slices(_handle, ((XcmTexture *)src)->_handle, ss, sl, ((XcmTexture *)dst)->_handle, ds, dl,
        sliceCount, levelCount);
}
// Hints about who reads a texture next: the contents stay what they are
- (void)optimizeContentsForGPUAccess:(id<MTLTexture>)texture {
    if (!_handle || !texture || ![(id)texture isKindOfClass:[XcmTexture class]]) return;
    [_cmdBuf retainResource:texture];
    xm2v_blit_encoder_optimize_contents(_handle, ((XcmTexture *)texture)->_handle, true);
}
- (void)optimizeContentsForGPUAccess:(id<MTLTexture>)texture slice:(NSUInteger)slice level:(NSUInteger)level {
    if (!_handle || !texture || ![(id)texture isKindOfClass:[XcmTexture class]]) return;
    [_cmdBuf retainResource:texture];
    xm2v_blit_encoder_optimize_contents_slice_level(_handle, ((XcmTexture *)texture)->_handle, slice, level, true);
}
- (void)optimizeContentsForCPUAccess:(id<MTLTexture>)texture {
    if (!_handle || !texture || ![(id)texture isKindOfClass:[XcmTexture class]]) return;
    [_cmdBuf retainResource:texture];
    xm2v_blit_encoder_optimize_contents(_handle, ((XcmTexture *)texture)->_handle, false);
}
- (void)optimizeContentsForCPUAccess:(id<MTLTexture>)texture slice:(NSUInteger)slice level:(NSUInteger)level {
    if (!_handle || !texture || ![(id)texture isKindOfClass:[XcmTexture class]]) return;
    [_cmdBuf retainResource:texture];
    xm2v_blit_encoder_optimize_contents_slice_level(_handle, ((XcmTexture *)texture)->_handle, slice, level, false);
}
- (void)fillBuffer:(id<MTLBuffer>)buffer range:(NSRange)range value:(uint8_t)value {
    if (!_handle || !buffer || ![(id)buffer isKindOfClass:[XcmBuffer class]]) return;
    [_cmdBuf retainResource:buffer];
    [_cmdBuf markGPUWrittenBuffer:(XcmBuffer *)buffer];
    xm2v_blit_encoder_fill_buffer(_handle, ((XcmBuffer *)buffer)->_handle, range.location, range.length, value);
}
- (void)generateMipmapsForTexture:(id<MTLTexture>)texture {
    if (!_handle || !texture || ![(id)texture isKindOfClass:[XcmTexture class]]) return;
    [_cmdBuf retainResource:texture];
    [(XcmTexture *)texture syncFromIOSurfaceIfNeeded];
    if (((XcmTexture *)texture)->_iosurface)
        [_cmdBuf markDirtyIOSurfaceTexture:(XcmTexture *)texture];
    xm2v_blit_encoder_generate_mipmaps(_handle, ((XcmTexture *)texture)->_handle);
}
- (void)synchronizeResource:(id<MTLResource>)resource {
    if (!_handle || !resource) return;
    [_cmdBuf retainResource:resource];
    if ([resource isKindOfClass:[XcmBuffer class]])
        xm2v_blit_encoder_synchronize_buffer(_handle, ((XcmBuffer *)resource)->_handle);
    else if ([resource isKindOfClass:[XcmTexture class]])
        xm2v_blit_encoder_synchronize_texture(_handle, ((XcmTexture *)resource)->_handle);
}
- (void)synchronizeTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice level:(NSUInteger)level {
    if (!_handle || !texture || ![(id)texture isKindOfClass:[XcmTexture class]]) return;
    [_cmdBuf retainResource:texture];
    xm2v_blit_encoder_synchronize_texture_slice_level(_handle, ((XcmTexture *)texture)->_handle, slice, level);
}
- (void)updateFence:(id<MTLFence>)fence {
    if (!_handle || !fence || ![(id)fence isKindOfClass:[XcmFence class]]) return;
    [_cmdBuf retainResource:fence];
    xm2v_blit_encoder_update_fence(_handle, ((XcmFence *)fence)->_handle);
}
- (void)waitForFence:(id<MTLFence>)fence {
    if (!_handle || !fence || ![(id)fence isKindOfClass:[XcmFence class]]) return;
    [_cmdBuf retainResource:fence];
    xm2v_blit_encoder_wait_fence(_handle, ((XcmFence *)fence)->_handle);
}
- (void)endEncoding {
    if (_handle) { xm2v_blit_encoder_end(_handle); _handle = nullptr; }
    [_retained removeAllObjects];
}
- (void)pushDebugGroup:(NSString *)string { (void)string; }
- (void)popDebugGroup {}
- (void)insertDebugSignpost:(NSString *)string { (void)string; }
@end

/* ======================== CommandBuffer & Queue ======================== */

// The last two frames committed that draw only display framebuffers (-waitUntilScheduled).
static std::mutex gDisplayFrameLock;
static XcmCommandBuffer *gDisplayFrameLast, *gDisplayFramePrevious;

static BOOL xcmCommandBufferFlushedIOSurfaces(id cmdBuf) {
    if (![cmdBuf isKindOfClass:[XcmCommandBuffer class]]) return YES;
    XcmCommandBuffer *cb = (XcmCommandBuffer *)cmdBuf;
    return cb->_iosurfaceFlushDone.load(std::memory_order_acquire) ? YES : NO;
}

@implementation XcmCommandBuffer
- (instancetype)initWithHandle:(Xm2vCommandBuffer *)h device:(id)dev queue:(id)q {
    if ((self = [super init])) {
        _handle = h;
        _device = dev;
        _queue = q;
        _scheduledHandlers = [NSMutableArray array];
        _completedHandlers = [NSMutableArray array];
        _dirtyIOSurfaceTextures = [NSMutableArray array];
        _retainedResources = [NSMutableArray array];
        _handlersGroup = dispatch_group_create();
        _turnGroup = dispatch_group_create();
        _schedGroup = dispatch_group_create();
        _lineGroup = dispatch_group_create();
        _iosurfaceFlushDone.store(false, std::memory_order_relaxed);
    }
    return self;
}
- (void)_releaseStagedReadbacksLocked {
    for (XcmStagedReadback *rb in _stagedReadbacks) {
        if (rb->_slotIdx >= 0 && rb->_tex) {
            [rb->_tex releaseReadbackSlot:rb->_slotIdx];
            rb->_slotIdx = -1;
        }
    }
    [_stagedReadbacks removeAllObjects];
}
- (void)dealloc {
    [self _releaseStagedReadbacksLocked];
    if (_handle) { xm2v_command_buffer_release(_handle); _handle = nullptr; }
}
- (void)retainResource:(id)obj {
    if (!obj) return;
    if ([obj isKindOfClass:[XcmObject class]])
        [(XcmObject *)obj xcmNoteCommandBuffer:self];
    XcmBuffer *fb = nil;
    if ([obj isKindOfClass:[XcmBuffer class]]) {
        XcmBuffer *b = (XcmBuffer *)obj;
        if (!b->_fallbackAliased && !b->_fallbackReadOnly && b->_fallbackPtr && b->_fallbackLen) fb = b;
    } else if ([obj isKindOfClass:[XcmTexture class]]) {
        XcmTexture *xt = (XcmTexture *)obj;
        XcmTexture *root = xcmRootTexture(xt);
        if (root && root != xt) [root xcmNoteCommandBuffer:self];
        if (xt->_buffer) [xt->_buffer xcmNoteCommandBuffer:self];
        if (root && root->_buffer && root->_buffer != xt->_buffer) [root->_buffer xcmNoteCommandBuffer:self];
        XcmBuffer *b = xt->_buffer ?: (root ? root->_buffer : nil);
        if (b && !b->_fallbackAliased && !b->_fallbackReadOnly && b->_fallbackPtr && b->_fallbackLen) fb = b;
    }
    @synchronized(self) {
        if (!_retainedReleased) {
            [_retainedResources addObject:obj];
            if (fb) {
                if (!_fallbackBuffers) _fallbackBuffers = [NSMutableArray array];
                if (![_fallbackBuffers containsObject:fb]) [_fallbackBuffers addObject:fb];
            }
        }
    }
}
- (void)markDirtyIOSurfaceTexture:(XcmTexture *)tex {
    if (!tex || !tex->_iosurface) return;
    BOOL added = NO;
    @synchronized(self) {
        if (!_iosurfaceFlushed && ![_dirtyIOSurfaceTextures containsObject:tex]) {
            [_dirtyIOSurfaceTextures addObject:tex];
            added = YES;
        }
    }
    if (added) xcmRecordIOSurfaceWriter(tex->_iosurface, self, tex);
}
- (void)markGPUWrittenBuffer:(XcmBuffer *)buf {
    if (!buf || !buf->_fallbackPtr) return;
    @synchronized(self) {
        if (!_retainedReleased) {
            if (!_gpuWrittenBuffers) _gpuWrittenBuffers = [NSMutableArray array];
            if (![_gpuWrittenBuffers containsObject:buf]) [_gpuWrittenBuffers addObject:buf];
        }
    }
}
- (id<MTLDevice>)device { return _device; }
- (id<MTLCommandQueue>)commandQueue { return _queue; }
- (BOOL)retainedReferences { return YES; }
- (NSUInteger)protectionOptions { return _protectionOptions; }
- (void)setProtectionOptions:(NSUInteger)opts { _protectionOptions = opts; }
- (CFTimeInterval)GPUStartTime { return 0.0; }
- (CFTimeInterval)GPUEndTime { return 0.0; }
- (CFTimeInterval)kernelStartTime { return 0.0; }
- (CFTimeInterval)kernelEndTime { return 0.0; }
- (MTLCommandBufferStatus)status {
    // In its queue's line the bridge does not have it yet: Metal's Enqueued there, and Committed from its commit.
    @synchronized(_queue) {
        if (_inLine) return _wantsCommit ? MTLCommandBufferStatusCommitted : MTLCommandBufferStatusEnqueued;
    }
    return _handle ? (MTLCommandBufferStatus)xm2v_command_buffer_status(_handle) : MTLCommandBufferStatusError;
}
- (NSError *)error {
    if (self.status == MTLCommandBufferStatusError) {
        // This command buffer's own text. Not xcmError: it prefers the thread's last bridge error, which is whatever
        // call failed last on this thread (a function a library does not have, long ago), not this failure.
        char buf[512] = {};
        NSString *text = nil;
        if (_handle && xm2v_command_buffer_error(_handle, buf, sizeof(buf)) > 0) {
            os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: command buffer error (cb=%p): %{public}s", (__bridge void *)self, buf);
            text = [NSString stringWithUTF8String:buf];
        }
        return [NSError errorWithDomain:MTLCommandBufferErrorDomain code:MTLCommandBufferErrorInternal
                               userInfo:@{NSLocalizedDescriptionKey: text ?: @"Command buffer failed"}];
    }
    return nil;
}
- (void)enqueue { [(id<XcmCommandLine>)_queue xcmEnqueue:self]; }
- (void)addScheduledHandler:(MTLCommandBufferHandler)block {
    if (!block) return;
    @synchronized(self) {
        if (!_handlersFired) [_scheduledHandlers addObject:[block copy]];
    }
}
- (void)addCompletedHandler:(MTLCommandBufferHandler)block {
    if (!block) return;
    @synchronized(self) {
        if (!_handlersFired) [_completedHandlers addObject:[block copy]];
    }
}
- (void)_flushIOSurfacesOnce {
    if (_iosurfaceFlushDone.load(std::memory_order_acquire)) return;
    @synchronized(self) {
        if (_iosurfaceFlushed) return;
        _iosurfaceFlushed = YES;
        bool cbFailed = (_handle && (MTLCommandBufferStatus)xm2v_command_buffer_status(_handle) == MTLCommandBufferStatusError);
        for (XcmTexture *tex in _dirtyIOSurfaceTextures) {
            XcmStagedReadback *matched = nil;
            for (XcmStagedReadback *rb in _stagedReadbacks) {
                if (rb->_tex == tex && rb->_slotIdx >= 0) {
                    matched = rb;
                    break;
                }
            }
            if (matched) {
                BOOL copied = NO;
                if (!cbFailed) {
                    copied = [tex syncToIOSurfaceFromStagedBuffer:matched->_buf
                                                      bytesPerRow:matched->_bpr
                                                           serial:_flushSerial];
                }
                [tex releaseReadbackSlot:matched->_slotIdx];
                matched->_slotIdx = -1;
                if (!copied && !cbFailed) [tex syncToIOSurfaceWithSerial:_flushSerial];
            } else if (!cbFailed) {
                [tex syncToIOSurfaceWithSerial:_flushSerial];
            }
            if (_displayOnly) [tex displayWriteDone];
        }
        [self _releaseStagedReadbacksLocked];
        [_dirtyIOSurfaceTextures removeAllObjects];
        _iosurfaceFlushDone.store(true, std::memory_order_release);
    }
}
- (void)_flushSkippedGLDrawablesOnce {
    @synchronized(self) {
        if (!_skippedGLDrawableTextures.count) return;
        bool cbFailed = (_handle && (MTLCommandBufferStatus)xm2v_command_buffer_status(_handle) == MTLCommandBufferStatusError);
        if (!cbFailed) {
            for (XcmTexture *tex in _skippedGLDrawableTextures) {
                [tex syncToIOSurface];
            }
        }
        [_skippedGLDrawableTextures removeAllObjects];
    }
}
// The scheduled handlers alone, for the queue's line of them (xcmRunScheduledThrough:). Once: a thread that asks while
// another runs them waits until they ran.
- (void)_fireScheduledOnce {
    NSArray<MTLCommandBufferHandler> *sched = nil;
    BOOL mine = NO, others = NO;
    @synchronized(self) {
        if (!_schedFired) {
            _schedFired = mine = YES;
            sched = [_scheduledHandlers copy];
            [_scheduledHandlers removeAllObjects];
            _schedThread = pthread_self();
            dispatch_group_enter(_schedGroup);
        } else {
            others = !(_schedThread != nullptr && pthread_equal(_schedThread, pthread_self()) != 0);
        }
    }
    if (mine) {
        const void *line = tXcmHandlerLine;
        tXcmHandlerLine = (__bridge void *)_handlerQ;
        for (MTLCommandBufferHandler h in sched) h((id<MTLCommandBuffer>)self);
        tXcmHandlerLine = line;
        @synchronized(self) {
            _schedThread = nullptr;
        }
        dispatch_group_leave(_schedGroup);
    } else if (others) {
        dispatch_group_wait(_schedGroup, DISPATCH_TIME_FOREVER);
    }
}
- (void)_fireHandlersOnce {
    NSArray<MTLCommandBufferHandler> *sched = nil;
    NSArray<MTLCommandBufferHandler> *comp = nil;
    BOOL shouldRun = NO;
    @synchronized(self) {
        if (!_handlersFired) {
            _handlersFired = YES;
            sched = [_scheduledHandlers copy];
            comp = [_completedHandlers copy];
            [_scheduledHandlers removeAllObjects];
            [_completedHandlers removeAllObjects];
            if (sched.count || comp.count) {
                shouldRun = YES;
                _handlersThread = pthread_self();
                dispatch_group_enter(_handlersGroup);
            }
        }
    }
    if (shouldRun) {
        for (MTLCommandBufferHandler h in sched) h((id<MTLCommandBuffer>)self);
        for (MTLCommandBufferHandler h in comp) h((id<MTLCommandBuffer>)self);
        @synchronized(self) {
            _handlersThread = nullptr;
        }
        dispatch_group_leave(_handlersGroup);
    } else {
        BOOL isSameThread = NO;
        @synchronized(self) {
            isSameThread = (_handlersThread != nullptr && pthread_equal(_handlersThread, pthread_self()) != 0);
        }
        if (!isSameThread) {
            dispatch_group_wait(_handlersGroup, DISPATCH_TIME_FOREVER);
        }
    }
}
- (void)_releaseRetainedResourcesOnce {
    NSArray *toRelease = nil;
    @synchronized(self) {
        if (_retainedReleased) return;
        _retainedReleased = YES;
        toRelease = [_retainedResources copy];
        [_retainedResources removeAllObjects];
        [_fallbackBuffers removeAllObjects];
        [_gpuWrittenBuffers removeAllObjects];
    }
    if (toRelease.count && _handle &&
        (MTLCommandBufferStatus)xm2v_command_buffer_status(_handle) == MTLCommandBufferStatusError) {
        char ebuf[256] = {};
        if (xm2v_command_buffer_error(_handle, ebuf, sizeof(ebuf)) > 0 &&
            (strstr(ebuf, "GpuHang") || strstr(ebuf, "DeviceLost"))) {
            // Driver may still be executing in-flight draws on a parked device; keep resources alive
            // rather than running fallback deallocators or freeing backing memory under lavapipe.
            static NSMutableArray *gParkedResources;
            static dispatch_once_t once;
            dispatch_once(&once, ^{ gParkedResources = [NSMutableArray array]; });
            @synchronized(gParkedResources) { [gParkedResources addObjectsFromArray:toRelease]; }
            return;
        }
    }
    (void)toRelease;
}
- (void)commit { [(id<XcmCommandLine>)_queue xcmCommit:self]; }
- (void)commitNow {
    BOOL needsWait = NO;
    NSUInteger nSched = 0, nComp = 0, nDirty = 0, nRet = 0;
    NSArray<XcmBuffer *> *fbSnapshot = nil;
    NSArray<XcmBuffer *> *gpuWrittenSnapshot = nil;
    NSArray<XcmTexture *> *dirtySnapshot = nil;
    @synchronized(self) {
        if (_committed) return;
        _committed = YES;
        nSched = _scheduledHandlers.count;
        nComp = _completedHandlers.count;
        if (_dirtyIOSurfaceTextures.count) {
            NSMutableArray<XcmTexture *> *keepDirty = nil;
            for (XcmTexture *tex in _dirtyIOSurfaceTextures) {
                if ([tex shouldSkipUncompositedGLDrawableFlush]) {
                    if (!_skippedGLDrawableTextures) _skippedGLDrawableTextures = [NSMutableArray array];
                    [_skippedGLDrawableTextures addObject:tex];
                } else {
                    if (!keepDirty) keepDirty = [NSMutableArray arrayWithCapacity:_dirtyIOSurfaceTextures.count];
                    [keepDirty addObject:tex];
                }
            }
            if (_skippedGLDrawableTextures.count) {
                [_dirtyIOSurfaceTextures removeAllObjects];
                if (keepDirty.count) [_dirtyIOSurfaceTextures addObjectsFromArray:keepDirty];
            }
        }
        nDirty = _dirtyIOSurfaceTextures.count;
        if (nDirty) dirtySnapshot = [_dirtyIOSurfaceTextures copy];
        _displayOnly = nDirty > 0;
        for (XcmTexture *tex in _dirtyIOSurfaceTextures) {
            if (![tex displayFenced]) { _displayOnly = NO; break; }
        }
        if (_displayOnly) {
            for (XcmTexture *tex in _dirtyIOSurfaceTextures) [tex displayWritePending];
        }
        _hasDirtySync = (nDirty > 0 && !_displayOnly);
        nRet = _retainedResources.count;
        if (_fallbackBuffers.count) fbSnapshot = [_fallbackBuffers copy];
        if (_gpuWrittenBuffers.count) gpuWrittenSnapshot = [_gpuWrittenBuffers copy];
        needsWait = (nSched || nComp || nDirty || nRet);
        _hasTurn = needsWait;
    }
    for (XcmBuffer *b in fbSnapshot) {
        if ([b needsFallbackHostSync]) {
            [b syncFromFallbackHostMemoryExcept:self];
        }
    }
    for (XcmBuffer *b in gpuWrittenSnapshot) {
        [b snapshotFallbackBaseline];
    }
    // Fuse IOSurface readback blits directly into the end of this command buffer before commit so
    // syncToIOSurface avoids Staging::new + a 2nd vkQueueSubmit + a 2nd vkWaitForFences roundtrip.
    if (_handle && dirtySnapshot.count) {
        Xm2vBlitEncoder *rbEnc = nullptr;
        NSMutableArray<XcmStagedReadback *> *staged = nil;
        for (XcmTexture *tex in dirtySnapshot) {
            if (![tex canUseStagedReadback]) continue;
            XcmBuffer *buf = nil;
            size_t stagedBpr = 0;
            int slot = [tex acquireReadbackBuffer:&buf bytesPerRow:&stagedBpr];
            if (slot < 0 || !buf || !buf->_handle) continue;
            if (!rbEnc) {
                rbEnc = xm2v_blit_encoder_new(_handle);
                if (!rbEnc) {
                    [tex releaseReadbackSlot:slot];
                    break;
                }
            }
            bool encoded = xm2v_blit_encoder_copy_texture_to_buffer(
                rbEnc, tex->_handle, 0, 0, 0, 0, 0,
                tex->_width, tex->_height, 1,
                buf->_handle, 0, stagedBpr, 0, 0);
            if (encoded) {
                XcmStagedReadback *rb = [[XcmStagedReadback alloc] init];
                rb->_tex = tex;
                rb->_buf = buf;
                rb->_slotIdx = slot;
                rb->_bpr = stagedBpr;
                if (!staged) staged = [NSMutableArray arrayWithCapacity:dirtySnapshot.count];
                [staged addObject:rb];
                [self retainResource:buf];
            } else {
                [tex releaseReadbackSlot:slot];
            }
        }
        if (rbEnc) {
            bool endOk = xm2v_blit_encoder_end(rbEnc);
            if (!endOk && staged.count) {
                for (XcmStagedReadback *rb in staged) {
                    if (rb->_slotIdx >= 0 && rb->_tex) {
                        [rb->_tex releaseReadbackSlot:rb->_slotIdx];
                        rb->_slotIdx = -1;
                    }
                }
                [staged removeAllObjects];
            }
        }
        if (staged.count) {
            @synchronized(self) {
                _stagedReadbacks = staged;
            }
        }
    }
    if (xcmTraceOn()) fprintf(stderr, "XCM commit cb=%p sched=%lu comp=%lu dirty=%lu ret=%lu\n",
                              (__bridge void *)self, (unsigned long)nSched,
                              (unsigned long)nComp, (unsigned long)nDirty, (unsigned long)nRet);
    bool refused = false;
    if (needsWait) dispatch_group_enter(_turnGroup);   // before the bridge has it: a wait for it may be under way
    if (_handle) {
        bool ok = xm2v_command_buffer_commit(_handle);
        if (!ok) fprintf(stderr, "XCM commit FAILED cb=%p err=%s\n", (__bridge void *)self, xm2v_last_error());
        refused = !ok;
    }
    if (refused) {
        @synchronized(self) {
            [self _releaseStagedReadbacksLocked];
        }
    }
    if (_displayOnly) {
        std::lock_guard<std::mutex> lk(gDisplayFrameLock);
        gDisplayFramePrevious = gDisplayFrameLast;
        gDisplayFrameLast = self;
    }
    BOOL syncCaller = NO;
    @synchronized(self) {
        syncCaller = _syncCallerWillFlush && _hasDirtySync;
    }
    if (needsWait) {
        static dispatch_queue_t waitQ;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ waitQ = dispatch_queue_create("xcm.cb.wait", DISPATCH_QUEUE_CONCURRENT); });
        // What it drew goes back into its IOSurfaces in queue submission order on the queue's serial _flushQ:
        // independent of user completion handlers on _handlerQ, while preventing older frames from overwriting
        // newer IOSurface pixels out of order.
        if (nDirty && !refused && !syncCaller) dispatch_async(_flushQ ?: waitQ, ^{
            if (_handle) xm2v_command_buffer_wait_until_completed(_handle, 0);
            [self _flushIOSurfacesOnce];
        });
        // The waiter goes to its queue's serial dispatch queue, and this runs under the queue's lock (xcmCommit:): the
        // waiters line up in the order the bridge got the command buffers. Metal runs the handlers of a queue's
        // command buffers one at a time, in that order; with every waiter on the concurrent queue two ran at once, or
        // the later one first. One the bridge refused may never be done there: its waiter stays where it was, out of
        // the others' way.
        if (refused) dispatch_group_leave(_turnGroup);
        else if (nSched) [(id<XcmCommandLine>)_queue xcmScheduledLater:self];
        dispatch_async(refused ? waitQ : _handlerQ, ^{
            if (!refused) tXcmHandlerLine = (__bridge void *)_handlerQ;
            if (_handle) {
                bool wok = xm2v_command_buffer_wait_until_completed(_handle, 0);
                uint32_t st = xm2v_command_buffer_status(_handle);
                if (!wok || xcmTraceOn()) {
                    char ebuf[256] = {};
                    if (!wok) xm2v_command_buffer_error(_handle, ebuf, sizeof(ebuf));
                    fprintf(stderr, "XCM cb-done cb=%p wok=%d status=%u err=%s\n",
                            (__bridge void *)self, wok, st, ebuf[0] ? ebuf : (wok ? "ok" : xm2v_last_error()));
                }
            }
            [self _flushIOSurfacesOnce];
            if (!refused) [(id<XcmCommandLine>)_queue xcmRunScheduledThrough:self];
            [self _fireHandlersOnce];
            [self _releaseRetainedResourcesOnce];
            if (!refused) { tXcmHandlerLine = nullptr; dispatch_group_leave(_turnGroup); }
        });
    }
}
- (BOOL)commitAndWaitUntilSubmitted {
    @synchronized(self) {
        _syncCallerWillFlush = YES;
    }
    [self commit];
    // OpenGL flushes to a composited drawable IOSurface and immediately calls SLSFlushSurface so
    // WindowServer composites the new frame; wait only when a non-display, non-skipped dirty
    // IOSurface actually needs pixels landed in CPU memory before returning.
    BOOL needSync = NO;
    @synchronized(self) {
        if (!_committed) {
            _syncCallerWillFlush = NO;
        } else {
            needSync = _hasDirtySync;
        }
    }
    if (needSync) {
        [self waitForSurfaces];
    }
    return YES;
}
- (void)commitAndHold {
    [self commit];
}
// WindowServer asks this of each frame before it swaps the framebuffer. A frame that draws nothing but framebuffers the
// display waits for is scheduled once committed; it waits for the frame before it instead, so that the frames in flight
// stay at two. Anything else that draws a surface is still waited for to the end: its reader may be another process,
// which has only the surface's memory.
- (void)waitUntilScheduled {
    BOOL displayOnly = NO, turn = NO;
    @synchronized(self) {
        displayOnly = _committed && _displayOnly;
        turn = _hasTurn;
    }
    if (displayOnly) {
        XcmCommandBuffer *previous = nil;
        {
            std::lock_guard<std::mutex> lk(gDisplayFrameLock);
            if (gDisplayFrameLast == self) previous = gDisplayFramePrevious;
        }
        if (previous) [previous waitUntilCompleted];
        return;
    }
    if (!turn || tXcmHandlerLine == (__bridge void *)_handlerQ) { [self waitUntilCompleted]; return; }   // as it always was
    [self waitForSurfaces];
    // On Metal a command buffer is scheduled, and its scheduled handlers run, well before the one before it completes:
    // its waitUntilScheduled does not wait for that one's completed handlers (one of which may need this very thread).
    // Here the scheduled handlers run at completion, in the same line; so where their turn has not come, they run from
    // here, those of the command buffers before it first. They may then overlap a completed handler still under way.
    [(id<XcmCommandLine>)_queue xcmRunScheduledThrough:self];
}
- (void)waitForSurfaces {   // it is done and what it drew is in its IOSurfaces
    // Committed behind one enqueued before it: the bridge gets it at that one's commit.
    dispatch_group_wait(_lineGroup, DISPATCH_TIME_FOREVER);
    if (_handle) xm2v_command_buffer_wait_until_completed(_handle, 0);
    [self _flushIOSurfacesOnce];
}
- (void)forceFlushAllSurfaces {
    [self waitForSurfaces];
    [self _flushSkippedGLDrawablesOnce];
}
- (void)waitUntilCompleted {
    [self waitForSurfaces];
    // Metal's wait returns once the completed handlers ran, and they have their turn on the queue's dispatch queue
    // (commitNow): run from here they would jump the line. In one of that queue's own handlers the turn cannot come
    // while it waits (Metal's wait never returns there): there, and for one without a waiter, they run here as before.
    if (tXcmHandlerLine != (__bridge void *)_handlerQ) dispatch_group_wait(_turnGroup, DISPATCH_TIME_FOREVER);
    [(id<XcmCommandLine>)_queue xcmRunScheduledThrough:self];
    [self _fireHandlersOnce];
    [self _releaseRetainedResourcesOnce];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoder {
    if (!_handle) return nil;
    Xm2vComputeEncoder *eh = xm2v_compute_encoder_new(_handle);
    if (xcmTraceOn()) fprintf(stderr, "XCM computeCommandEncoder -> %p\n", (void *)eh);
    return eh ? (id<MTLComputeCommandEncoder>)[[XcmComputeEncoder alloc] initWithHandle:eh device:_device commandBuffer:self] : nil;
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:(MTLDispatchType)dispatchType {
    (void)dispatchType;
    return [self computeCommandEncoder];
}
// A pass descriptor adds counter sampling, which this device does not offer, and the dispatch type: the plain encoder.
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)desc {
    (void)desc;
    return [self computeCommandEncoder];
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)desc {
    (void)desc;
    return [self blitCommandEncoder];
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)desc {
    if (!_handle || !desc) return nil;
    Xm2vRenderPassDesc rd = {};
    rd.color_attachment_count = 8;
    // One attachment; NO where it has no texture of this device
    auto attach = [&](MTLRenderPassAttachmentDescriptor *a, Xm2vRenderPassAttachment &out) -> BOOL {
        if (!a || !a.texture || ![a.texture isKindOfClass:[XcmTexture class]]) return NO;
        XcmTexture *xt = (XcmTexture *)a.texture;
        [self retainResource:xt];
        if (a.loadAction == MTLLoadActionLoad || (xt->_iosurface && a.loadAction != MTLLoadActionClear))
            [xt syncFromIOSurfaceIfNeeded];
        if (xt->_iosurface && a.storeAction != MTLStoreActionDontCare) [self markDirtyIOSurfaceTexture:xt];
        out.texture = xt->_handle;
        out.level = a.level;
        out.slice = a.slice;
        out.depth_plane = a.depthPlane;
        if (a.resolveTexture && [a.resolveTexture isKindOfClass:[XcmTexture class]]) {
            XcmTexture *rt = (XcmTexture *)a.resolveTexture;
            [self retainResource:rt];
            if (rt->_iosurface) {
                [rt syncFromIOSurfaceIfNeeded];   // the pass may cover a part; the write-back covers all
                [self markDirtyIOSurfaceTexture:rt];
            }
            out.resolve_texture = rt->_handle;
            out.resolve_level = a.resolveLevel;
            out.resolve_slice = a.resolveSlice;
            out.resolve_depth_plane = a.resolveDepthPlane;
        }
        out.load_action = (uint64_t)a.loadAction;
        out.store_action = (uint64_t)a.storeAction;
        out.store_action_options = (uint64_t)a.storeActionOptions;
        return YES;
    };
    for (int i = 0; i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *ca = desc.colorAttachments[i];
        if (attach(ca, rd.color_attachments[i].at)) {
            rd.color_attachments[i].clear_r = ca.clearColor.red;
            rd.color_attachments[i].clear_g = ca.clearColor.green;
            rd.color_attachments[i].clear_b = ca.clearColor.blue;
            rd.color_attachments[i].clear_a = ca.clearColor.alpha;
        }
    }
    if (attach(desc.depthAttachment, rd.depth)) {
        rd.clear_depth = desc.depthAttachment.clearDepth;
        rd.depth_resolve_filter = (uint64_t)desc.depthAttachment.depthResolveFilter;
    }
    if (attach(desc.stencilAttachment, rd.stencil)) {
        rd.clear_stencil = desc.stencilAttachment.clearStencil;
        rd.stencil_resolve_filter = (uint64_t)desc.stencilAttachment.stencilResolveFilter;
    }
    if (desc.visibilityResultBuffer && [(id)desc.visibilityResultBuffer isKindOfClass:[XcmBuffer class]]) {
        [self retainResource:desc.visibilityResultBuffer];
        [self markGPUWrittenBuffer:(XcmBuffer *)desc.visibilityResultBuffer];
        rd.visibility_result_buffer = ((XcmBuffer *)desc.visibilityResultBuffer)->_handle;
    }
    rd.render_target_array_length = desc.renderTargetArrayLength;
    rd.render_target_width = desc.renderTargetWidth;
    rd.render_target_height = desc.renderTargetHeight;
    rd.default_raster_sample_count = desc.defaultRasterSampleCount;
    Xm2vRenderEncoder *eh = xm2v_render_encoder_new(_handle, &rd);
    if (!eh) fprintf(stderr, "XCM renderCommandEncoderWithDescriptor FAILED: %s\n", xm2v_last_error());
    if (xcmTraceOn()) {
        MTLRenderPassColorAttachmentDescriptor *ca0 = desc.colorAttachments[0];
        id t0 = ca0 ? ca0.texture : nil;
        fprintf(stderr, "XCM renderEncoder -> %p c0=%p(%lux%lu load=%lu store=%lu clear=%.2f,%.2f,%.2f,%.2f) d=%p s=%p\n",
                (void *)eh, (__bridge void *)t0,
                t0 ? (unsigned long)[t0 width] : 0ul, t0 ? (unsigned long)[t0 height] : 0ul,
                ca0 ? (unsigned long)ca0.loadAction : 0ul, ca0 ? (unsigned long)ca0.storeAction : 0ul,
                ca0 ? ca0.clearColor.red : 0.0, ca0 ? ca0.clearColor.green : 0.0,
                ca0 ? ca0.clearColor.blue : 0.0, ca0 ? ca0.clearColor.alpha : 0.0, (__bridge void *)desc.depthAttachment.texture, (__bridge void *)desc.stencilAttachment.texture);
    }
    return eh ? (id<MTLRenderCommandEncoder>)[[XcmRenderEncoder alloc] initWithHandle:eh device:_device commandBuffer:self] : nil;
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder {
    if (!_handle) return nil;
    Xm2vBlitEncoder *eh = xm2v_blit_encoder_new(_handle);
    return eh ? (id<MTLBlitCommandEncoder>)[[XcmBlitEncoder alloc] initWithHandle:eh device:_device commandBuffer:self] : nil;
}
- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value {
    if (!_handle || !event) return;
    [self retainResource:event];
    if ([event isKindOfClass:[XcmSharedEvent class]]) {
        if (!xm2v_command_buffer_encode_signal_shared_event(_handle, ((XcmSharedEvent *)event)->_handle, value))
            os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: encodeSignalEvent(shared) failed: %{public}s", xm2v_last_error() ?: "?");
    } else if ([event isKindOfClass:[XcmEvent class]]) {
        if (!xm2v_command_buffer_encode_signal_event(_handle, ((XcmEvent *)event)->_handle, value))
            os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: encodeSignalEvent failed: %{public}s", xm2v_last_error() ?: "?");
    }
}
- (void)encodeSignalEventScheduled:(id<MTLEvent>)event value:(uint64_t)value {
    if (!_handle || !event) return;
    [self retainResource:event];
    if ([event isKindOfClass:[XcmSharedEvent class]]) {
        xm2v_command_buffer_encode_signal_shared_event_scheduled(_handle, ((XcmSharedEvent *)event)->_handle, value);
    } else if ([event isKindOfClass:[XcmEvent class]]) {
        xm2v_command_buffer_encode_signal_event_scheduled(_handle, ((XcmEvent *)event)->_handle, value);
    }
}
- (void)encodeWaitForEvent:(id<MTLEvent>)event value:(uint64_t)value {
    if (!_handle || !event) return;
    [self retainResource:event];
    if ([event isKindOfClass:[XcmSharedEvent class]]) {
        if (!xm2v_command_buffer_encode_wait_shared_event(_handle, ((XcmSharedEvent *)event)->_handle, value))
            os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: encodeWaitForEvent(shared) failed: %{public}s", xm2v_last_error() ?: "?");
    } else if ([event isKindOfClass:[XcmEvent class]]) {
        if (!xm2v_command_buffer_encode_wait_event(_handle, ((XcmEvent *)event)->_handle, value))
            os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: encodeWaitForEvent failed: %{public}s", xm2v_last_error() ?: "?");
    }
}
// Metal presents a drawable when its command buffer is scheduled. The scheduled handlers here run at completion, after
// the texture went back into the drawable's IOSurface (_flushIOSurfacesOnce): the first moment its pixels can be shown.
- (void)presentDrawable:(id<MTLDrawable>)drawable {
    [self addScheduledHandler:^(id<MTLCommandBuffer>) { [drawable present]; }];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)presentationTime {
    [self addScheduledHandler:^(id<MTLCommandBuffer>) { [drawable presentAtTime:presentationTime]; }];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable afterMinimumDuration:(CFTimeInterval)duration {
    [self addScheduledHandler:^(id<MTLCommandBuffer>) { [drawable presentAfterMinimumDuration:duration]; }];
}
- (void)pushDebugGroup:(NSString *)string { (void)string; }
- (void)popDebugGroup {}
@end

@implementation XcmObject (Completion)
- (NSArray<XcmCommandBuffer *> *)_xcmSnapshotCmdBufs {
    NSMutableArray<XcmCommandBuffer *> *out = nil;
    os_unfair_lock_lock(&_cbLock);
    for (int i = 0; i < kXcmInlineCmdBufs; i++) {
        XcmCommandBuffer *c = _cmdBufs[i];
        if (c) {
            if (!out) out = [NSMutableArray arrayWithCapacity:kXcmInlineCmdBufs];
            [out addObject:c];
        }
    }
    if (_overflowCmdBufs) {
        NSUInteger cnt = _overflowCmdBufs.count;
        for (NSUInteger i = 0; i < cnt; i++) {
            XcmCommandBuffer *c = (__bridge XcmCommandBuffer *)[_overflowCmdBufs pointerAtIndex:i];
            if (c) {
                if (!out) out = [NSMutableArray arrayWithCapacity:cnt];
                [out addObject:c];
            }
        }
    }
    os_unfair_lock_unlock(&_cbLock);
    return out;
}
- (void)_xcmPruneCompleted:(NSSet<XcmCommandBuffer *> *)done {
    if (!done.count) return;
    os_unfair_lock_lock(&_cbLock);
    for (int i = 0; i < kXcmInlineCmdBufs; i++) {
        XcmCommandBuffer *c = _cmdBufs[i];
        if (!c || [done containsObject:c]) _cmdBufs[i] = nil;
    }
    if (_overflowCmdBufs) {
        for (NSInteger i = (NSInteger)_overflowCmdBufs.count - 1; i >= 0; i--) {
            XcmCommandBuffer *c = (__bridge XcmCommandBuffer *)[_overflowCmdBufs pointerAtIndex:(NSUInteger)i];
            if (!c || [done containsObject:c]) [_overflowCmdBufs removePointerAtIndex:(NSUInteger)i];
        }
        if (_overflowCmdBufs.count == 0) _overflowCmdBufs = nil;
    }
    os_unfair_lock_unlock(&_cbLock);
}
- (void)xcmNoteCommandBuffer:(XcmCommandBuffer *)cb {
    if (!cb) return;
    // Fast path: already tracked or free inline slot available.
    os_unfair_lock_lock(&_cbLock);
    int freeIdx = -1;
    for (int i = 0; i < kXcmInlineCmdBufs; i++) {
        XcmCommandBuffer *c = _cmdBufs[i];
        if (c == cb) { os_unfair_lock_unlock(&_cbLock); return; }
        if (!c && freeIdx < 0) freeIdx = i;
    }
    if (_overflowCmdBufs) {
        NSUInteger cnt = _overflowCmdBufs.count;
        for (NSUInteger i = 0; i < cnt; i++) {
            if ((__bridge XcmCommandBuffer *)[_overflowCmdBufs pointerAtIndex:i] == cb) {
                os_unfair_lock_unlock(&_cbLock);
                return;
            }
        }
    }
    if (freeIdx >= 0) {
        _cmdBufs[freeIdx] = cb;
        os_unfair_lock_unlock(&_cbLock);
        return;
    }
    os_unfair_lock_unlock(&_cbLock);

    // Slow path: prune completed CBs outside _cbLock to avoid lock nesting with _queue.
    NSArray<XcmCommandBuffer *> *snap = [self _xcmSnapshotCmdBufs];
    NSMutableSet<XcmCommandBuffer *> *done = nil;
    for (XcmCommandBuffer *c in snap) {
        if ([c status] >= MTLCommandBufferStatusCompleted) {
            if (!done) done = [NSMutableSet set];
            [done addObject:c];
        }
    }
    os_unfair_lock_lock(&_cbLock);
    freeIdx = -1;
    for (int i = 0; i < kXcmInlineCmdBufs; i++) {
        XcmCommandBuffer *c = _cmdBufs[i];
        if (c == cb) { os_unfair_lock_unlock(&_cbLock); return; }
        if (!c || (done && [done containsObject:c])) {
            _cmdBufs[i] = nil;
            if (freeIdx < 0) freeIdx = i;
        }
    }
    if (_overflowCmdBufs) {
        for (NSInteger i = (NSInteger)_overflowCmdBufs.count - 1; i >= 0; i--) {
            XcmCommandBuffer *c = (__bridge XcmCommandBuffer *)[_overflowCmdBufs pointerAtIndex:(NSUInteger)i];
            if (c == cb) { os_unfair_lock_unlock(&_cbLock); return; }
            if (!c || (done && [done containsObject:c])) [_overflowCmdBufs removePointerAtIndex:(NSUInteger)i];
        }
        if (_overflowCmdBufs.count == 0) _overflowCmdBufs = nil;
    }
    if (freeIdx >= 0) {
        _cmdBufs[freeIdx] = cb;
    } else {
        if (!_overflowCmdBufs) _overflowCmdBufs = [NSPointerArray weakObjectsPointerArray];
        [_overflowCmdBufs addPointer:(__bridge void *)cb];
    }
    os_unfair_lock_unlock(&_cbLock);
}
- (BOOL)isComplete {
    NSArray<XcmCommandBuffer *> *snap = [self _xcmSnapshotCmdBufs];
    if (!snap.count) return YES;
    NSMutableSet<XcmCommandBuffer *> *done = nil;
    BOOL complete = YES;
    for (XcmCommandBuffer *cb in snap) {
        MTLCommandBufferStatus st = [cb status];
        if (st >= MTLCommandBufferStatusCommitted && st < MTLCommandBufferStatusCompleted) {
            complete = NO;
            break;
        }
        if (st >= MTLCommandBufferStatusCompleted) {
            if (!done) done = [NSMutableSet setWithCapacity:snap.count];
            [done addObject:cb];
        }
    }
    if (done.count) [self _xcmPruneCompleted:done];
    return complete;
}
- (BOOL)isWriteComplete { return [self isComplete]; }
- (void)waitUntilComplete {
    NSArray<XcmCommandBuffer *> *snap = [self _xcmSnapshotCmdBufs];
    if (!snap.count) return;
    NSMutableSet<XcmCommandBuffer *> *done = nil;
    for (XcmCommandBuffer *cb in snap) {
        MTLCommandBufferStatus st = [cb status];
        if (st >= MTLCommandBufferStatusCommitted && st < MTLCommandBufferStatusCompleted) {
            [cb waitUntilCompleted];
            st = [cb status];
        }
        if (st >= MTLCommandBufferStatusCompleted) {
            if (!done) done = [NSMutableSet setWithCapacity:snap.count];
            [done addObject:cb];
        }
    }
    if (done.count) [self _xcmPruneCompleted:done];
}
- (BOOL)xcmHasPendingOrActiveCB {
    NSArray<XcmCommandBuffer *> *snap = [self _xcmSnapshotCmdBufs];
    if (!snap.count) return NO;
    NSMutableSet<XcmCommandBuffer *> *done = nil;
    BOOL active = NO;
    for (XcmCommandBuffer *cb in snap) {
        MTLCommandBufferStatus st = [cb status];
        if (st < MTLCommandBufferStatusCompleted) {
            active = YES;
            break;
        }
        if (!done) done = [NSMutableSet setWithCapacity:snap.count];
        [done addObject:cb];
    }
    if (done.count) [self _xcmPruneCompleted:done];
    return active;
}
- (void)xcmWaitUntilCompleteForFallbackExcept:(XcmCommandBuffer *)skipCb {
    NSArray<XcmCommandBuffer *> *snap = [self _xcmSnapshotCmdBufs];
    if (!snap.count) return;
    for (XcmCommandBuffer *cb in snap) {
        if (cb == skipCb || !cb->_handle) continue;
        MTLCommandBufferStatus st = [cb status];
        if (st >= MTLCommandBufferStatusCommitted && st < MTLCommandBufferStatusCompleted) {
            [cb waitForSurfaces];
        }
    }
}
@end

@interface XcmQueue : XcmObject {
@public
    Xm2vQueue *_handle;
    id _device;
    NSUInteger _gpuPriority;
    NSUInteger _bgGpuPriority;
    dispatch_queue_t _submissionQueue;
    dispatch_queue_t _completionQueue;
    dispatch_queue_t _handlerQ;   // serial: the waiters of its command buffers, in commit order
    dispatch_queue_t _flushQ;     // serial: wait + flush IOSurfaces of its command buffers, in commit order
    NSMutableArray<XcmCommandBuffer *> *_schedLine;   // those whose scheduled handlers have not run, in that order
    uint64_t _commits;
    NSMutableArray<XcmCommandBuffer *> *_line;
}
- (instancetype)initWithHandle:(Xm2vQueue *)h device:(id)dev;
@end

@implementation XcmQueue
- (instancetype)initWithHandle:(Xm2vQueue *)h device:(id)dev {
    if ((self = [super init])) {
        _handle = h; _device = dev; _gpuPriority = 1; _bgGpuPriority = 2;
        _handlerQ = dispatch_queue_create("xcm.cb.handlers", DISPATCH_QUEUE_SERIAL);
        _flushQ = dispatch_queue_create("xcm.cb.flush", DISPATCH_QUEUE_SERIAL);
        _schedLine = [NSMutableArray array];
        _line = [NSMutableArray array];
    }
    return self;
}
- (void)dealloc { if (_handle) { xm2v_queue_release(_handle); _handle = nullptr; } }
- (id<MTLDevice>)device { return _device; }
// Metal runs a queue's command buffers in the order they were enqueued (a commit enqueues one that was not), whatever
// the order of their commits. The bridge has no enqueue and runs them in commit order, so each waits in line here until
// every one before it is committed. One enqueued and never committed holds up all behind it, as on Metal.
- (void)xcmEnqueue:(XcmCommandBuffer *)cb {
    @synchronized(self) {
        if (!cb->_inLine && !cb->_wantsCommit) { cb->_inLine = YES; [_line addObject:cb]; }
    }
}
- (void)xcmCommit:(XcmCommandBuffer *)cb {
    static std::atomic<uint64_t> gNextFlushSerial{1};
    @synchronized(self) {
        if (cb->_wantsCommit) return;
        cb->_wantsCommit = YES;
        dispatch_group_enter(cb->_lineGroup);
        if (!cb->_inLine) { cb->_inLine = YES; [_line addObject:cb]; }
        while (_line.count && _line[0]->_wantsCommit) {
            XcmCommandBuffer *head = _line[0];
            [_line removeObjectAtIndex:0];
            head->_inLine = NO;
            @synchronized(head) {
                head->_serial = ++_commits;
                head->_flushSerial = gNextFlushSerial.fetch_add(1, std::memory_order_relaxed);
            }
            [head commitNow];
            dispatch_group_leave(head->_lineGroup);
        }
    }
}
// The scheduled handlers of the queue's command buffers run in commit order, each when its command buffer is done: from
// the waiter in its turn, or before that from a thread in waitUntilScheduled. Whoever comes takes them from the head,
// up to the command buffer it comes for (which need not have any itself).
- (void)xcmScheduledLater:(XcmCommandBuffer *)cb {
    @synchronized(_schedLine) { [_schedLine addObject:cb]; }
}
- (void)xcmRunScheduledThrough:(XcmCommandBuffer *)cb {
    uint64_t last = 0, serial = 0;
    @synchronized(cb) { last = cb->_serial; }
    for (;;) {
        XcmCommandBuffer *head = nil;
        @synchronized(_schedLine) { head = _schedLine.firstObject; }
        if (!head) return;
        @synchronized(head) { serial = head->_serial; }
        if (serial > last) return;
        [head waitForSurfaces];
        [head _fireScheduledOnce];
        @synchronized(_schedLine) {
            if (_schedLine.firstObject == head) [_schedLine removeObjectAtIndex:0];
        }
    }
}
- (void)setSubmissionQueue:(dispatch_queue_t)q { _submissionQueue = q; }
- (void)setCompletionQueue:(dispatch_queue_t)q { _completionQueue = q; }
- (NSUInteger)getGPUPriority { return _gpuPriority; }
- (NSUInteger)getBackgroundGPUPriority { return _bgGpuPriority; }
- (BOOL)setGPUPriority:(NSUInteger)p { _gpuPriority = p; return YES; }
- (BOOL)setGPUPriority:(NSUInteger)p offset:(unsigned short)o { (void)o; _gpuPriority = p; return YES; }
- (BOOL)setBackgroundGPUPriority:(NSUInteger)p { _bgGpuPriority = p; return YES; }
- (BOOL)setBackgroundGPUPriority:(NSUInteger)p offset:(unsigned short)o { (void)o; _bgGpuPriority = p; return YES; }
- (BOOL)_setGPUPriority:(NSUInteger)p backgroundPriority:(NSUInteger)b { _gpuPriority = p; _bgGpuPriority = b; return YES; }
- (id<MTLCommandBuffer>)commandBuffer {
    if (!_handle) return nil;
    Xm2vCommandBuffer *cb = xm2v_command_buffer_new(_handle);
    XcmCommandBuffer *out = cb ? [[XcmCommandBuffer alloc] initWithHandle:cb device:_device queue:self] : nil;
    if (out) {
        out->_handlerQ = _handlerQ;
        out->_flushQ = _flushQ;
    }
    return (id<MTLCommandBuffer>)out;
}
- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences { return [self commandBuffer]; }
- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)desc {
    (void)desc;
    return [self commandBuffer];
}
@end

/* ======================== Dynamic _MTLDevice Subclass ======================== */

// The bridge's device. A process that finds what the device can do in the registry (XcmCaps, below) gets its Metal device
// at once and opens this one behind it, on another thread: whoever needs the handle first waits for it there. Metal
// makes the device while the application's first window waits for it, and what the open takes (a Vulkan instance and
// a device made on the host: 0.6 s on an NVIDIA host) is time the main thread has work for. An open that fails there
// ends the process (initWithAcceleratorPort).
static Xm2vDevice *gXm2vDeviceOpened = nullptr;
static std::atomic<bool> gDeviceOpening{false};
static dispatch_group_t gDeviceOpenGroup;
static Xm2vDevice *xcmDeviceHandle() {
    if (__builtin_expect(gDeviceOpening.load(std::memory_order_acquire), 0))
        dispatch_group_wait(gDeviceOpenGroup, DISPATCH_TIME_FOREVER);
    return gXm2vDeviceOpened;
}
#define gXm2vDevice xcmDeviceHandle()

// What Metal asks of a device before it draws with it. The first process that opens the GPU after a boot (WindowServer)
// leaves this on the accelerator's registry entry (kexts/XnuDrm: the property "XnuMetalCaps", written once), and later
// processes answer from it while their own device is still opening. In memory only: a new boot asks the device again.
struct XcmCaps {
    uint32_t magic, version;            // 'XCAP', 1
    char backend[16];                   // "venus": the driver the answers are of
    char name[128];
    uint64_t maxBufferLength, threads[3];
    uint32_t nFamilies, pad;
    struct { int64_t family; uint64_t yes; } families[32];
};
static const uint32_t kXcmCapsMagic = 0x58434150, kXcmCapsVersion = 1;
static const int64_t kXcmCapsFamilies[] = { 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1009, 1010,   // Apple1..
                                            2001, 2002, 3001, 3002, 3003, 4001, 4002, 5001, 5002 };  // Mac, Common, MacCatalyst, Metal3, Metal4
static XcmCaps gCaps;
static bool gCapsKnown;     // set before the device object is made, never changed after
static uint64_t gRegistryID = 0x584e554350550001ULL;
static id gSingletonDevice = nil;

static Xm2vBuffer *xcmAllocSharedReadbackBuffer(size_t len) {
    if (!gXm2vDevice || len == 0) return nullptr;
    return xm2v_buffer_new(gXm2vDevice, len, MTLResourceStorageModeShared, nullptr);
}

static NSString *xcmDev_name(id, SEL) {
    char buf[256] = {};
    if (gCapsKnown && gCaps.name[0]) return [NSString stringWithUTF8String:gCaps.name];
    if (gXm2vDevice && xm2v_device_name(gXm2vDevice, buf, sizeof(buf)) > 0)
        return [NSString stringWithUTF8String:buf];
    return @"XnuMetal";
}
static NSString *xcmDev_vendorName(id self, SEL _cmd) {
    NSString *n = xcmDev_name(self, _cmd);
    if ([n rangeOfString:@"NVIDIA" options:NSCaseInsensitiveSearch].location != NSNotFound) return @"NVIDIA";
    if ([n rangeOfString:@"AMD" options:NSCaseInsensitiveSearch].location != NSNotFound) return @"AMD";
    if ([n rangeOfString:@"Intel" options:NSCaseInsensitiveSearch].location != NSNotFound) return @"Intel";
    // Fallback (e.g. llvmpipe / generic Virtio-GPU) must match AMD/NVIDIA/Intel so
    // AppleMetalOpenGLRenderer's GLDDeviceRec::initWithDisplayMask does not abort with "Unknown GPU!!".
    return @"NVIDIA";
}
static uint64_t xcmDev_registryID(id, SEL) { return gRegistryID; }
static BOOL xcmDev_isLowPower(id, SEL) { return NO; }
static BOOL xcmDev_isHeadless(id, SEL) { return NO; }
static BOOL xcmDev_isRemovable(id, SEL) { return NO; }
static BOOL xcmDev_hasUnifiedMemory(id, SEL) { return YES; }
static NSUInteger xcmDev_maxBufferLength(id, SEL) {
    if (gCapsKnown) return (NSUInteger)gCaps.maxBufferLength;
    return gXm2vDevice ? (NSUInteger)xm2v_device_max_buffer_length(gXm2vDevice) : (256 * 1024 * 1024);
}
static MTLSize xcmDev_maxThreadsPerThreadgroup(id, SEL) {
    uint64_t v[3] = {256, 256, 256};
    if (gCapsKnown) memcpy(v, gCaps.threads, sizeof(v));
    else if (gXm2vDevice) xm2v_device_max_threads_per_threadgroup(gXm2vDevice, v);
    return MTLSizeMake((NSUInteger)v[0], (NSUInteger)v[1], (NSUInteger)v[2]);
}
static NSUInteger xcmDev_maxTex2D(id, SEL) { return 16384; }
static NSUInteger xcmDev_maxTex3D(id, SEL) { return 2048; }
static NSUInteger xcmDev_maxTexLayers(id, SEL) { return 2048; }
static NSUInteger xcmDev_maxColorAtt(id, SEL) { return 8; }
static NSUInteger xcmDev_maxTGMem(id, SEL) { return 32768; }
static NSUInteger xcmDev_minLinearAlign(id, SEL, MTLPixelFormat) { return 16; }
static NSUInteger xcmDev_minTileAlign(id, SEL, MTLPixelFormat) { return 16; }
static NSUInteger xcmDev_align16(id, SEL) { return 16; }
static NSUInteger xcmDev_rwTexTier(id, SEL) { return MTLReadWriteTextureTier2; }
static BOOL xcmDev_yes(id, SEL) { return YES; }
// The device's own answer: the counts its textures take as render targets and as multisample textures in a shader
static BOOL xcmDev_supportsSampleCount(id, SEL, NSUInteger c) {
    return gXm2vDevice && xm2v_device_supports_texture_sample_count(gXm2vDevice, c);
}
static BOOL xcmDev_supportsFeatureSet(id, SEL, NSUInteger) { return YES; }
// A device's families do not change, and the bridge audits its whole format table to answer for one. Metal asks
// several times for every MTLPixelFormatGetInfoForDevice, which CoreAnimation calls for each surface it makes: half of
// WindowServer's time in a display update went there. Each answer is kept (per device, a handful of families).
static bool xcmBridgeSupportsFamily(int64_t family) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static const void *dev;
    static struct { int64_t family; bool yes; } known[32];
    static unsigned n;
    if (gCapsKnown) {
        for (uint32_t i = 0; i < gCaps.nFamilies; i++) if (gCaps.families[i].family == family) return gCaps.families[i].yes != 0;
    }
    const void *d = gXm2vDevice;
    if (!d) return false;
    os_unfair_lock_lock(&lock);
    if (dev != d) { dev = d; n = 0; }
    for (unsigned i = 0; i < n; i++) {
        if (known[i].family == family) { bool yes = known[i].yes; os_unfair_lock_unlock(&lock); return yes; }
    }
    os_unfair_lock_unlock(&lock);
    bool yes = xm2v_device_supports_family(gXm2vDevice, family);
    os_unfair_lock_lock(&lock);
    if (dev == d && n < sizeof(known) / sizeof(known[0])) { known[n].family = family; known[n].yes = yes; n++; }
    os_unfair_lock_unlock(&lock);
    return yes;
}
static BOOL xcmDev_supportsFamily(id, SEL, MTLGPUFamily family) {
    if (xcmBridgeSupportsFamily((int64_t)family)) return YES;
    // Report Apple1/Apple2, Mac1/Mac2, Common1..3 so QuartzCore enables framebuffer fetch (programmable blending)
    // and standard macOS/Apple GPU paths that lavapipe + metal2vulkan support.
    switch ((int64_t)family) {
        case 1001: case 1002:             // MTLGPUFamilyApple1..Apple2
        case 2001: case 2002:             // MTLGPUFamilyMac1..Mac2
        case 3001: case 3002: case 3003:  // MTLGPUFamilyCommon1..Common3
            return YES;
        default:
            return NO;
    }
}

static id xcmDev_newCommandQueue(id self, SEL) NS_RETURNS_RETAINED;
static id xcmDev_newCommandQueueMax(id self, SEL, NSUInteger) NS_RETURNS_RETAINED;
static id xcmDev_newBufferLen(id self, SEL, NSUInteger, MTLResourceOptions) NS_RETURNS_RETAINED;
static id xcmDev_newBufferBytes(id self, SEL, const void *, NSUInteger, MTLResourceOptions) NS_RETURNS_RETAINED;
static id xcmDev_newBufferNoCopy(id self, SEL, void *, NSUInteger, MTLResourceOptions, void (^)(void *, NSUInteger)) NS_RETURNS_RETAINED;
static id xcmDev_newTexture(id self, SEL, MTLTextureDescriptor *) NS_RETURNS_RETAINED;
static id xcmDev_newTextureIOSurface(id self, SEL, MTLTextureDescriptor *, IOSurfaceRef, NSUInteger) NS_RETURNS_RETAINED;
static id xcmDev_newTextureIOSurfaceSlice(id self, SEL, MTLTextureDescriptor *, IOSurfaceRef, NSUInteger, NSUInteger) NS_RETURNS_RETAINED;
static id xcmDev_newDefaultLibrary(id self, SEL) NS_RETURNS_RETAINED;
static id xcmDev_newDefaultLibraryWithBundle(id self, SEL, NSBundle *, NSError **) NS_RETURNS_RETAINED;
static id xcmDev_newLibraryWithSource(id self, SEL, NSString *, MTLCompileOptions *, NSError **) NS_RETURNS_RETAINED;
static id xcmDev_newLibraryWithData(id self, SEL, dispatch_data_t, NSError **) NS_RETURNS_RETAINED;
static id xcmDev_newLibraryWithURL(id self, SEL, NSURL *, NSError **) NS_RETURNS_RETAINED;
static id xcmDev_newLibraryWithFile(id self, SEL, NSString *, NSError **) NS_RETURNS_RETAINED;
static id xcmDev_newLibraryWithStitched(id self, SEL, MTLStitchedLibraryDescriptor *, NSError **) NS_RETURNS_RETAINED;
static id xcmDev_newLibraryWithStitchedArchive(id self, SEL, MTLStitchedLibraryDescriptor *, id, NSError **) NS_RETURNS_RETAINED;
static id xcmDev_newComputePSO(id self, SEL, id<MTLFunction>, NSError **) NS_RETURNS_RETAINED;
static id xcmDev_newComputePSOOpts(id self, SEL, id<MTLFunction>, MTLPipelineOption, MTLComputePipelineReflection **, NSError **) NS_RETURNS_RETAINED;
static id xcmDev_newComputePSODesc(id self, SEL, MTLComputePipelineDescriptor *, MTLPipelineOption, MTLComputePipelineReflection **, NSError **) NS_RETURNS_RETAINED;
static id xcmDev_newRenderPSO(id self, SEL, MTLRenderPipelineDescriptor *, NSError **) NS_RETURNS_RETAINED;
static id xcmDev_newRenderPSOOpts(id self, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption, MTLRenderPipelineReflection **, NSError **) NS_RETURNS_RETAINED;
static id xcmDev_newFunctionWithGLCoreIR(id self, SEL, void *, dispatch_data_t, NSUInteger) NS_RETURNS_RETAINED;
static id xcmDev_newGLDrawable(id self, SEL) NS_RETURNS_RETAINED;
static id xcmDev_newSampler(id self, SEL, MTLSamplerDescriptor *) NS_RETURNS_RETAINED;
static id xcmDev_newDepthStencil(id self, SEL, MTLDepthStencilDescriptor *) NS_RETURNS_RETAINED;
static id xcmDev_newEvent(id self, SEL) NS_RETURNS_RETAINED;
static id xcmDev_newSharedEvent(id self, SEL) NS_RETURNS_RETAINED;
static id xcmDev_newSharedEventOpts(id self, SEL, NSUInteger) NS_RETURNS_RETAINED;
static id xcmDev_newSharedEventWithHandle(id self, SEL, MTLSharedEventHandle *) NS_RETURNS_RETAINED;
static id xcmDev_newFence(id self, SEL) NS_RETURNS_RETAINED;
static id xcmDev_newHeap(id self, SEL, MTLHeapDescriptor *) NS_RETURNS_RETAINED;

static id xcmDev_newCommandQueue(id self, SEL) {
    if (!gXm2vDevice) return nil;
    Xm2vQueue *q = xm2v_queue_new(gXm2vDevice);
    return q ? [[XcmQueue alloc] initWithHandle:q device:self] : nil;
}
static id xcmDev_newCommandQueueMax(id self, SEL, NSUInteger) {
    return xcmDev_newCommandQueue(self, nullptr);
}
// The descriptor's command buffer limit and log state have no counterpart in the bridge, as the count above has none.
static id xcmDev_newCommandQueueDesc(id self, SEL, id) NS_RETURNS_RETAINED;
static id xcmDev_newCommandQueueDesc(id self, SEL, id) {
    return xcmDev_newCommandQueue(self, nullptr);
}
static id xcmDev_newBufferLen(id self, SEL, NSUInteger length, MTLResourceOptions opts) {
    if (!gXm2vDevice || length == 0) return nil;
    Xm2vBuffer *b = xm2v_buffer_new(gXm2vDevice, length, opts, nullptr);
    if (xcmTraceOn()) fprintf(stderr, "XCM newBufferLen(%lu, 0x%lx) -> %p\n", (unsigned long)length, (unsigned long)opts, (void *)b);
    return b ? [[XcmBuffer alloc] initWithHandle:b device:self options:opts] : nil;
}
static id xcmDev_newBufferBytes(id self, SEL, const void *pointer, NSUInteger length, MTLResourceOptions opts) {
    if (!gXm2vDevice || !pointer || length == 0) return nil;
    Xm2vBuffer *b = xm2v_buffer_new(gXm2vDevice, length, opts, pointer);
    return b ? [[XcmBuffer alloc] initWithHandle:b device:self options:opts] : nil;
}
static void xcmBufferDeallocCallback(void *ptr, uint64_t length, void *ctx) {
    if (!ctx) return;
    void (^block)(void *, NSUInteger) = (__bridge_transfer void (^)(void *, NSUInteger))ctx;
    block(ptr, (NSUInteger)length);
}
static NSDictionary *xcmDev_noCopyStats(id, SEL) {
    return @{
        @"aliased": @(gNoCopyAliased.load(std::memory_order_relaxed)),
        @"fallbackNoDeallocator": @(gNoCopyFallbackNoDeallocator.load(std::memory_order_relaxed)),
        @"fallbackUnaligned": @(gNoCopyFallbackUnaligned.load(std::memory_order_relaxed)),
        @"fallbackReadOnly": @(gNoCopyFallbackReadOnly.load(std::memory_order_relaxed)),
        @"fallbackRemapErr": @(gNoCopyFallbackRemapErr.load(std::memory_order_relaxed)),
        @"commitSyncCopies": @(gNoCopyCommitSyncCopies.load(std::memory_order_relaxed)),
        @"commitSyncBytes": @(gNoCopyCommitSyncBytes.load(std::memory_order_relaxed)),
        @"maxAliasedLen": @(gNoCopyMaxAliasedLen.load(std::memory_order_relaxed)),
        @"maxNoDeallocLen": @(gNoCopyMaxNoDeallocLen.load(std::memory_order_relaxed)),
    };
}
static BOOL xcmTryRemapAlias(void *pointer, NSUInteger length, void *gpuPtr, kern_return_t *outKr, vm_prot_t *outProt) {
    // Under vm16k=1, XnuDrm::doMap uses linux64_drm_map_4k (VM_PROT_NONE vm_map entry + 4 KB pmap PTEs);
    // calling mach_vm_remap(..., VM_FLAGS_OVERWRITE) over it would replace caller memory with ---/--- VM_PROT_NONE.
    if (!gpuPtr || !xcmRangeIsFullyWritable(gpuPtr, length)) {
        if (outKr) *outKr = KERN_PROTECTION_FAILURE;
        if (outProt) *outProt = 0;
        return NO;
    }
    mach_vm_address_t target = (mach_vm_address_t)pointer;
    vm_prot_t curProt = 0, maxProt = 0;
    kern_return_t kr = mach_vm_remap(
        mach_task_self(),
        &target,
        (mach_vm_size_t)length,
        0,
        VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
        mach_task_self(),
        (mach_vm_address_t)gpuPtr,
        FALSE,
        &curProt,
        &maxProt,
        VM_INHERIT_NONE);
    if (outKr) *outKr = kr;
    if (outProt) *outProt = curProt;
    return (kr == KERN_SUCCESS && target == (mach_vm_address_t)pointer && (curProt & VM_PROT_WRITE)) ? YES : NO;
}
static id xcmDev_newBufferNoCopy(id self, SEL, void *pointer, NSUInteger length, MTLResourceOptions opts, void (^deallocator)(void *, NSUInteger)) {
    // Match real macOS Metal: NULL pointer or 0 length returns nil without invoking deallocator.
    if (!gXm2vDevice || !pointer || length == 0) return nil;
    static int sForceNoCopyFallback = -1;
    static std::atomic<int> sGpuPtrRemappable{-1}; // -1 unknown, 0 subpage DRM (no mach_vm_remap), 1 remappable
    if (sForceNoCopyFallback < 0) {
        const char *e = getenv("XNU_CPU_METAL_FORCE_NOCOPY_FALLBACK");
        sForceNoCopyFallback = (e && e[0] && e[0] != '0') ? 1 : 0;
    }
    size_t pageSz = (size_t)vm_page_size;
    bool callerAligned = (pageSz > 0) &&
                         (((uintptr_t)pointer & (pageSz - 1)) == 0) &&
                         ((length & (pageSz - 1)) == 0);
    bool triedAlias = false;
    int writable = -1; // -1 unknown, 0 read-only, 1 writable (avoid duplicate mach_vm_region scans)
    Xm2vBuffer *reusableFallback = nullptr;
    // Only import caller memory directly via VK_EXT_external_memory_host when the
    // caller supplies a deallocator (transferring exclusive ownership until dealloc).
    // With deallocator == nil, callers such as CoreAnimation can unmap `pointer`
    // while in-flight command buffers are still executing in lavapipe (causing
    // EXC_BAD_ACCESS in util_copy_box).
    if (!sForceNoCopyFallback && sGpuPtrRemappable.load(std::memory_order_relaxed) != 0 && deallocator && callerAligned) {
        writable = xcmRangeIsFullyWritable(pointer, length) ? 1 : 0;
        if (writable) {
            triedAlias = true;
            Xm2vBuffer *ab = xm2v_buffer_new_page_aligned(gXm2vDevice, length, opts, pointer);
            if (ab) {
                void *gpuPtr = xm2v_buffer_contents(ab);
                if (gpuPtr && (((uintptr_t)gpuPtr & (pageSz - 1)) == 0)) {
                    kern_return_t kr = KERN_SUCCESS;
                    vm_prot_t curProt = 0;
                    if (xcmTryRemapAlias(pointer, length, gpuPtr, &kr, &curProt)) {
                        sGpuPtrRemappable.store(1, std::memory_order_relaxed);
                        XcmBuffer *buf = [[XcmBuffer alloc] initWithHandle:ab device:self options:opts];
                        if (buf) {
                            buf->_fallbackPtr = pointer;
                            buf->_fallbackLen = length;
                            buf->_fallbackDeallocator = [deallocator copy];
                            buf->_fallbackAliased = YES;
                            xcmAtomicMax(gNoCopyMaxAliasedLen, (uint64_t)length);
                            uint64_t n = gNoCopyAliased.fetch_add(1, std::memory_order_relaxed) + 1;
                            if (n == 1) {
                                os_log_info(OS_LOG_DEFAULT,
                                            "XnuCpuMetal: newBufferWithBytesNoCopy using mach_vm_remap physical-page aliasing (page=%zu)",
                                            pageSz);
                            }
                            xcmMaybeLogNoCopyStats();
                            return buf;
                        }
                    } else if (kr == KERN_PROTECTION_FAILURE) {
                        // Subpage linux64_drm_map_4k backing: release the extra placement buffer cleanly
                        // so xm2v_buffer_new_no_copy_dealloc (CopiedBuffers) can preserve caller `pointer`.
                        sGpuPtrRemappable.store(0, std::memory_order_relaxed);
                        xm2v_buffer_release(ab);
                        ab = nullptr;
                    } else {
                        uint64_t n = gNoCopyFallbackRemapErr.fetch_add(1, std::memory_order_relaxed) + 1;
                        if (n <= 10 || (n % 256) == 0) {
                            os_log_info(OS_LOG_DEFAULT,
                                        "XnuCpuMetal: NoCopy mach_vm_remap failed (kr=%d curProt=0x%x count=%llu ptr=%p len=%lu gpu=%p), using bounded fallback",
                                        kr, curProt, (unsigned long long)n, pointer, (unsigned long)length, gpuPtr);
                        }
                    }
                }
                // Keep `ab` so the fallback path below reuses it instead of doing a second GPU allocation + copy.
                reusableFallback = ab;
            }
        }
    }
    void *ctx = (!sForceNoCopyFallback && deallocator) ? (__bridge_retained void *)[deallocator copy] : nullptr;
    Xm2vBuffer *b = (sForceNoCopyFallback || !deallocator) ? nullptr :
        xm2v_buffer_new_no_copy_dealloc(gXm2vDevice, pointer, length, opts,
                                        ctx ? xcmBufferDeallocCallback : nullptr, ctx);
    if (b) {
        if (reusableFallback) xm2v_buffer_release(reusableFallback);
        return [[XcmBuffer alloc] initWithHandle:b device:self options:opts];
    }
    if (ctx) (void)(__bridge_transfer id)ctx;
    // Only allocate a dedicated Placement heap when aliasing with a deallocator; deallocator == nil
    // never aliases and should sub-allocate from Metal2Vulkan's pooled buffer heap instead of
    // creating a dedicated VkDeviceMemory + DRM blob + kernel pin per buffer.
    b = reusableFallback ? reusableFallback :
        ((deallocator && callerAligned)
            ? xm2v_buffer_new_page_aligned(gXm2vDevice, length, opts, pointer)
            : xm2v_buffer_new(gXm2vDevice, length, opts, pointer));
    if (!b) return nil;
    XcmBuffer *buf = [[XcmBuffer alloc] initWithHandle:b device:self options:opts];
    if (!buf) { xm2v_buffer_release(b); return nil; }
    buf->_fallbackPtr = pointer;
    buf->_fallbackLen = length;
    if (deallocator) buf->_fallbackDeallocator = [deallocator copy];

    // True zero-copy physical-page aliasing: only when caller supplies a deallocator
    // (transferring exclusive VA ownership until dealloc). With deallocator == nil,
    // callers such as CoreAnimation can unmap `pointer` concurrently with async
    // buffer release, which would cause VM_FLAGS_OVERWRITE in dealloc to hit
    // EXC_GUARD / GUARD_TYPE_VIRT_MEMORY / DEALLOC_GAP or clobber a reused VA.
    void *gpuPtr = xm2v_buffer_contents(b);
    bool aligned = callerAligned &&
                   (gpuPtr != nullptr) &&
                   (((uintptr_t)gpuPtr & (pageSz - 1)) == 0);
    if (!deallocator) {
        gNoCopyFallbackNoDeallocator.fetch_add(1, std::memory_order_relaxed);
        xcmAtomicMax(gNoCopyMaxNoDeallocLen, (uint64_t)length);
        if (callerAligned && !xcmRangeIsFullyWritable(pointer, length)) {
            buf->_fallbackReadOnly = YES;
            gNoCopyFallbackReadOnly.fetch_add(1, std::memory_order_relaxed);
        }
        xcmMaybeLogNoCopyStats();
    } else if (!aligned) {
        uint64_t n = gNoCopyFallbackUnaligned.fetch_add(1, std::memory_order_relaxed) + 1;
        if (n <= 5 || (n % 256) == 0) {
            os_log_info(OS_LOG_DEFAULT,
                        "XnuCpuMetal: NoCopy alias skipped (unaligned, count=%llu ptr=%p len=%lu gpu=%p page=%zu)",
                        (unsigned long long)n, pointer, (unsigned long)length, gpuPtr, pageSz);
        }
    } else if (writable == 0 || (writable < 0 && !xcmRangeIsFullyWritable(pointer, length))) {
        buf->_fallbackReadOnly = YES;
        uint64_t n = gNoCopyFallbackReadOnly.fetch_add(1, std::memory_order_relaxed) + 1;
        if (n <= 5 || (n % 256) == 0) {
            os_log_info(OS_LOG_DEFAULT,
                        "XnuCpuMetal: NoCopy alias skipped (read-only mapping, count=%llu ptr=%p len=%lu)",
                        (unsigned long long)n, pointer, (unsigned long)length);
        }
    } else if (!triedAlias && sGpuPtrRemappable.load(std::memory_order_relaxed) != 0) {
        kern_return_t kr = KERN_SUCCESS;
        vm_prot_t curProt = 0;
        if (xcmTryRemapAlias(pointer, length, gpuPtr, &kr, &curProt)) {
            sGpuPtrRemappable.store(1, std::memory_order_relaxed);
            buf->_fallbackAliased = YES;
            xcmAtomicMax(gNoCopyMaxAliasedLen, (uint64_t)length);
            uint64_t n = gNoCopyAliased.fetch_add(1, std::memory_order_relaxed) + 1;
            if (n == 1) {
                os_log_info(OS_LOG_DEFAULT,
                            "XnuCpuMetal: newBufferWithBytesNoCopy using mach_vm_remap physical-page aliasing (page=%zu)",
                            pageSz);
            }
            xcmMaybeLogNoCopyStats();
        } else {
            if (kr == KERN_PROTECTION_FAILURE) {
                sGpuPtrRemappable.store(0, std::memory_order_relaxed);
            }
            uint64_t n = gNoCopyFallbackRemapErr.fetch_add(1, std::memory_order_relaxed) + 1;
            if (n <= 10 || (n % 256) == 0) {
                os_log_info(OS_LOG_DEFAULT,
                            "XnuCpuMetal: NoCopy mach_vm_remap failed (kr=%d curProt=0x%x count=%llu ptr=%p len=%lu gpu=%p), using bounded fallback",
                            kr, curProt, (unsigned long long)n, pointer, (unsigned long)length, gpuPtr);
            }
        }
    }
    return buf;
}
static id xcmDev_newTexture(id self, SEL, MTLTextureDescriptor *desc) {
    if (!gXm2vDevice || !desc) return nil;
    Xm2vTextureDesc td = {};
    td.texture_type = (uint64_t)desc.textureType;
    td.pixel_format = (uint64_t)desc.pixelFormat;
    td.width = desc.width;
    td.height = desc.height;
    td.depth = desc.depth;
    td.mipmap_level_count = desc.mipmapLevelCount;
    td.sample_count = desc.sampleCount;
    td.array_length = desc.arrayLength;
    td.resource_options = (uint64_t)desc.resourceOptions;
    td.usage = (uint64_t)desc.usage;
    td.swizzle = xcmSwizzleWord(desc.swizzle);
    Xm2vTexture *t = xm2v_texture_new(gXm2vDevice, &td);
    if (!t) {
        const char *err = xm2v_last_error() ?: "?";
        static int sNewTexFailLogs = 0;
        if (sNewTexFailLogs < 20) {
            sNewTexFailLogs++;
            os_log_error(OS_LOG_DEFAULT,
                         "XnuCpuMetal: newTexture failed (fmt=%lu type=%lu %lux%lux%lu mip=%lu samp=%lu arr=%lu usage=0x%lx opts=0x%lx): %{public}s",
                         (unsigned long)desc.pixelFormat, (unsigned long)desc.textureType,
                         (unsigned long)desc.width, (unsigned long)desc.height, (unsigned long)desc.depth,
                         (unsigned long)desc.mipmapLevelCount, (unsigned long)desc.sampleCount,
                         (unsigned long)desc.arrayLength, (unsigned long)desc.usage,
                         (unsigned long)desc.resourceOptions, err);
        }
        fprintf(stderr, "XCM newTexture -> %p fmt=%lu type=%lu %lux%lux%lu mip=%lu usage=0x%lx opts=0x%lx err=%s\n",
                (void *)t, (unsigned long)desc.pixelFormat, (unsigned long)desc.textureType,
                (unsigned long)desc.width, (unsigned long)desc.height, (unsigned long)desc.depth,
                (unsigned long)desc.mipmapLevelCount, (unsigned long)desc.usage, (unsigned long)desc.resourceOptions, err);
    } else if (xcmTraceOn()) {
        fprintf(stderr, "XCM newTexture -> %p fmt=%lu type=%lu %lux%lux%lu mip=%lu usage=0x%lx opts=0x%lx err=ok\n",
                (void *)t, (unsigned long)desc.pixelFormat, (unsigned long)desc.textureType,
                (unsigned long)desc.width, (unsigned long)desc.height, (unsigned long)desc.depth,
                (unsigned long)desc.mipmapLevelCount, (unsigned long)desc.usage, (unsigned long)desc.resourceOptions);
    }
    return t ? [[XcmTexture alloc] initWithHandle:t device:self descriptor:desc] : nil;
}
struct XcmIOSurfTexKey {
    uint32_t sid;
    uint32_t plane;
    uint64_t pixelFormat;
    uint64_t width;
    uint64_t height;
    uint64_t textureType;
    bool operator==(const XcmIOSurfTexKey &o) const {
        return sid == o.sid && plane == o.plane && pixelFormat == o.pixelFormat &&
               width == o.width && height == o.height && textureType == o.textureType;
    }
};

struct XcmIOSurfTexKeyHash {
    size_t operator()(const XcmIOSurfTexKey &k) const {
        uint64_t h = ((uint64_t)k.sid << 32) ^ (uint64_t)k.plane;
        h ^= k.pixelFormat * 0x9e3779b97f4a7c15ULL;
        h ^= (k.width << 16) ^ k.height ^ (k.textureType << 48);
        h ^= h >> 33;
        h *= 0xff51afd7ed558ccdULL;
        return (size_t)(h ^ (h >> 33));
    }
};

struct XcmIOSurfTexEntry {
    XcmIOSurfTexKey key;
    XcmTexture *slots[2];
    size_t slotBytes[2];
    uint8_t lastSlot;
};

static std::mutex gIOSurfTexCacheLock;
static std::list<XcmIOSurfTexEntry> gIOSurfTexLru;
static std::unordered_map<XcmIOSurfTexKey, std::list<XcmIOSurfTexEntry>::iterator, XcmIOSurfTexKeyHash> gIOSurfTexMap;
static size_t gIOSurfTexBytes = 0;
static constexpr size_t kXcmIOSurfCacheMaxEntries = 48;
static constexpr size_t kXcmIOSurfCacheMaxBytes = 384ULL * 1024ULL * 1024ULL;

static bool xcmIOSurfTexCacheEligible(MTLTextureDescriptor *desc, IOSurfaceRef surface) {
    if (xcmIOSurfCacheDisabled() || !surface || !desc) return false;
    if (IOSurfaceGetID(surface) == 0) return false;
    if (desc.textureType != MTLTextureType2D) return false;
    if (desc.mipmapLevelCount > 1 || desc.sampleCount > 1 || desc.arrayLength > 1 || desc.depth > 1) return false;
    if (desc.width == 0 || desc.height == 0) return false;
    if (xm2v_pixel_format_is_ycbcr((uint64_t)desc.pixelFormat)) return false;
    return true;
}

static bool xcmUsageSuperset(MTLTextureUsage have, MTLTextureUsage want) {
    if (want == MTLTextureUsageUnknown) {
        return have == MTLTextureUsageUnknown ||
               ((have & (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget)) ==
                (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget));
    }
    if (have == MTLTextureUsageUnknown) return true;
    return (have & want) == want;
}

static bool xcmIOSurfTexBusy(XcmTexture *tex) {
    if (!tex) return false;
    if ([tex xcmHasPendingOrActiveCB]) return true;
    if (tex->_buffer && [tex->_buffer xcmHasPendingOrActiveCB]) return true;
    return false;
}

static XcmTexture *xcmIOSurfTexCacheLookup(IOSurfaceRef surface, MTLTextureDescriptor *desc, NSUInteger plane) {
    if (!xcmIOSurfTexCacheEligible(desc, surface)) return nil;
    XcmIOSurfTexKey key = {
        IOSurfaceGetID(surface), (uint32_t)plane, (uint64_t)desc.pixelFormat,
        (uint64_t)desc.width, (uint64_t)desc.height, (uint64_t)desc.textureType
    };
    uint32_t curSeed = IOSurfaceGetSeed(surface);
    size_t surfW = IOSurfaceGetWidth(surface);
    size_t surfH = IOSurfaceGetHeight(surface);
    OSType surfFmt = IOSurfaceGetPixelFormat(surface);
    XcmTexture *hit = nil;
    std::vector<XcmTexture *> evicted;
    {
        std::lock_guard<std::mutex> lk(gIOSurfTexCacheLock);
        auto it = gIOSurfTexMap.find(key);
        if (it != gIOSurfTexMap.end()) {
            auto lit = it->second;
            int order[2] = { (int)(lit->lastSlot & 1u), (int)((lit->lastSlot ^ 1u) & 1u) };
            bool sameSurf[2] = { false, false };
            bool usable[2] = { false, false };
            for (int k = 0; k < 2; k++) {
                int s = order[k];
                XcmTexture *cand = lit->slots[s];
                if (!cand) continue;
                sameSurf[s] = cand->_iosurface &&
                    IOSurfaceGetWidth(cand->_iosurface) == surfW &&
                    IOSurfaceGetHeight(cand->_iosurface) == surfH &&
                    IOSurfaceGetPixelFormat(cand->_iosurface) == surfFmt;
                if (!sameSurf[s]) {
                    evicted.push_back(cand);
                    lit->slots[s] = nil;
                    gIOSurfTexBytes -= lit->slotBytes[s];
                    lit->slotBytes[s] = 0;
                    continue;
                }
                usable[s] = xcmUsageSuperset(cand->_usage, desc.usage);
            }
            if (!lit->slots[0] && !lit->slots[1]) {
                gIOSurfTexLru.erase(lit);
                gIOSurfTexMap.erase(it);
            } else {
                // First prefer a slot already holding the current IOSurface seed (safe to sample concurrently).
                int chosen = -1;
                for (int k = 0; k < 2; k++) {
                    int s = order[k];
                    XcmTexture *cand = lit->slots[s];
                    if (cand && usable[s]) {
                        bool seedMatch = false;
                        @synchronized(cand) {
                            seedMatch = (cand->_iosurfaceSyncedIn && cand->_iosurfaceSeed == curSeed);
                        }
                        if (seedMatch) {
                            chosen = s;
                            break;
                        }
                    }
                }
                // Next prefer an idle slot whose VkImage/buffer is not mid-flight on Orin's GPU.
                if (chosen < 0) {
                    for (int k = 0; k < 2; k++) {
                        int s = order[k];
                        XcmTexture *cand = lit->slots[s];
                        if (cand && usable[s] && !xcmIOSurfTexBusy(cand)) {
                            chosen = s;
                            break;
                        }
                    }
                }
                if (chosen >= 0) {
                    hit = lit->slots[chosen];
                    lit->lastSlot = (uint8_t)chosen;
                    gIOSurfTexLru.splice(gIOSurfTexLru.begin(), gIOSurfTexLru, lit);
                }
            }
        }
    }
    evicted.clear();
    return hit;
}

static void xcmIOSurfTexCacheStore(IOSurfaceRef surface, MTLTextureDescriptor *desc, NSUInteger plane, XcmTexture *tex) {
    if (!tex || !xcmIOSurfTexCacheEligible(desc, surface)) return;
    XcmIOSurfTexKey key = {
        IOSurfaceGetID(surface), (uint32_t)plane, (uint64_t)desc.pixelFormat,
        (uint64_t)desc.width, (uint64_t)desc.height, (uint64_t)desc.textureType
    };
    size_t bytes = (size_t)desc.width * (size_t)desc.height * (size_t)xcmPixelFormatBpp(desc.pixelFormat);
    std::vector<XcmTexture *> evicted;
    {
        std::lock_guard<std::mutex> lk(gIOSurfTexCacheLock);
        auto it = gIOSurfTexMap.find(key);
        if (it != gIOSurfTexMap.end()) {
            auto lit = it->second;
            int dstSlot = -1;
            if (!lit->slots[0]) dstSlot = 0;
            else if (!lit->slots[1]) dstSlot = 1;
            else {
                int alt = (int)((lit->lastSlot ^ 1u) & 1u);
                int cur = (int)(lit->lastSlot & 1u);
                if (!xcmIOSurfTexBusy(lit->slots[alt])) dstSlot = alt;
                else if (!xcmIOSurfTexBusy(lit->slots[cur])) dstSlot = cur;
                else dstSlot = alt;
                evicted.push_back(lit->slots[dstSlot]);
                gIOSurfTexBytes -= lit->slotBytes[dstSlot];
            }
            lit->slots[dstSlot] = tex;
            lit->slotBytes[dstSlot] = bytes;
            lit->lastSlot = (uint8_t)dstSlot;
            gIOSurfTexBytes += bytes;
            gIOSurfTexLru.splice(gIOSurfTexLru.begin(), gIOSurfTexLru, lit);
        } else {
            XcmIOSurfTexEntry entry = { key, { tex, nil }, { bytes, 0 }, 0 };
            gIOSurfTexLru.push_front(entry);
            gIOSurfTexMap[key] = gIOSurfTexLru.begin();
            gIOSurfTexBytes += bytes;
        }
        while ((gIOSurfTexLru.size() > kXcmIOSurfCacheMaxEntries || gIOSurfTexBytes > kXcmIOSurfCacheMaxBytes) &&
               gIOSurfTexLru.size() > 1) {
            auto back = std::prev(gIOSurfTexLru.end());
            for (int s = 0; s < 2; s++) {
                if (back->slots[s]) {
                    evicted.push_back(back->slots[s]);
                    gIOSurfTexBytes -= back->slotBytes[s];
                }
            }
            gIOSurfTexMap.erase(back->key);
            gIOSurfTexLru.erase(back);
        }
    }
    // Evicted textures release outside gIOSurfTexCacheLock.
    evicted.clear();
}

static bool xcmIsLinearBackedIOSurfaceCandidate(MTLTextureDescriptor *desc, IOSurfaceRef surface, bool *outIsPlanarVideo) {
    if (outIsPlanarVideo) *outIsPlanarVideo = false;
    if (xcmLinearIOSurfDisabled() || !surface || !desc) return false;
    if (desc.textureType != MTLTextureType2D) return false;
    if (desc.mipmapLevelCount > 1 || desc.sampleCount > 1 || desc.arrayLength > 1 || desc.depth > 1) return false;
    if (desc.width == 0 || desc.height == 0) return false;
    bool isPlaneFmt = false;
    switch (desc.pixelFormat) {
        case MTLPixelFormatR8Unorm:
        case MTLPixelFormatRG8Unorm:
        case MTLPixelFormatR16Unorm:
        case MTLPixelFormatRG16Unorm:
            isPlaneFmt = true;
            break;
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB:
            break;
        default:
            return false;
    }
    if (desc.usage != MTLTextureUsageUnknown &&
        (desc.usage & ~(MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView)) == 0) {
        return true;
    }
    if (isPlaneFmt && IOSurfaceGetPlaneCount(surface) > 1) {
        uint32_t pf = IOSurfaceGetPixelFormat(surface);
        if (pf == '420v' || pf == '420f' || pf == 'x420' || pf == 'xf20') {
            if (outIsPlanarVideo) *outIsPlanarVideo = true;
            return true;
        }
    }
    return false;
}

static id xcmDev_newTextureIOSurface(id self, SEL, MTLTextureDescriptor *desc, IOSurfaceRef surface, NSUInteger plane) {
    if (xcmTraceOn()) fprintf(stderr, "XCM enter newTextureIOSurface desc=%p surf=%p plane=%lu\n", (__bridge void *)desc, surface, (unsigned long)plane);
    if (!gXm2vDevice || !desc) return nil;
    if (XcmTexture *cached = xcmIOSurfTexCacheLookup(surface, desc, plane)) {
        if (xcmTraceOn()) {
            fprintf(stderr, "XCM newTextureIOSurface[cache-hit] -> %p surf=%p sid=0x%x plane=%lu\n",
                    (__bridge void *)cached, surface, IOSurfaceGetID(surface), (unsigned long)plane);
        }
        return cached;
    }
    // Two-plane YCbCr IOSurface formats (YCBCR8_420_2P, YCBCR10_420_2P, etc.) are created over
    // a shared backing buffer via metal2vulkan-runtime's IoSurfacePlane + IoSurfaceYCbCr path.
    if (surface && xm2v_pixel_format_is_ycbcr((uint64_t)desc.pixelFormat)) {
        if (IOSurfaceLock(surface, kIOSurfaceLockReadOnly, nullptr) == kIOReturnSuccess) {
            void *rootBase = IOSurfaceGetBaseAddress(surface);
            size_t allocSz = IOSurfaceGetAllocSize(surface);
            size_t planeCount = IOSurfaceGetPlaneCount(surface);
            uint32_t surfFmt = IOSurfaceGetPixelFormat(surface);
            uint64_t surfW = IOSurfaceGetWidth(surface);
            uint64_t surfH = IOSurfaceGetHeight(surface);
            bool planar = (planeCount > 1);
            void *lumaBase = (planeCount > 0 && plane < planeCount) ? IOSurfaceGetBaseAddressOfPlane(surface, plane) : rootBase;
            uint64_t lumaBpr = (planeCount > 0 && plane < planeCount) ? IOSurfaceGetBytesPerRowOfPlane(surface, plane) : IOSurfaceGetBytesPerRow(surface);
            uint64_t lumaOff = (rootBase && lumaBase && (uintptr_t)lumaBase >= (uintptr_t)rootBase)
                ? (uint64_t)((uint8_t *)lumaBase - (uint8_t *)rootBase) : 0;
            uint64_t chromaOff = 0, chromaBpr = 0;
            if (planeCount > 1) {
                void *chromaBase = IOSurfaceGetBaseAddressOfPlane(surface, 1);
                chromaBpr = IOSurfaceGetBytesPerRowOfPlane(surface, 1);
                if (rootBase && chromaBase && (uintptr_t)chromaBase >= (uintptr_t)rootBase) {
                    chromaOff = (uint64_t)((uint8_t *)chromaBase - (uint8_t *)rootBase);
                }
            }
            char matBuf[64] = {};
            CFTypeRef matRef = IOSurfaceCopyValue(surface, CFSTR("IOSurfaceYCbCrMatrix"));
            if (matRef) {
                if (CFGetTypeID(matRef) == CFStringGetTypeID()) {
                    CFStringGetCString((CFStringRef)matRef, matBuf, sizeof(matBuf), kCFStringEncodingUTF8);
                }
                CFRelease(matRef);
            }
            uint32_t seed = IOSurfaceGetSeed(surface);
            Xm2vBuffer *bh = (rootBase && allocSz > 0)
                ? xm2v_buffer_new(gXm2vDevice, allocSz, MTLResourceStorageModeShared, rootBase)
                : nullptr;
            IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, nullptr);
            if (bh) {
                XcmBuffer *backingBuf = [[XcmBuffer alloc] initWithHandle:bh device:self options:MTLResourceStorageModeShared];
                MTLTextureDescriptor *copy = [desc copy];
                copy.storageMode = MTLStorageModeShared;
                Xm2vTextureDesc td;
                xcmFillTextureDesc(copy, td);
                Xm2vTexture *t = xm2v_buffer_new_texture_with_iosurface_ycbcr(
                    bh, &td, lumaOff, lumaBpr, planar, surfFmt, plane, surfW, surfH,
                    chromaOff, chromaBpr, matBuf[0] ? matBuf : nullptr);
                if (t) {
                    XcmTexture *tex = [[XcmTexture alloc] initWithHandle:t device:self descriptor:copy];
                    if (tex) {
                        CFRetain(surface);
                        tex->_buffer = backingBuf;
                        tex->_iosurface = surface;
                        tex->_iosurfacePlane = plane;
                        tex->_iosurfaceSeed = seed;
                        tex->_iosurfaceSyncedIn = YES;
                        tex->_iosurfaceIsYCbCrBacking = YES;
                    }
                    return tex;
                } else {
                    static int sYcbcrFailLogs = 0;
                    if (sYcbcrFailLogs < 10) {
                        sYcbcrFailLogs++;
                        os_log_error(OS_LOG_DEFAULT,
                                     "XnuCpuMetal: newTextureIOSurface YCbCr failed (sid=0x%x surfFmt=0x%x plane=%lu descFmt=%lu %lux%lu luma=(%llu,%llu) chroma=(%llu,%llu) mat=%{public}s): %{public}s",
                                     IOSurfaceGetID(surface), surfFmt, (unsigned long)plane,
                                     (unsigned long)desc.pixelFormat, (unsigned long)desc.width, (unsigned long)desc.height,
                                     (unsigned long long)lumaOff, (unsigned long long)lumaBpr,
                                     (unsigned long long)chromaOff, (unsigned long long)chromaBpr,
                                     matBuf[0] ? matBuf : "(none)", xm2v_last_error() ?: "?");
                    }
                }
            }
        }
    }
    // Linear host-mapped XcmBuffer backing for ShaderRead-only IOSurface planes (video Y/UV planes
    // and WindowServer read-only layers): avoids per-upload Staging::new + vkCmdCopyBufferToImage.
    bool isPlanarVideo = false;
    if (xcmIsLinearBackedIOSurfaceCandidate(desc, surface, &isPlanarVideo)) {
        size_t bpp = (size_t)xcmPixelFormatBpp(desc.pixelFormat);
        size_t minRow = (size_t)desc.width * bpp;
        size_t planeCount = IOSurfaceGetPlaneCount(surface);
        size_t surfBpr = (planeCount > 0 && plane < planeCount)
            ? IOSurfaceGetBytesPerRowOfPlane(surface, plane)
            : IOSurfaceGetBytesPerRow(surface);
        size_t bufBpr = (surfBpr >= minRow && (surfBpr & 255u) == 0)
            ? surfBpr
            : ((minRow + 255u) & ~(size_t)255u);
        size_t bufLen = bufBpr * (size_t)desc.height;
        Xm2vBuffer *bh = bufLen > 0 ? xm2v_buffer_new(gXm2vDevice, bufLen, MTLResourceStorageModeShared, nullptr) : nullptr;
        if (bh) {
            MTLTextureDescriptor *copy = [desc copy];
            copy.storageMode = MTLStorageModeShared;
            if (isPlanarVideo) {
                copy.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
            }
            Xm2vTextureDesc td;
            xcmFillTextureDesc(copy, td);
            Xm2vTexture *t = xm2v_buffer_new_texture(bh, &td, 0, bufBpr);
            if (t) {
                XcmBuffer *backingBuf = [[XcmBuffer alloc] initWithHandle:bh device:self options:MTLResourceStorageModeShared];
                if (!backingBuf) {
                    xm2v_texture_release(t);
                    xm2v_buffer_release(bh);
                } else {
                    bh = nullptr;   // owned by backingBuf
                    copy.usage = desc.usage;
                    XcmTexture *tex = [[XcmTexture alloc] initWithHandle:t device:self descriptor:copy];
                    if (tex) {
                        CFRetain(surface);
                        tex->_buffer = backingBuf;
                        tex->_bufferOffset = 0;
                        tex->_bufferBytesPerRow = bufBpr;
                        tex->_iosurface = surface;
                        tex->_iosurfacePlane = plane;
                        tex->_iosurfaceIsLinearBufferBacked = YES;
                        xcmInitGLDrawableFlags(tex, surface);
                        xcmIOSurfTexCacheStore(surface, desc, plane, tex);
                        static std::atomic<int> sLinLogs{0};
                        int n = sLinLogs.fetch_add(1, std::memory_order_relaxed);
                        if (n < 8) {
                            os_log_info(OS_LOG_DEFAULT,
                                        "XnuCpuMetal: linear IOSurface texture (sid=0x%x plane=%lu fmt=%lu %lux%lu surfBpr=%zu bufBpr=%zu usage=0x%lx planarVid=%d)",
                                        IOSurfaceGetID(surface), (unsigned long)plane, (unsigned long)desc.pixelFormat,
                                        (unsigned long)desc.width, (unsigned long)desc.height,
                                        surfBpr, bufBpr, (unsigned long)desc.usage, (int)isPlanarVideo);
                        }
                        if (xcmTraceOn()) {
                            fprintf(stderr, "XCM newTextureIOSurface[linear] -> %p surf=%p sid=0x%x plane=%lu bufBpr=%zu\n",
                                    (__bridge void *)tex, surface, IOSurfaceGetID(surface), (unsigned long)plane, bufBpr);
                        }
                        return tex;
                    }
                    xm2v_texture_release(t);
                }
            }
            if (bh) xm2v_buffer_release(bh);
        }
    }
    // Force Shared storage internally so replaceRegion/getBytes sync with IOSurface directly.
    MTLTextureDescriptor *copy = [desc copy];
    copy.storageMode = MTLStorageModeShared;
    XcmTexture *tex = xcmDev_newTexture(self, nullptr, copy);
    if (!tex) {
        static int sIosFailLogs = 0;
        if (sIosFailLogs < 20) {
            sIosFailLogs++;
            uint32_t sid = surface ? IOSurfaceGetID(surface) : 0;
            uint32_t pf = surface ? IOSurfaceGetPixelFormat(surface) : 0;
            os_log_error(OS_LOG_DEFAULT,
                         "XnuCpuMetal: newTextureIOSurface failed (sid=0x%x surfFmt=0x%x plane=%lu descFmt=%lu %lux%lu usage=0x%lx origOpts=0x%lx)",
                         sid, pf, (unsigned long)plane, (unsigned long)desc.pixelFormat,
                         (unsigned long)desc.width, (unsigned long)desc.height,
                         (unsigned long)desc.usage, (unsigned long)desc.resourceOptions);
        }
    }
    if (xcmTraceOn()) fprintf(stderr, "XCM newTextureIOSurface -> %p surf=%p plane=%lu\n", (__bridge void *)tex, surface, (unsigned long)plane);
    if (tex && surface) {
        CFRetain(surface);
        tex->_iosurface = surface;
        tex->_iosurfacePlane = plane;
        xcmInitGLDrawableFlags(tex, surface);
        xcmIOSurfTexCacheStore(surface, desc, plane, tex);
        // Defer syncFromIOSurfaceIfNeeded until the first read/load/copy so render targets
        // cleared with MTLLoadActionClear skip a wasted full-surface CPU->GPU upload.
    }
    return tex;
}
static id xcmDev_newTextureIOSurfaceSlice(id self, SEL, MTLTextureDescriptor *desc, IOSurfaceRef surface, NSUInteger plane, NSUInteger slice) {
    (void)slice;
    return xcmDev_newTextureIOSurface(self, nullptr, desc, surface, plane);
}
static id xcmDev_newLibraryFromNSData(id self, NSData *nsdata, const char *origin, NSError **error) {
    if (!gXm2vDevice || !nsdata || nsdata.length == 0) {
        os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: newLibrary empty (origin=%{public}s data=%p len=%lu)",
                     origin ?: "?", (__bridge void *)nsdata, (unsigned long)nsdata.length);
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorInternal, "empty library data");
        return nil;
    }
    Xm2vLibrary *lib = xm2v_library_new_with_data(gXm2vDevice, nsdata.bytes, nsdata.length);
    if (!lib) {
        os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: xm2v_library_new_with_data failed (origin=%{public}s len=%lu): %{public}s",
                     origin ?: "?", (unsigned long)nsdata.length, xm2v_last_error() ?: "?");
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorCompileFailure, "Library load failed");
        return nil;
    }
    return [[XcmLibrary alloc] initWithHandle:lib device:self data:nsdata];
}
static id xcmDev_newLibraryWithData(id self, SEL, dispatch_data_t data, NSError **error) {
    if (!gXm2vDevice || !data) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorInternal, "Null library data");
        return nil;
    }
    const void *buf = nullptr;
    size_t len = 0;
    dispatch_data_t contig = dispatch_data_create_map(data, &buf, &len);
    NSData *nsdata = nil;
    if (contig && buf && len > 0) {
        // dispatch_data_t is toll-free bridged to NSData; avoid copying 187 MB default.metallib into dirty heap.
        nsdata = (NSData *)contig;
    } else {
        size_t total = dispatch_data_get_size(data);
        os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: newLibraryWithData map returned empty (data=%p cls=%{public}s total=%zu buf=%p len=%zu)",
                     (__bridge void *)data, object_getClassName((id)data), total, buf, len);
        if (total > 0) {
            NSMutableData *flat = [NSMutableData dataWithCapacity:total];
            if (flat) {
                dispatch_data_apply(data, ^bool(dispatch_data_t, size_t, const void *ptr, size_t sz) {
                    [flat appendBytes:ptr length:sz];
                    return true;
                });
                nsdata = flat;
            }
        }
    }
    return xcmDev_newLibraryFromNSData(self, nsdata, "dispatch_data", error);
}
static id xcmDev_newLibraryWithURL(id self, SEL, NSURL *url, NSError **error) {
    if (!url) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorFileNotFound, "Nil library URL");
        return nil;
    }
    NSData *nsdata = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:error];
    if (!nsdata) {
        os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: newLibraryWithURL read failed (url=%{public}s): %{public}s",
                     url.path.UTF8String ?: "?", (error && *error) ? (*error).localizedDescription.UTF8String : "?");
        return nil;
    }
    return xcmDev_newLibraryFromNSData(self, nsdata, url.path.UTF8String ?: "url", error);
}
static id xcmDev_newLibraryWithFile(id self, SEL, NSString *filepath, NSError **error) {
    return xcmDev_newLibraryWithURL(self, nullptr, [NSURL fileURLWithPath:filepath], error);
}
static NSString *xcmQuoteArg(NSString *text) {
    if ([text rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@" \t\"\\'"]].location == NSNotFound)
        return text;
    NSString *escaped = [[text stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
        stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    return [NSString stringWithFormat:@"\"%@\"", escaped];
}

static NSString *xcmCompileArguments(MTLCompileOptions *options) {
    // -w: warnings are not reported
    NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObjects:@"--driver-mode=metal", @"-x", @"metal", @"-w", nil];
    NSUInteger version = (options && options.languageVersion) ? (NSUInteger)options.languageVersion : (NSUInteger)MTLLanguageVersion3_1;
    unsigned major = (unsigned)(version >> 16), minor = (unsigned)(version & 0xffff);
    [args addObject:[NSString stringWithFormat:(major >= 3 ? @"-std=metal%u.%u" : @"-std=macos-metal%u.%u"), major, minor]];
    SEL modeSel = sel_registerName("mathMode"), fnSel = sel_registerName("mathFloatingPointFunctions");
    NSString *modeName = nil, *fnName = nil;
    if (options && [options respondsToSelector:modeSel] && [options respondsToSelector:fnSel]) {
        switch (((NSInteger (*)(id, SEL))objc_msgSend)(options, modeSel)) {
            case MTLMathModeSafe: modeName = @"safe"; break;
            case MTLMathModeRelaxed: modeName = @"relaxed"; break;
            case MTLMathModeFast: modeName = @"fast"; break;
        }
        switch (((NSInteger (*)(id, SEL))objc_msgSend)(options, fnSel)) {
            case MTLMathFloatingPointFunctionsFast: fnName = @"fast"; break;
            case MTLMathFloatingPointFunctionsPrecise: fnName = @"precise"; break;
        }
    }
    if (modeName && fnName) {
        [args addObject:[@"-fmetal-math-mode=" stringByAppendingString:modeName]];
        [args addObject:[@"-fmetal-math-fp32-functions=" stringByAppendingString:fnName]];
    } else {
        BOOL fast = options ? ((BOOL (*)(id, SEL))objc_msgSend)(options, sel_registerName("fastMathEnabled")) : YES;
        [args addObject:fast ? @"-ffast-math" : @"-fno-fast-math"];
    }
    if (options.preserveInvariance) [args addObject:@"-fpreserve-invariance"];
    if (options.optimizationLevel == MTLLibraryOptimizationLevelSize) [args addObject:@"-Os"];
    [options.preprocessorMacros enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSObject *value, BOOL *) {
        [args addObject:xcmQuoteArg([NSString stringWithFormat:@"-D%@=%@", name, value])];
    }];
    [args addObject:xcmQuoteArg([@"-fmodules-cache-path=" stringByAppendingString:[NSTemporaryDirectory() stringByAppendingPathComponent:@"xcm-msl"]])];
    return [args componentsJoinedByString:@" "];
}

static id xcmDev_newDefaultLibraryWithBundle(id self, SEL, NSBundle *bundle, NSError **error) {
    NSURL *url = [bundle URLForResource:@"default" withExtension:@"metallib"];
    if (!url) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorFileNotFound, "Bundle has no default.metallib");
        return nil;
    }
    return xcmDev_newLibraryWithURL(self, nullptr, url, error);
}
static id xcmDev_newDefaultLibrary(id self, SEL) {
    return xcmDev_newDefaultLibraryWithBundle(self, nullptr, [NSBundle mainBundle], nil);
}
static id xcmDev_newLibraryWithSource(id self, SEL, NSString *source, MTLCompileOptions *options, NSError **error) {
    if (!source) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorCompileFailure, "Nil source");
        return nil;
    }
    NSData *text = [source dataUsingEncoding:NSUTF8StringEncoding];
    NSString *argStr = xcmCompileArguments(options);
    const char *argC = argStr.UTF8String ?: "";
    uint64_t sourceBytes = (text.length + 1 + 3) & ~uint64_t(3);
    uint64_t optionBytes = strlen(argC) + 1;
    std::vector<uint8_t> req(16 + sourceBytes + optionBytes, 0);
    memcpy(req.data(), &sourceBytes, 8);
    memcpy(req.data() + 8, &optionBytes, 8);
    memcpy(req.data() + 16, text.bytes, text.length);
    memcpy(req.data() + 16 + sourceBytes, argC, optionBytes);
    NSString *failure = nil;
    NSData *metallib = xcmCodeGenRequest(13, req, &failure);
    if (!metallib) {
        if (xcmTraceOn()) fprintf(stderr, "XCM newLibraryWithSource failed: %s\n", failure.UTF8String ?: "?");
        if (error) *error = [NSError errorWithDomain:MTLLibraryErrorDomain code:MTLLibraryErrorCompileFailure
                                            userInfo:@{NSLocalizedDescriptionKey: failure ?: @"Metal source compilation failed"}];
        return nil;
    }
    // A source that compiles leaves `error` nil, warnings or not, as a Mac's own device does
    return xcmDev_newLibraryFromNSData(self, metallib, "source", error);
}
static void xcmDev_newLibraryWithSourceAsync(id self, SEL, NSString *source, MTLCompileOptions *options, MTLNewLibraryCompletionHandler handler) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        id<MTLLibrary> lib = xcmDev_newLibraryWithSource(self, nullptr, source, options, &err);
        if (handler) handler(lib, err);
    });
}
static id xcmDev_newLibraryWithStitched(id self, SEL, MTLStitchedLibraryDescriptor *d, NSError **error) {
    NSArray<MTLFunctionStitchingGraph *> *graphs = d.functionGraphs;
    NSArray<id<MTLFunction>> *functions = d.functions;
    if (!graphs.count || !functions.count) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorCompileFailure, "Stitched library needs graphs and functions");
        return nil;
    }
    NSString *dag = [(id<XcmOriginalStitching>)self newDagStringWithGraphs:graphs];
    if (!dag.length) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorCompileFailure, "Empty stitching DAG text");
        return nil;
    }
    std::vector<uint8_t> req;
    auto pushWord = [&](uint32_t v) {
        const uint8_t *b = (const uint8_t *)&v;
        req.insert(req.end(), b, b + 4);
    };
    const char *text = dag.UTF8String;
    pushWord(0x64616720); // 'dag '
    req.insert(req.end(), text, text + strlen(text) + 1);
    pushWord(0x6e756d66); // 'numf'
    pushWord((uint32_t)functions.count);
    for (id fn in functions) {
        NSData *bc = [fn isKindOfClass:[XcmFunction class]] ? xcmExtractFunctionBitcode((XcmFunction *)fn) : nil;
        if (!bc) {
            if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorCompileFailure, "Missing bitcode for stitched function");
            return nil;
        }
        pushWord(0x62697463); // 'bitc'
        pushWord((uint32_t)bc.length);
        const uint8_t *b = (const uint8_t *)bc.bytes;
        req.insert(req.end(), b, b + bc.length);
    }
    // macOS 27 MTLCompilerObject::stitchFunctionDag trailing slots
    pushWord(0x6e756d73); pushWord(0); // 'nums'
    pushWord(0x7074666d); pushWord(0); // 'ptfm'
    pushWord(0x61726964); pushWord(0); // 'arid'

    NSString *failure = nil;
    NSData *metallib = xcmCodeGenRequest(14, req, &failure);
    if (!metallib) {
        if (error) *error = [NSError errorWithDomain:MTLLibraryErrorDomain
                                                code:MTLLibraryErrorCompileFailure
                                            userInfo:@{NSLocalizedDescriptionKey: failure ?: @"Stitched library compilation failed"}];
        return nil;
    }
    return xcmDev_newLibraryFromNSData(self, metallib, "stitched", error);
}
static id xcmDev_newLibraryWithStitchedArchive(id self, SEL, MTLStitchedLibraryDescriptor *d, id, NSError **error) {
    return xcmDev_newLibraryWithStitched(self, nullptr, d, error);
}
static void xcmDev_newLibraryWithStitchedAsync(id self, SEL, MTLStitchedLibraryDescriptor *d, MTLNewLibraryCompletionHandler handler) {
    NSError *err = nil;
    id<MTLLibrary> lib = xcmDev_newLibraryWithStitched(self, nullptr, d, &err);
    if (handler) handler(lib, err);
}

/* ======================== OpenGL-on-Metal (GLCoreIR -> AIR -> MTLB) ======================== */

static constexpr uint32_t kXcmGlsConnectType = 0x58474C53u; // 'XGLS'

static io_connect_t xcmGlsConnectLocked(bool reset) {
    static io_connect_t sConn = IO_OBJECT_NULL;
    if (reset && sConn != IO_OBJECT_NULL) {
        IOServiceClose(sConn);
        sConn = IO_OBJECT_NULL;
    }
    if (sConn == IO_OBJECT_NULL) {
        io_service_t svc = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("IOAccelerator"));
        if (svc != IO_OBJECT_NULL) {
            io_connect_t c = IO_OBJECT_NULL;
            if (IOServiceOpen(svc, mach_task_self(), kXcmGlsConnectType, &c) == kIOReturnSuccess) {
                sConn = c;
            }
            IOObjectRelease(svc);
        }
    }
    return sConn;
}

static std::mutex &xcmGlsMutex(void) {
    static std::mutex m;
    return m;
}

static bool xcmGlsQuery(uint32_t sid, uint32_t *modeOut, uint32_t *wOut, uint32_t *hOut, uint32_t idsOut[4]) {
    if (!sid) return false;
    std::lock_guard<std::mutex> lk(xcmGlsMutex());
    io_connect_t c = xcmGlsConnectLocked(false);
    if (c == IO_OBJECT_NULL) return false;
    uint64_t in = sid;
    uint64_t out[7] = {};
    uint32_t outCnt = 7;
    kern_return_t kr = IOConnectCallScalarMethod(c, 0, &in, 1, out, &outCnt);
    if (kr == MACH_SEND_INVALID_DEST || kr == kIOReturnNotOpen) {
        c = xcmGlsConnectLocked(true);
        outCnt = 7;
        if (c != IO_OBJECT_NULL) kr = IOConnectCallScalarMethod(c, 0, &in, 1, out, &outCnt);
    }
    if (kr != kIOReturnSuccess || outCnt < 7) return false;
    if (modeOut) *modeOut = (uint32_t)out[0];
    if (wOut) *wOut = (uint32_t)out[1];
    if (hOut) *hOut = (uint32_t)out[2];
    if (idsOut) {
        for (int i = 0; i < 4; i++) idsOut[i] = (uint32_t)out[3 + i];
    }
    return true;
}

static uint32_t xcmGlsBind(uint32_t sid, uint32_t bufIdx, uint32_t iosurfId, uint32_t w, uint32_t h, uint32_t expectedOld) {
    if (!sid || bufIdx >= 4) return 0;
    std::lock_guard<std::mutex> lk(xcmGlsMutex());
    io_connect_t c = xcmGlsConnectLocked(false);
    if (c == IO_OBJECT_NULL) return 0;
    uint64_t in[6] = { sid, bufIdx, iosurfId, w, h, expectedOld };
    uint64_t out = 0;
    uint32_t outCnt = 1;
    kern_return_t kr = IOConnectCallScalarMethod(c, 1, in, 6, &out, &outCnt);
    if (kr == MACH_SEND_INVALID_DEST || kr == kIOReturnNotOpen) {
        c = xcmGlsConnectLocked(true);
        outCnt = 1;
        if (c != IO_OBJECT_NULL) kr = IOConnectCallScalarMethod(c, 1, in, 6, &out, &outCnt);
    }
    return (kr == kIOReturnSuccess && outCnt >= 1) ? (uint32_t)out : 0;
}

static void xcmGlsClear(uint32_t sid) {
    if (!sid) return;
    std::lock_guard<std::mutex> lk(xcmGlsMutex());
    io_connect_t c = xcmGlsConnectLocked(false);
    if (c == IO_OBJECT_NULL) return;
    uint64_t in = sid;
    IOConnectCallScalarMethod(c, 2, &in, 1, nullptr, nullptr);
}

static IOSurfaceRef xcmCreateGlobalBGRAIOSurface(uint32_t w, uint32_t h) {
    if (w == 0 || h == 0) return nullptr;
    size_t bpr = (((size_t)w * 4u) + 63u) & ~(size_t)63u;
    size_t allocSz = bpr * (size_t)h;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSDictionary *props = @{
        (__bridge id)kIOSurfaceWidth: @(w),
        (__bridge id)kIOSurfaceHeight: @(h),
        (__bridge id)kIOSurfaceBytesPerElement: @4,
        (__bridge id)kIOSurfaceBytesPerRow: @(bpr),
        (__bridge id)kIOSurfaceAllocSize: @(allocSz),
        (__bridge id)kIOSurfacePixelFormat: @((uint32_t)'BGRA'),
        (__bridge id)kIOSurfaceIsGlobal: @YES,
    };
#pragma clang diagnostic pop
    IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (surf) {
        IOSurfaceSetValue(surf, CFSTR("XcmGLDrawableSurface"), kCFBooleanTrue);
    }
    return surf;
}

static IOSurfaceRef xcmResolveOrCreateSurfaceForSlot(uint32_t sid, uint32_t bufIdx, uint32_t w, uint32_t h,
                                                     uint32_t kidHint, bool acceptAnyExistingSize = false) {
    if (kidHint != 0) {
        IOSurfaceRef existing = IOSurfaceLookup(kidHint);
        if (existing) {
            if (acceptAnyExistingSize || w == 0 || h == 0 ||
                (IOSurfaceGetWidth(existing) == w && IOSurfaceGetHeight(existing) == h)) {
                return existing;
            }
            CFRelease(existing);
        }
    }
    if (w == 0 || h == 0) return nullptr;
    IOSurfaceRef created = xcmCreateGlobalBGRAIOSurface(w, h);
    if (!created) return nullptr;
    uint32_t newId = IOSurfaceGetID(created);
    uint32_t stored = xcmGlsBind(sid, bufIdx, newId, w, h, kidHint);
    if (stored != 0 && stored != newId) {
        IOSurfaceRef racer = IOSurfaceLookup(stored);
        if (racer) {
            if (acceptAnyExistingSize ||
                (IOSurfaceGetWidth(racer) == w && IOSurfaceGetHeight(racer) == h)) {
                CFRelease(created);
                return racer;
            }
            CFRelease(racer);
        }
        // Replace stale/mismatched surface id registered in slot.
        xcmGlsBind(sid, bufIdx, newId, w, h, stored);
    }
    return created;
}

@interface XcmGLDrawable : NSObject {
    IOSurfaceRef _surfaces[4];
    uint32_t _sid;
    uint64_t _mode;
    uint32_t _w;
    uint32_t _h;
    int _swapInterval;
}
- (id)lookupIOSurfaceAtIndex:(NSUInteger)idx NS_RETURNS_RETAINED;
@end

@implementation XcmGLDrawable
- (void)_releaseSurfacesLocked {
    for (int i = 0; i < 4; i++) {
        if (_surfaces[i]) { CFRelease(_surfaces[i]); _surfaces[i] = nullptr; }
    }
}
- (void)dealloc {
    [self _releaseSurfacesLocked];
}
- (int)clearDrawable {
    uint32_t sidToClear = 0;
    @synchronized(self) {
        [self _releaseSurfacesLocked];
        sidToClear = _sid;
        _sid = 0;
        _mode = 0;
        _w = 0;
        _h = 0;
    }
    if (sidToClear) xcmGlsClear(sidToClear);
    return 0;
}
- (id)lookupIOSurfaceAtIndex:(NSUInteger)idx {
    if (idx >= 4) return nil;
    @synchronized(self) {
        if (!_surfaces[idx] && _sid && _w > 0 && _h > 0) {
            uint32_t kids[4] = {};
            uint32_t kMode = 0, kw = 0, kh = 0;
            if (xcmGlsQuery(_sid, &kMode, &kw, &kh, kids)) {
                _surfaces[idx] = xcmResolveOrCreateSurfaceForSlot(_sid, (uint32_t)idx, _w, _h, kids[idx]);
            }
        }
        return _surfaces[idx] ? CFBridgingRelease(CFRetain(_surfaces[idx])) : nil;
    }
}
- (int)setDrawableSurface:(uint32_t)surfaceID
                      mode:(uint64_t)mode
            colorDepthMode:(uint32_t)colorDepthMode
                      face:(uint32_t)face
                     level:(uint32_t)level
                  volatile:(uint32_t)vol
               fixedSource:(uint32_t)fixedSrc
              scaleOptions:(uint32_t)scaleOpts
               scaledWidth:(uint32_t)scaledW
              scaledHeight:(uint32_t)scaledH {
    (void)colorDepthMode; (void)face; (void)level;
    (void)vol; (void)fixedSrc; (void)scaleOpts;
    @synchronized(self) {
        uint32_t kMode = 0, kw = 0, kh = 0, kids[4] = {};
        bool found = xcmGlsQuery(surfaceID, &kMode, &kw, &kh, kids);
        uint32_t tw = scaledW ? scaledW : kw;
        uint32_t th = scaledH ? scaledH : kh;
        if (found && tw > 0 && th > 0) {
            if (_sid != surfaceID || _w != tw || _h != th) {
                [self _releaseSurfacesLocked];
            }
            _sid = surfaceID;
            _mode = mode ? mode : kMode;
            _w = tw;
            _h = th;
            for (uint32_t idx = 0; idx < 2; idx++) {
                if (_surfaces[idx]) {
                    uint32_t curId = IOSurfaceGetID(_surfaces[idx]);
                    if (kids[idx] == 0) {
                        uint32_t stored = xcmGlsBind(surfaceID, idx, curId, tw, th, 0);
                        if (stored != 0 && stored != curId) {
                            CFRelease(_surfaces[idx]);
                            _surfaces[idx] = xcmResolveOrCreateSurfaceForSlot(surfaceID, idx, tw, th, stored);
                        }
                    } else if (kids[idx] != curId) {
                        CFRelease(_surfaces[idx]);
                        _surfaces[idx] = xcmResolveOrCreateSurfaceForSlot(surfaceID, idx, tw, th, kids[idx]);
                    }
                } else {
                    _surfaces[idx] = xcmResolveOrCreateSurfaceForSlot(surfaceID, idx, tw, th, kids[idx]);
                }
            }
            return 0;
        }
        // Fallback for direct IOSurface-backed drawables (non-WindowServer surface IDs).
        IOSurfaceRef direct = surfaceID ? IOSurfaceLookup(surfaceID) : nullptr;
        if (_sid != surfaceID || !_surfaces[0]) {
            [self _releaseSurfacesLocked];
            _surfaces[0] = direct;
        } else if (direct) {
            CFRelease(direct);
        }
        _sid = surfaceID;
        _mode = mode;
        if (_surfaces[0]) {
            _w = (uint32_t)IOSurfaceGetWidth(_surfaces[0]);
            _h = (uint32_t)IOSurfaceGetHeight(_surfaces[0]);
        } else {
            _w = scaledW;
            _h = scaledH;
        }
        return 0;
    }
}
- (int)setSwapInterval:(int)interval limit:(int)limit { (void)limit; _swapInterval = interval; return 0; }
- (int)setSwapRectX:(uint32_t)x y:(uint32_t)y w:(uint32_t)w h:(uint32_t)h { (void)x; (void)y; (void)w; (void)h; return 0; }
- (int)signalSharedEvent:(id)ev value:(uint64_t)val operation:(uint64_t)op { (void)ev; (void)val; (void)op; return 0; }
- (uint32_t)width { @synchronized(self) { return _w; } }
- (uint32_t)height { @synchronized(self) { return _h; } }
- (uint32_t)surfaceWidth { @synchronized(self) { return _w; } }
- (uint32_t)surfaceHeight { @synchronized(self) { return _h; } }
- (NSUInteger)windowMode { @synchronized(self) { return (NSUInteger)_mode; } }
- (NSUInteger)status { @synchronized(self) { return (_surfaces[0] || (_w > 0 && _h > 0)) ? 2 : 0; } }
@end

static id xcmDev_newGLDrawable(id, SEL) {
    return [[XcmGLDrawable alloc] init];
}

@interface XcmGLArgument : NSObject {
@public
    XcmGLArgInfo _info;
}
@end

@implementation XcmGLArgument
- (NSString *)name { return [NSString stringWithUTF8String:_info.name.c_str()]; }
- (MTLArgumentType)type { return _info.type; }
- (NSUInteger)index { return _info.index; }
- (NSUInteger)argumentIndex { return _info.index; }
- (BOOL)isActive { return YES; }
- (MTLBindingAccess)access { return MTLBindingAccessReadOnly; }
- (NSUInteger)bufferAlignment { return 16; }
- (NSUInteger)bufferDataSize { return _info.bufferSize; }
- (MTLDataType)bufferDataType { return MTLDataTypeFloat4; }
- (MTLStructType *)bufferStructType { return nil; }
- (MTLTextureType)textureType { return _info.textureType; }
- (MTLDataType)textureDataType { return _info.textureDataType; }
- (BOOL)isDepthTexture { return _info.isDepthTexture; }
- (NSUInteger)arrayLength { return 1; }
@end

@interface XcmGLRenderPipelineReflection : NSObject {
@public
    NSArray *_vertexArgs;
    NSArray *_fragmentArgs;
    NSData *_vertexPluginData;
    NSData *_fragmentPluginData;
}
@end

@implementation XcmGLRenderPipelineReflection
- (NSArray *)vertexArguments { return _vertexArgs ?: @[]; }
- (NSArray *)fragmentArguments { return _fragmentArgs ?: @[]; }
- (NSArray *)vertexBindings { return _vertexArgs ?: @[]; }
- (NSArray *)fragmentBindings { return _fragmentArgs ?: @[]; }
- (uint64_t)usageFlags { return 0; }
- (NSDictionary *)performanceStatistics { return @{}; }
- (NSData *)vertexPluginReturnData { return _vertexPluginData; }
- (NSData *)fragmentPluginReturnData { return _fragmentPluginData; }
- (NSData *)pluginReturnData { return _vertexPluginData ?: _fragmentPluginData; }
@end

@interface XcmGLComputePipelineReflection : NSObject {
@public
    NSArray *_args;
    NSData *_pluginData;
}
@end

@implementation XcmGLComputePipelineReflection
- (NSArray *)arguments { return _args ?: @[]; }
- (NSArray *)bindings { return _args ?: @[]; }
- (NSData *)pluginReturnData { return _pluginData; }
- (uint64_t)usageFlags { return 0; }
- (NSDictionary *)performanceStatistics { return @{}; }
@end

@implementation XcmFunction (GLReflection)
- (id)reflectionWithOptions:(NSUInteger)options {
    (void)options;
    NSMutableArray *args = [NSMutableArray arrayWithCapacity:_glArgs.size()];
    for (const auto &g : _glArgs) {
        XcmGLArgument *a = [[XcmGLArgument alloc] init];
        a->_info = g;
        [args addObject:a];
    }
    XcmGLComputePipelineReflection *refl = [[XcmGLComputePipelineReflection alloc] init];
    refl->_args = args;
    refl->_pluginData = _glPluginData;
    return refl;
}
@end

static std::string xcmExtractEntryNameFromNode(const std::string &nodeText) {
    size_t at = nodeText.find('@');
    if (at == std::string::npos) return {};
    if (at + 1 < nodeText.size() && nodeText[at + 1] == '"') {
        size_t end = nodeText.find('"', at + 2);
        return (end != std::string::npos) ? nodeText.substr(at + 2, end - (at + 2)) : std::string();
    }
    size_t end = at + 1;
    while (end < nodeText.size() && (isalnum((unsigned char)nodeText[end]) || nodeText[end] == '_' || nodeText[end] == '.'))
        end++;
    return nodeText.substr(at + 1, end - (at + 1));
}

static bool xcmExtractQuoted(const std::string &s, const char *key, std::string &out) {
    std::string pat = std::string("!\"") + key + "\", !\"";
    size_t pos = s.find(pat);
    if (pos == std::string::npos) return false;
    pos += pat.size();
    size_t end = s.find('"', pos);
    if (end == std::string::npos) return false;
    out = s.substr(pos, end - pos);
    return true;
}

static bool xcmExtractI32After(const std::string &s, const char *key, NSUInteger &out) {
    std::string pat = std::string("!\"") + key + "\", i32 ";
    size_t pos = s.find(pat);
    if (pos == std::string::npos) return false;
    pos += pat.size();
    char *endp = nullptr;
    unsigned long v = strtoul(s.c_str() + pos, &endp, 10);
    if (endp == s.c_str() + pos) return false;
    out = (NSUInteger)v;
    return true;
}

static void xcmParseGLAirMetadata(const std::string &ir, MTLFunctionType ftype,
                                  std::string &entryNameOut, std::vector<XcmGLArgInfo> &argsOut) {
    std::unordered_map<std::string, std::string> mdNodes;
    size_t pos = 0;
    while (pos < ir.size()) {
        size_t eol = ir.find('\n', pos);
        if (eol == std::string::npos) eol = ir.size();
        if (eol > pos && ir[pos] == '!') {
            size_t eq = ir.find(" = ", pos);
            if (eq != std::string::npos && eq < eol) {
                std::string k = ir.substr(pos, eq - pos);
                std::string v = ir.substr(eq + 3, eol - (eq + 3));
                mdNodes[k] = v;
            }
        }
        pos = eol + 1;
    }

    const char *rootKey = (ftype == MTLFunctionTypeVertex)   ? "!air.vertex" :
                          (ftype == MTLFunctionTypeFragment) ? "!air.fragment" : "!air.kernel";
    auto itRoot = mdNodes.find(rootKey);
    if (itRoot == mdNodes.end()) return;
    size_t bang = itRoot->second.find('!');
    if (bang == std::string::npos) return;
    size_t firstRefStart = itRoot->second.find('!', bang + 1);
    if (firstRefStart == std::string::npos) return;
    size_t firstRefEnd = firstRefStart + 1;
    while (firstRefEnd < itRoot->second.size() && isdigit((unsigned char)itRoot->second[firstRefEnd])) firstRefEnd++;
    std::string entryNodeKey = itRoot->second.substr(firstRefStart, firstRefEnd - firstRefStart);
    auto itEntry = mdNodes.find(entryNodeKey);
    if (itEntry == mdNodes.end()) return;

    entryNameOut = xcmExtractEntryNameFromNode(itEntry->second);

    // Collect trailing !NNN node references inside entry node after the function pointer.
    std::vector<std::string> subRefs;
    size_t scan = itEntry->second.find('@');
    if (scan == std::string::npos) scan = 0;
    while ((scan = itEntry->second.find('!', scan)) != std::string::npos) {
        size_t e = scan + 1;
        while (e < itEntry->second.size() && isdigit((unsigned char)itEntry->second[e])) e++;
        if (e > scan + 1) subRefs.push_back(itEntry->second.substr(scan, e - scan));
        scan = e;
    }
    if (subRefs.empty()) return;
    // Last reference in entry tuple is the inputs metadata list (vertex/fragment have {fn, out, in} or {fn, in}).
    std::string inputsKey = subRefs.back();
    auto itInputs = mdNodes.find(inputsKey);
    if (itInputs == mdNodes.end()) return;

    const char *prefix = (ftype == MTLFunctionTypeVertex) ? "vs_" :
                         (ftype == MTLFunctionTypeFragment) ? "fs_" : "cs_";
    size_t iscan = 0;
    while ((iscan = itInputs->second.find('!', iscan)) != std::string::npos) {
        size_t e = iscan + 1;
        while (e < itInputs->second.size() && isdigit((unsigned char)itInputs->second[e])) e++;
        if (e > iscan + 1) {
            std::string argKey = itInputs->second.substr(iscan, e - iscan);
            auto itArg = mdNodes.find(argKey);
            if (itArg != mdNodes.end()) {
                const std::string &s = itArg->second;
                NSUInteger loc = 0;
                if (s.find("!\"air.buffer\"") != std::string::npos && xcmExtractI32After(s, "air.location_index", loc)) {
                    XcmGLArgInfo info;
                    info.type = MTLArgumentTypeBuffer;
                    info.index = loc;
                    xcmExtractI32After(s, "air.buffer_size", info.bufferSize);
                    if (ftype == MTLFunctionTypeVertex) {
                        if (loc == 0) info.name = "vs_uniform_buffer";
                        else if (loc >= 18) info.name = "vs_ubo_" + std::to_string((unsigned long)(loc - 18));
                        else info.name = "vs_buf_" + std::to_string((unsigned long)loc);
                    } else if (ftype == MTLFunctionTypeFragment) {
                        if (loc == 0) info.name = "fs_uniform_buffer";
                        else if (loc >= 2) info.name = "fs_ubo_" + std::to_string((unsigned long)(loc - 2));
                        else info.name = "fs_buf_" + std::to_string((unsigned long)loc);
                    } else {
                        info.name = std::string(prefix) + "buf_" + std::to_string((unsigned long)loc);
                    }
                    argsOut.push_back(std::move(info));
                } else if (s.find("!\"air.texture\"") != std::string::npos && xcmExtractI32After(s, "air.location_index", loc)) {
                    XcmGLArgInfo info;
                    info.type = MTLArgumentTypeTexture;
                    info.index = loc;
                    info.name = std::string(prefix) + "tex_" + std::to_string((unsigned long)loc);
                    std::string tname;
                    if (xcmExtractQuoted(s, "air.arg_type_name", tname)) {
                        if (tname.find("depth") != std::string::npos) info.isDepthTexture = YES;
                        if (tname.find("1d_array") != std::string::npos) info.textureType = MTLTextureType1DArray;
                        else if (tname.find("1d") != std::string::npos) info.textureType = MTLTextureType1D;
                        else if (tname.find("2d_ms_array") != std::string::npos) info.textureType = MTLTextureType2DMultisampleArray;
                        else if (tname.find("2d_ms") != std::string::npos) info.textureType = MTLTextureType2DMultisample;
                        else if (tname.find("2d_array") != std::string::npos) info.textureType = MTLTextureType2DArray;
                        else if (tname.find("cube_array") != std::string::npos) info.textureType = MTLTextureTypeCubeArray;
                        else if (tname.find("cube") != std::string::npos) info.textureType = MTLTextureTypeCube;
                        else if (tname.find("3d") != std::string::npos) info.textureType = MTLTextureType3D;
                        else info.textureType = MTLTextureType2D;
                        if (tname.find("<uint") != std::string::npos) info.textureDataType = MTLDataTypeUInt;
                        else if (tname.find("<int") != std::string::npos) info.textureDataType = MTLDataTypeInt;
                        else if (tname.find("<half") != std::string::npos) info.textureDataType = MTLDataTypeHalf;
                        else info.textureDataType = MTLDataTypeFloat;
                    }
                    argsOut.push_back(std::move(info));
                } else if (s.find("!\"air.sampler\"") != std::string::npos && xcmExtractI32After(s, "air.location_index", loc)) {
                    XcmGLArgInfo info;
                    info.type = MTLArgumentTypeSampler;
                    info.index = loc;
                    info.name = std::string(prefix) + "smp_" + std::to_string((unsigned long)loc);
                    argsOut.push_back(std::move(info));
                }
            }
        }
        iscan = e;
    }
}

static NSData *xcmWrapAirBitcodeInMTLB(const uint8_t *bc, size_t bcLen, const char *fnName, uint8_t fnType) {
    if (!bc || !bcLen || !fnName || !fnName[0]) return nil;
    std::vector<uint8_t> wrapped;
    if (bcLen >= 4 && bc[0] == 0xde && bc[1] == 0xc0 && bc[2] == 0x17 && bc[3] == 0x0b) {
        wrapped.assign(bc, bc + bcLen);
    } else {
        auto pu32 = [&](uint32_t x) { for (int i = 0; i < 4; i++) wrapped.push_back((uint8_t)((x >> (8 * i)) & 0xff)); };
        pu32(0x0b17c0deu); pu32(0); pu32(20); pu32((uint32_t)bcLen); pu32(0);
        wrapped.insert(wrapped.end(), bc, bc + bcLen);
    }
    uint64_t wlen = wrapped.size();
    uint8_t hash[32] = {0};
    CC_SHA256(wrapped.data(), (CC_LONG)wrapped.size(), hash);

    std::vector<uint8_t> entry;
    auto push4 = [](std::vector<uint8_t> &v, const char *s) { for (int i = 0; i < 4; i++) v.push_back((uint8_t)s[i]); };
    auto push16 = [](std::vector<uint8_t> &v, uint16_t x) { v.push_back((uint8_t)(x & 0xff)); v.push_back((uint8_t)(x >> 8)); };
    auto push32 = [](std::vector<uint8_t> &v, uint32_t x) { for (int i = 0; i < 4; i++) v.push_back((uint8_t)((x >> (8 * i)) & 0xff)); };
    auto push64 = [](std::vector<uint8_t> &v, uint64_t x) { for (int i = 0; i < 8; i++) v.push_back((uint8_t)((x >> (8 * i)) & 0xff)); };
    auto pushTag = [&](const char *tag, const void *data, uint16_t len) {
        push4(entry, tag);
        push16(entry, len);
        const uint8_t *p = (const uint8_t *)data;
        entry.insert(entry.end(), p, p + len);
    };
    pushTag("NAME", fnName, (uint16_t)(strlen(fnName) + 1));
    pushTag("TYPE", &fnType, 1);
    pushTag("HASH", hash, 32);
    uint64_t offVals[3] = {0, 0, 0};
    pushTag("OFFT", offVals, 24);
    uint16_t vers[4] = {2, 3, 2, 3};
    pushTag("VERS", vers, 8);
    pushTag("MDSZ", &wlen, 8);
    push4(entry, "ENDT");

    uint32_t esz = (uint32_t)(entry.size() + 4);
    std::vector<uint8_t> flist;
    push32(flist, 1);
    push32(flist, esz);
    flist.insert(flist.end(), entry.begin(), entry.end());
    push4(flist, "ENDT");

    std::vector<uint8_t> emptySec;
    push32(emptySec, 8);
    push4(emptySec, "ENDT");

    uint64_t flistOff = 88, flistSz = esz;
    uint64_t pubOff = flistOff + flist.size(), pubSz = emptySec.size();
    uint64_t privOff = pubOff + pubSz, privSz = emptySec.size();
    uint64_t bcOff = privOff + privSz, totalSz = bcOff + wlen;

    std::vector<uint8_t> out;
    out.reserve(totalSz);
    push4(out, "MTLB");
    push16(out, 0x8001); push16(out, 2); push16(out, 7);
    push16(out, 0); push16(out, 15); push16(out, 0);
    push64(out, totalSz);
    push64(out, flistOff); push64(out, flistSz);
    push64(out, pubOff); push64(out, pubSz);
    push64(out, privOff); push64(out, privSz);
    push64(out, bcOff); push64(out, wlen);
    out.insert(out.end(), flist.begin(), flist.end());
    out.insert(out.end(), emptySec.begin(), emptySec.end());
    out.insert(out.end(), emptySec.begin(), emptySec.end());
    out.insert(out.end(), wrapped.begin(), wrapped.end());
    return [NSData dataWithBytes:out.data() length:out.size()];
}

static void xcmNormalizeGLAirIR(std::string &irText) {
    bool hasMd = false;
    uint64_t maxMdId = 0;
    size_t langLineStart = std::string::npos, langLineEnd = std::string::npos;
    size_t pos = 0;
    while (pos < irText.size()) {
        size_t eol = irText.find('\n', pos);
        size_t lineEnd = (eol == std::string::npos) ? irText.size() : eol;
        std::string_view line(irText.data() + pos, lineEnd - pos);
        if (line.size() > 1 && line[0] == '!') {
            if (isdigit((unsigned char)line[1])) {
                size_t p = 1;
                uint64_t id = 0;
                while (p < line.size() && isdigit((unsigned char)line[p])) {
                    id = id * 10u + (uint64_t)(line[p] - '0');
                    p++;
                }
                if (line.substr(p).starts_with(" = ")) {
                    if (!hasMd || id > maxMdId) maxMdId = id;
                    hasMd = true;
                }
            } else if (line.starts_with("!air.language_version =") || line.starts_with("!air.language_version=")) {
                langLineStart = pos;
                langLineEnd = lineEnd;
            }
        }
        pos = (eol == std::string::npos) ? irText.size() : (eol + 1);
    }

    // libGLVMPlugin emits !"OpenGL GLSL" for GLSL shaders and !"OpenGL Program" for
    // fixed-function / ARB / internal #main programs; metal2vulkan-air requires !"Metal".
    uint64_t nextMdId = hasMd ? (maxMdId + 1) : 0;
    std::string freshRef = "!" + std::to_string((unsigned long long)nextMdId);
    std::string langDecl = "!air.language_version = !{" + freshRef + "}";
    std::string langDef = freshRef + " = !{!\"Metal\", i32 2, i32 3, i32 0}\n";
    if (langLineStart != std::string::npos) {
        irText.replace(langLineStart, langLineEnd - langLineStart, langDecl);
    } else {
        if (!irText.empty() && irText.back() != '\n') irText.push_back('\n');
        irText.append(langDecl);
        irText.push_back('\n');
    }
    if (!irText.empty() && irText.back() != '\n') irText.push_back('\n');
    irText.append(langDef);

    // Strip !air.compile_options line (GLVM emits OpenGL-specific compile option strings).
    size_t cpos = 0;
    while (cpos < irText.size()) {
        size_t eol = irText.find('\n', cpos);
        size_t lineEnd = (eol == std::string::npos) ? irText.size() : eol;
        size_t next = (eol == std::string::npos) ? irText.size() : (eol + 1);
        std::string_view line(irText.data() + cpos, lineEnd - cpos);
        if (line.starts_with("!air.compile_options =") || line.starts_with("!air.compile_options=")) {
            irText.erase(cpos, next - cpos);
            break;
        }
        cpos = next;
    }
}

static id xcmCompileGLCoreIRToFunction(id dev, NSData *glCoreIR, MTLFunctionType ftype) NS_RETURNS_RETAINED {
    if (!dev || !glCoreIR || glCoreIR.length == 0) return nil;
    struct GLVMProcs {
        bool ready = false;
        std::mutex lock;
        void *(*llvmCtxCreate)(void) = nullptr;
        void (*llvmCtxDispose)(void *) = nullptr;
        void *(*genIR)(void *, const void *, size_t) = nullptr;
        char *(*printMod)(void *) = nullptr;
        void (*dispMsg)(char *) = nullptr;
        void (*dispMod)(void *) = nullptr;
        void *(*createMB)(const char *, size_t, const char *, int) = nullptr;
        int (*parseIR)(void *, void *, void **, char **) = nullptr;
        void *(*writeBC)(void *) = nullptr;
        const char *(*mbStart)(void *) = nullptr;
        size_t (*mbSize)(void *) = nullptr;
        void (*dispMB)(void *) = nullptr;
    };
    static GLVMProcs P;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *llvm = dlopen("/System/Library/PrivateFrameworks/GPUCompiler.framework/Versions/32023/Libraries/libLLVM.dylib", RTLD_NOW | RTLD_LOCAL);
        void *glvm = dlopen("/System/Library/Frameworks/OpenGL.framework/Versions/A/Libraries/libGLVMPlugin32023.dylib", RTLD_NOW | RTLD_LOCAL);
        if (!glvm) glvm = dlopen("/System/Library/Frameworks/OpenGL.framework/Versions/A/Libraries/libGLVMPlugin.dylib", RTLD_NOW | RTLD_LOCAL);
        if (!llvm || !glvm) {
            os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: GLCoreIR compiler libs unavailable (llvm=%p glvm=%p)", llvm, glvm);
            return;
        }
        P.llvmCtxCreate = (void *(*)(void))dlsym(llvm, "LLVMContextCreate");
        P.llvmCtxDispose = (void (*)(void *))dlsym(llvm, "LLVMContextDispose");
        P.genIR = (void *(*)(void *, const void *, size_t))dlsym(glvm, "oglCodeGenServiceGenerateIR");
        P.printMod = (char *(*)(void *))dlsym(llvm, "LLVMPrintModuleToString");
        P.dispMsg = (void (*)(char *))dlsym(llvm, "LLVMDisposeMessage");
        P.dispMod = (void (*)(void *))dlsym(llvm, "LLVMDisposeModule");
        P.createMB = (void *(*)(const char *, size_t, const char *, int))dlsym(llvm, "LLVMCreateMemoryBufferWithMemoryRangeCopy");
        P.parseIR = (int (*)(void *, void *, void **, char **))dlsym(llvm, "LLVMParseIRInContext");
        P.writeBC = (void *(*)(void *))dlsym(llvm, "LLVMWriteBitcodeToMemoryBuffer");
        P.mbStart = (const char *(*)(void *))dlsym(llvm, "LLVMGetBufferStart");
        P.mbSize = (size_t (*)(void *))dlsym(llvm, "LLVMGetBufferSize");
        P.dispMB = (void (*)(void *))dlsym(llvm, "LLVMDisposeMemoryBuffer");
        P.ready = P.llvmCtxCreate && P.genIR && P.printMod && P.createMB && P.parseIR && P.writeBC && P.mbStart && P.mbSize;
    });
    if (!P.ready) return nil;

    std::string entryName;
    std::vector<XcmGLArgInfo> args;
    NSData *mtlb = nil;
    {
        std::lock_guard<std::mutex> guard(P.lock);
        void *lctx = P.llvmCtxCreate();
        if (!lctx) return nil;
        void *mod = P.genIR(lctx, glCoreIR.bytes, glCoreIR.length);
        if (!mod) {
            if (P.llvmCtxDispose) P.llvmCtxDispose(lctx);
            return nil;
        }
        char *rawTxt = P.printMod(mod);
        std::string irText = rawTxt ? rawTxt : "";
        if (rawTxt && P.dispMsg) P.dispMsg(rawTxt);
        if (P.dispMod) P.dispMod(mod);

        xcmParseGLAirMetadata(irText, ftype, entryName, args);
        if (entryName.empty()) {
            entryName = (ftype == MTLFunctionTypeVertex)   ? "Vertex_State_Program" :
                        (ftype == MTLFunctionTypeFragment) ? "Fragment_State_Program" : "#main";
        }
        xcmNormalizeGLAirIR(irText);

        // LLVMParseIRInContext takes ownership of mbIn regardless of success/failure.
        void *mbIn = P.createMB(irText.data(), irText.size(), "glair", 0);
        void *mod2 = nullptr;
        char *parseErr = nullptr;
        int rc = P.parseIR(lctx, mbIn, &mod2, &parseErr);
        if (rc != 0 || !mod2) {
            os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: GL AIR parse failed: %{public}s", parseErr ?: "?");
            if (parseErr && P.dispMsg) P.dispMsg(parseErr);
            if (P.llvmCtxDispose) P.llvmCtxDispose(lctx);
            return nil;
        }
        if (parseErr && P.dispMsg) P.dispMsg(parseErr);
        void *bcMB = P.writeBC(mod2);
        if (bcMB) {
            uint8_t fnTypeByte = (ftype == MTLFunctionTypeVertex) ? 0 :
                                 (ftype == MTLFunctionTypeFragment) ? 1 : 2;
            mtlb = xcmWrapAirBitcodeInMTLB((const uint8_t *)P.mbStart(bcMB), P.mbSize(bcMB), entryName.c_str(), fnTypeByte);
            if (P.dispMB) P.dispMB(bcMB);
        }
        if (P.dispMod) P.dispMod(mod2);
        if (P.llvmCtxDispose) P.llvmCtxDispose(lctx);
    }
    if (!mtlb) return nil;

    NSError *libErr = nil;
    XcmLibrary *lib = xcmDev_newLibraryFromNSData(dev, mtlb, "glcoreir", &libErr);
    if (!lib) return nil;
    id fn = [lib newFunctionWithName:[NSString stringWithUTF8String:entryName.c_str()]];
    if ([fn isKindOfClass:[XcmFunction class]]) {
        ((XcmFunction *)fn)->_glArgs = std::move(args);
    }
    if (xcmTraceOn()) {
        fprintf(stderr, "XCM GLCoreIR -> %s (type=%lu, args=%zu) -> fn=%p\n",
                entryName.c_str(), (unsigned long)ftype,
                [fn isKindOfClass:[XcmFunction class]] ? ((XcmFunction *)fn)->_glArgs.size() : 0,
                (__bridge void *)fn);
    }
    return fn;
}

static id xcmDev_newFunctionWithGLCoreIR(id self, SEL _cmd, void *ir, dispatch_data_t desc, NSUInteger ftype) {
    Class base = objc_getClass("_MTLDevice");
    Method origM = base ? class_getInstanceMethod(base, _cmd) : nullptr;
    if (!origM) return nil;
    IMP origImp = method_getImplementation(origM);
    id origFn = ((id (*)(id, SEL, void *, dispatch_data_t, NSUInteger))origImp)(self, _cmd, ir, desc, ftype);
    if (!origFn) return nil;
    NSData *bcData = nil;
    SEL bcSel = sel_registerName("bitcodeData");
    if ([origFn respondsToSelector:bcSel])
        bcData = ((id (*)(id, SEL))objc_msgSend)(origFn, bcSel);
    if (!bcData) {
        SEL bcIntSel = sel_registerName("bitcodeDataInternal");
        if ([origFn respondsToSelector:bcIntSel])
            bcData = ((id (*)(id, SEL))objc_msgSend)(origFn, bcIntSel);
    }
    if (!bcData || bcData.length == 0) return nil;
    return xcmCompileGLCoreIRToFunction(self, bcData, (MTLFunctionType)ftype);
}
static id xcmDev_newComputePSO(id self, SEL, id<MTLFunction> fn, NSError **error) {
    if (!gXm2vDevice || ![fn isKindOfClass:[XcmFunction class]] || !((XcmFunction *)fn)->_handle) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorInternal, "Invalid function");
        return nil;
    }
    Xm2vComputePipeline *pso = xm2v_compute_pipeline_new(gXm2vDevice, ((XcmFunction *)fn)->_handle);
    if (!pso) {
        static int sCpsoFailLogs = 0;
        if (sCpsoFailLogs < 20) {
            sCpsoFailLogs++;
            os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: newComputePSO failed (fn=%{public}s): %{public}s",
                         fn.name.UTF8String ?: "?", xm2v_last_error() ?: "?");
        }
    }
    if (xcmTraceOn() || !pso) {
        fprintf(stderr, "XCM newComputePSO(%s) -> %p err=%s\n",
                fn.name.UTF8String ?: "?", (void *)pso, pso ? "ok" : xm2v_last_error());
    }
    if (!pso) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorCompileFailure, "Compute PSO failed");
        return nil;
    }
    return [[XcmComputePipeline alloc] initWithHandle:pso device:self];
}
static id xcmDev_newComputePSOOpts(id self, SEL, id<MTLFunction> fn, MTLPipelineOption, MTLComputePipelineReflection **refl, NSError **error) {
    if (refl) *refl = nil;
    return xcmDev_newComputePSO(self, nullptr, fn, error);
}
static void xcmCollectLinkedFunctions(MTLLinkedFunctions *linked,
                                      std::vector<Xm2vFunction *> &pubOut,
                                      std::vector<Xm2vFunction *> &privOut) {
    if (!linked) return;
    auto push = [](NSArray<id<MTLFunction>> *arr, std::vector<Xm2vFunction *> &dst) {
        for (id fn in arr) {
            if ([fn isKindOfClass:[XcmFunction class]] && ((XcmFunction *)fn)->_handle)
                dst.push_back(((XcmFunction *)fn)->_handle);
        }
    };
    push(linked.functions, pubOut);
    push(linked.binaryFunctions, pubOut);
    push(linked.privateFunctions, privOut);
}

static id xcmDev_newComputePSODesc(id self, SEL, MTLComputePipelineDescriptor *desc, MTLPipelineOption opts, MTLComputePipelineReflection **refl, NSError **error) {
    (void)opts;
    if (refl) *refl = nil;
    if (!gXm2vDevice || !desc || ![desc.computeFunction isKindOfClass:[XcmFunction class]] || !((XcmFunction *)desc.computeFunction)->_handle) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorInternal, "Invalid compute pipeline descriptor");
        return nil;
    }
    std::vector<Xm2vFunction *> pubLinked, privLinked;
    xcmCollectLinkedFunctions(desc.linkedFunctions, pubLinked, privLinked);
    Xm2vComputePipeline *pso = (pubLinked.empty() && privLinked.empty())
        ? xm2v_compute_pipeline_new(gXm2vDevice, ((XcmFunction *)desc.computeFunction)->_handle)
        : xm2v_compute_pipeline_new_with_linked(
              gXm2vDevice, ((XcmFunction *)desc.computeFunction)->_handle,
              pubLinked.empty() ? nullptr : pubLinked.data(), (uint32_t)pubLinked.size(),
              privLinked.empty() ? nullptr : privLinked.data(), (uint32_t)privLinked.size());
    if (!pso) {
        static int sCpsoDescFailLogs = 0;
        if (sCpsoDescFailLogs < 20) {
            sCpsoDescFailLogs++;
            os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: newComputePSODesc failed (fn=%{public}s): %{public}s",
                         desc.computeFunction.name.UTF8String ?: "?", xm2v_last_error() ?: "?");
        }
    }
    if (xcmTraceOn() || !pso) {
        fprintf(stderr, "XCM newComputePSODesc(%s, linked=%zu+%zu) -> %p err=%s\n",
                desc.computeFunction.name.UTF8String ?: "?", pubLinked.size(), privLinked.size(),
                (void *)pso, pso ? "ok" : xm2v_last_error());
    }
    if (!pso) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorCompileFailure, "Compute PSO failed");
        return nil;
    }
    return [[XcmComputePipeline alloc] initWithHandle:pso device:self];
}
static void xcmDev_newComputePSOAsync(id self, SEL, id<MTLFunction> fn, void (^handler)(id<MTLComputePipelineState>, NSError *)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{   // not inside the call: see xcmDev_newRenderPSOAsync
        NSError *err = nil;
        id pso = xcmDev_newComputePSO(self, nullptr, fn, &err);
        if (handler) handler(pso, err);
    });
}
static id xcmDev_newRenderPSO(id self, SEL, MTLRenderPipelineDescriptor *desc, NSError **error) {
    if (!gXm2vDevice || !desc || ![desc.vertexFunction isKindOfClass:[XcmFunction class]] || !((XcmFunction *)desc.vertexFunction)->_handle) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorInternal, "Invalid render pipeline descriptor");
        return nil;
    }
    Xm2vRenderPipelineDesc rd = {};
    rd.vertex_function = ((XcmFunction *)desc.vertexFunction)->_handle;
    if (desc.fragmentFunction && [desc.fragmentFunction isKindOfClass:[XcmFunction class]])
        rd.fragment_function = ((XcmFunction *)desc.fragmentFunction)->_handle;
    std::vector<Xm2vFunction *> vPub, vPriv, fPub, fPriv;
    xcmCollectLinkedFunctions(desc.vertexLinkedFunctions, vPub, vPriv);
    xcmCollectLinkedFunctions(desc.fragmentLinkedFunctions, fPub, fPriv);
    rd.vertex_linked_functions = vPub.empty() ? nullptr : vPub.data();
    rd.vertex_linked_function_count = (uint32_t)vPub.size();
    rd.vertex_private_linked_functions = vPriv.empty() ? nullptr : vPriv.data();
    rd.vertex_private_linked_function_count = (uint32_t)vPriv.size();
    rd.fragment_linked_functions = fPub.empty() ? nullptr : fPub.data();
    rd.fragment_linked_function_count = (uint32_t)fPub.size();
    rd.fragment_private_linked_functions = fPriv.empty() ? nullptr : fPriv.data();
    rd.fragment_private_linked_function_count = (uint32_t)fPriv.size();
    rd.color_attachment_count = 8;
    for (int i = 0; i < 8; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *ca = desc.colorAttachments[i];
        if (ca && ca.pixelFormat != MTLPixelFormatInvalid) {
            rd.color_attachments[i].pixel_format = (uint64_t)ca.pixelFormat;
            rd.color_attachments[i].blending_enabled = ca.isBlendingEnabled;
            rd.color_attachments[i].rgb_blend_op = (uint64_t)ca.rgbBlendOperation;
            rd.color_attachments[i].alpha_blend_op = (uint64_t)ca.alphaBlendOperation;
            rd.color_attachments[i].src_rgb_blend = (uint64_t)ca.sourceRGBBlendFactor;
            rd.color_attachments[i].dst_rgb_blend = (uint64_t)ca.destinationRGBBlendFactor;
            rd.color_attachments[i].src_alpha_blend = (uint64_t)ca.sourceAlphaBlendFactor;
            rd.color_attachments[i].dst_alpha_blend = (uint64_t)ca.destinationAlphaBlendFactor;
            rd.color_attachments[i].write_mask = (uint64_t)ca.writeMask;
        }
    }
    rd.depth_attachment_pixel_format = (uint64_t)desc.depthAttachmentPixelFormat;
    rd.stencil_attachment_pixel_format = (uint64_t)desc.stencilAttachmentPixelFormat;
    rd.sample_count = desc.rasterSampleCount;
    rd.alpha_to_coverage = desc.isAlphaToCoverageEnabled;
    rd.alpha_to_one = desc.isAlphaToOneEnabled;
    rd.rasterization_enabled = desc.isRasterizationEnabled;
    rd.input_primitive_topology = (uint64_t)desc.inputPrimitiveTopology;
    std::vector<Xm2vVertexAttribute> vattrs;
    std::vector<Xm2vVertexLayout> vlayouts;
    if (MTLVertexDescriptor *vd = desc.vertexDescriptor) {
        for (NSUInteger i = 0; i < 31; i++) {
            MTLVertexAttributeDescriptor *a = vd.attributes[i];
            if (a && a.format != MTLVertexFormatInvalid) {
                Xm2vVertexAttribute xa = {};
                xa.index = (uint32_t)i;
                xa.format = (uint64_t)a.format;
                xa.offset = (uint32_t)a.offset;
                xa.buffer_index = (uint32_t)a.bufferIndex;
                vattrs.push_back(xa);
            }
            MTLVertexBufferLayoutDescriptor *l = vd.layouts[i];
            if (l && (l.stride != 0 || l.stride == MTLBufferLayoutStrideDynamic)) {
                Xm2vVertexLayout xl = {};
                xl.index = (uint32_t)i;
                xl.dynamic_stride = (l.stride == MTLBufferLayoutStrideDynamic);
                xl.stride = xl.dynamic_stride ? 0 : (uint64_t)l.stride;
                xl.step_function = (uint64_t)l.stepFunction;
                xl.step_rate = (uint32_t)l.stepRate;
                vlayouts.push_back(xl);
            }
        }
    }
    rd.vertex_attributes = vattrs.empty() ? nullptr : vattrs.data();
    rd.vertex_attribute_count = (uint32_t)vattrs.size();
    rd.vertex_layouts = vlayouts.empty() ? nullptr : vlayouts.data();
    rd.vertex_layout_count = (uint32_t)vlayouts.size();
    Xm2vRenderPipeline *pso = xm2v_render_pipeline_new(gXm2vDevice, &rd);
    if (!pso) {
        // Retry once with unspecified declared function constants defaulted to zero
        // (QuartzCore/RenderBox omit default-false constants that gate stage_in attributes / color inputs).
        auto rebuildZeroRest = [](id fnObj) -> Xm2vFunction * {
            if (!fnObj || ![fnObj isKindOfClass:[XcmFunction class]]) return nullptr;
            XcmFunction *xf = (XcmFunction *)fnObj;
            if (!xf->_library || !xf->_library->_handle) return nullptr;
            NSString *srcName = xf->_sourceName ?: xf->_name;
            if (!srcName) return nullptr;
            std::vector<Xm2vConstant> constants;
            std::deque<std::string> nameStorage;
            std::deque<std::vector<uint8_t>> byteStorage;
            xcmExtractConstants(xf->_constantValues, constants, nameStorage, byteStorage);
            return xm2v_library_new_function_specialized_zero_rest(
                xf->_library->_handle, srcName.UTF8String,
                constants.empty() ? nullptr : constants.data(), (uint32_t)constants.size());
        };
        Xm2vFunction *zv = rebuildZeroRest(desc.vertexFunction);
        Xm2vFunction *zf = desc.fragmentFunction ? rebuildZeroRest(desc.fragmentFunction) : nullptr;
        if (zv || zf) {
            Xm2vRenderPipelineDesc rd2 = rd;
            if (zv) rd2.vertex_function = zv;
            if (zf) rd2.fragment_function = zf;
            pso = xm2v_render_pipeline_new(gXm2vDevice, &rd2);
            if (xcmTraceOn()) {
                fprintf(stderr, "XCM newRenderPSO zeroRest retry(v=%s,f=%s) -> %p err=%s\n",
                        desc.vertexFunction.name.UTF8String ?: "?",
                        desc.fragmentFunction.name.UTF8String ?: "-",
                        (void *)pso, pso ? "ok" : xm2v_last_error());
            }
            if (zv) xm2v_function_release(zv);
            if (zf) xm2v_function_release(zf);
        }
    }
    // If Metal's vertex/fragment shader declares a stage_in attribute or color input attachment
    // that the descriptor omitted (e.g. QuartzCore Vfx unused attribute 4, or sparse RenderBox
    // color attachments), fill the missing slot with a safe default and retry.
    for (int attempt = 0; !pso && attempt < 8; attempt++) {
        const char *err = xm2v_last_error();
        if (!err) break;
        unsigned missingIdx = 0;
        if (const char *va = strstr(err, "InvalidDescriptor(VertexAttribute { attribute: ")) {
            if (sscanf(va, "InvalidDescriptor(VertexAttribute { attribute: %u", &missingIdx) == 1 && missingIdx < 31) {
                bool exists = false;
                for (const auto &a : vattrs) if (a.index == missingIdx) { exists = true; break; }
                if (exists) break;
                uint32_t bufIdx = vlayouts.empty() ? 0 : vlayouts[0].index;
                if (vlayouts.empty()) {
                    Xm2vVertexLayout xl = {};
                    xl.index = 0; xl.stride = 16; xl.step_function = (uint64_t)MTLVertexStepFunctionConstant; xl.step_rate = 0;
                    vlayouts.push_back(xl);
                }
                Xm2vVertexAttribute xa = {};
                xa.index = missingIdx;
                xa.format = (uint64_t)MTLVertexFormatFloat4;
                xa.offset = 0;
                xa.buffer_index = bufIdx;
                vattrs.push_back(xa);
                rd.vertex_attributes = vattrs.data();
                rd.vertex_attribute_count = (uint32_t)vattrs.size();
                rd.vertex_layouts = vlayouts.data();
                rd.vertex_layout_count = (uint32_t)vlayouts.size();
                pso = xm2v_render_pipeline_new(gXm2vDevice, &rd);
                if (xcmTraceOn()) fprintf(stderr, "XCM newRenderPSO missing-vattr(%u) retry -> %p err=%s\n", missingIdx, (void *)pso, pso ? "ok" : xm2v_last_error());
                continue;
            }
        }
        if (const char *ca = strstr(err, "InvalidDescriptor(ColorAttachment { index: ")) {
            if (sscanf(ca, "InvalidDescriptor(ColorAttachment { index: %u", &missingIdx) == 1 && missingIdx < 8) {
                if (rd.color_attachments[missingIdx].pixel_format != 0) break;
                uint64_t fallbackFmt = rd.color_attachments[0].pixel_format ? rd.color_attachments[0].pixel_format : (uint64_t)MTLPixelFormatRGBA16Float;
                rd.color_attachments[missingIdx].pixel_format = fallbackFmt;
                rd.color_attachments[missingIdx].write_mask = (uint64_t)MTLColorWriteMaskAll;
                pso = xm2v_render_pipeline_new(gXm2vDevice, &rd);
                if (xcmTraceOn()) fprintf(stderr, "XCM newRenderPSO missing-color(%u) retry -> %p err=%s\n", missingIdx, (void *)pso, pso ? "ok" : xm2v_last_error());
                continue;
            }
        }
        break;
    }
    if (!pso) {
        static int sPsoFailLogs = 0;
        if (sPsoFailLogs < 20) {
            sPsoFailLogs++;
            os_log_error(OS_LOG_DEFAULT,
                         "XnuCpuMetal: newRenderPSO failed (v=%{public}s f=%{public}s fmt0=%llu): %{public}s",
                         desc.vertexFunction.name.UTF8String ?: "?",
                         desc.fragmentFunction.name.UTF8String ?: "-",
                         (unsigned long long)rd.color_attachments[0].pixel_format,
                         xm2v_last_error() ?: "?");
        }
    }
    if (xcmTraceOn() || !pso) {
        const auto &c0 = rd.color_attachments[0];
        fprintf(stderr, "XCM newRenderPSO(v=%s,f=%s, fmt0=%llu blend=%d[op=%llu/%llu rgb=%llu,%llu a=%llu,%llu] mask=0x%llx, vl=%zu+%zu, fl=%zu+%zu) -> %p err=%s\n",
                desc.vertexFunction.name.UTF8String ?: "?",
                desc.fragmentFunction.name.UTF8String ?: "-",
                (unsigned long long)c0.pixel_format, (int)c0.blending_enabled,
                (unsigned long long)c0.rgb_blend_op, (unsigned long long)c0.alpha_blend_op,
                (unsigned long long)c0.src_rgb_blend, (unsigned long long)c0.dst_rgb_blend,
                (unsigned long long)c0.src_alpha_blend, (unsigned long long)c0.dst_alpha_blend,
                (unsigned long long)c0.write_mask,
                vPub.size(), vPriv.size(), fPub.size(), fPriv.size(),
                (void *)pso, pso ? "ok" : xm2v_last_error());
        if (!pso && !vattrs.empty()) {
            fprintf(stderr, "  vattrs(%zu):", vattrs.size());
            for (const auto &a : vattrs) fprintf(stderr, " [idx=%u fmt=%llu off=%u buf=%u]", a.index, a.format, a.offset, a.buffer_index);
            fprintf(stderr, "\n  vlayouts(%zu):", vlayouts.size());
            for (const auto &l : vlayouts) fprintf(stderr, " [idx=%u stride=%llu dyn=%d step=%llu rate=%u]", l.index, l.stride, l.dynamic_stride, l.step_function, l.step_rate);
            fprintf(stderr, "\n");
        }
        if (!pso && desc.fragmentLinkedFunctions) {
            MTLLinkedFunctions *fl = desc.fragmentLinkedFunctions;
            fprintf(stderr, "  fl.functions=%lu binary=%lu private=%lu groups=%lu\n",
                    (unsigned long)fl.functions.count, (unsigned long)fl.binaryFunctions.count,
                    (unsigned long)fl.privateFunctions.count, (unsigned long)fl.groups.count);
            for (id fn in fl.functions)
                fprintf(stderr, "    fn: %s (%s)\n", object_getClassName(fn), [fn respondsToSelector:@selector(name)] ? [[fn name] UTF8String] : "?");
            for (id fn in fl.privateFunctions)
                fprintf(stderr, "    priv: %s (%s)\n", object_getClassName(fn), [fn respondsToSelector:@selector(name)] ? [[fn name] UTF8String] : "?");
            for (id fn in fl.binaryFunctions)
                fprintf(stderr, "    bin: %s (%s)\n", object_getClassName(fn), [fn respondsToSelector:@selector(name)] ? [[fn name] UTF8String] : "?");
        }
    }
    if (!pso) {
        if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorCompileFailure, "Render PSO failed");
        return nil;
    }
    XcmRenderPipeline *rp = [[XcmRenderPipeline alloc] initWithHandle:pso device:self];
    if (rp) {
        rp->_vName = [desc.vertexFunction.name copy];
        rp->_fName = [desc.fragmentFunction.name copy];
        rp->_blendEnabled = rd.color_attachments[0].blending_enabled ? YES : NO;
        rp->_writeMask = rd.color_attachments[0].write_mask;
    }
    return rp;
}
static id xcmMakeGLArg(const XcmGLArgInfo &info) {
    XcmGLArgument *a = [[XcmGLArgument alloc] init];
    a->_info = info;
    return a;
}

static id xcmBuildGLRenderReflection(MTLRenderPipelineDescriptor *desc, XcmFunction *vf, XcmFunction *ff) {
    if (!vf && !ff) return nil;
    bool hasGL = (vf && (!vf->_glArgs.empty() || vf->_glPluginData != nil)) ||
                 (ff && (!ff->_glArgs.empty() || ff->_glPluginData != nil));
    if (!hasGL) return nil;

    NSMutableArray *vArgs = [NSMutableArray array];
    if (MTLVertexDescriptor *vd = desc.vertexDescriptor) {
        std::vector<NSUInteger> seenBufs;
        for (NSUInteger i = 0; i < 31; i++) {
            MTLVertexAttributeDescriptor *a = vd.attributes[i];
            if (!a || a.format == MTLVertexFormatInvalid) continue;
            NSUInteger bIdx = a.bufferIndex;
            MTLVertexBufferLayoutDescriptor *l = vd.layouts[bIdx];
            if (!l || (l.stride == 0 && l.stride != MTLBufferLayoutStrideDynamic)) continue;
            bool dup = false;
            for (NSUInteger sb : seenBufs) if (sb == bIdx) { dup = true; break; }
            if (!dup) seenBufs.push_back(bIdx);
        }
        for (NSUInteger i = 0; i < 31; i++) {
            MTLVertexBufferLayoutDescriptor *l = vd.layouts[i];
            if (!l || (l.stride == 0 && l.stride != MTLBufferLayoutStrideDynamic)) continue;
            bool dup = false;
            for (NSUInteger sb : seenBufs) if (sb == i) { dup = true; break; }
            if (!dup) seenBufs.push_back(i);
        }
        for (size_t k = 0; k < seenBufs.size(); k++) {
            XcmGLArgInfo info;
            info.name = "vertexBuffer." + std::to_string((unsigned long)k);
            info.type = MTLArgumentTypeBuffer;
            info.index = seenBufs[k];
            [vArgs addObject:xcmMakeGLArg(info)];
        }
    }
    if (vf) {
        for (const auto &g : vf->_glArgs) [vArgs addObject:xcmMakeGLArg(g)];
    }

    NSMutableArray *fArgs = [NSMutableArray array];
    if (ff) {
        for (const auto &g : ff->_glArgs) [fArgs addObject:xcmMakeGLArg(g)];
    }

    XcmGLRenderPipelineReflection *refl = [[XcmGLRenderPipelineReflection alloc] init];
    refl->_vertexArgs = vArgs;
    refl->_fragmentArgs = fArgs;
    if (ff && ff->_name) {
        refl->_fragmentPluginData = [NSPropertyListSerialization
            dataWithPropertyList:@{@"LinkerScript_function_name": ff->_name}
                          format:NSPropertyListBinaryFormat_v1_0
                         options:0
                           error:nil];
    }
    return refl;
}

static id xcmDev_newRenderPSOOpts(id self, SEL, MTLRenderPipelineDescriptor *desc, MTLPipelineOption, MTLRenderPipelineReflection **refl, NSError **error) {
    id pso = xcmDev_newRenderPSO(self, nullptr, desc, error);
    if (refl) {
        if (pso && desc) {
            XcmFunction *vf = [desc.vertexFunction isKindOfClass:[XcmFunction class]] ? (XcmFunction *)desc.vertexFunction : nil;
            XcmFunction *ff = [desc.fragmentFunction isKindOfClass:[XcmFunction class]] ? (XcmFunction *)desc.fragmentFunction : nil;
            *refl = xcmBuildGLRenderReflection(desc, vf, ff);
        } else {
            *refl = nil;
        }
    }
    return pso;
}
// The forms that answer through a handler. _MTLDevice's own (what the device class gets for a selector it does not
// list) return without ever calling it: the caller waits for its pipeline for ever. Off the caller's thread, as
// Metal's are: the caller may hold a lock its handler takes. The descriptor is the caller's to change after the call.
static void xcmDev_newRenderPSOAsync(id self, SEL, MTLRenderPipelineDescriptor *desc, void (^handler)(id<MTLRenderPipelineState>, NSError *)) {
    desc = [desc copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        id pso = xcmDev_newRenderPSO(self, nullptr, desc, &err);
        if (handler) handler(pso, err);
    });
}
static void xcmDev_newRenderPSOOptsAsync(id self, SEL, MTLRenderPipelineDescriptor *desc, MTLPipelineOption,
                                         void (^handler)(id<MTLRenderPipelineState>, MTLRenderPipelineReflection *, NSError *)) {
    xcmDev_newRenderPSOAsync(self, nullptr, desc, ^(id<MTLRenderPipelineState> pso, NSError *err) { if (handler) handler(pso, nil, err); });
}
static void xcmDev_newComputePSOOptsAsync(id self, SEL, id<MTLFunction> fn, MTLPipelineOption,
                                          void (^handler)(id<MTLComputePipelineState>, MTLComputePipelineReflection *, NSError *)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        id pso = xcmDev_newComputePSO(self, nullptr, fn, &err);
        if (handler) handler(pso, nil, err);
    });
}
static void xcmDev_newComputePSODescAsync(id self, SEL, MTLComputePipelineDescriptor *desc, MTLPipelineOption opts,
                                          void (^handler)(id<MTLComputePipelineState>, MTLComputePipelineReflection *, NSError *)) {
    desc = [desc copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        id pso = xcmDev_newComputePSODesc(self, nullptr, desc, opts, nullptr, &err);
        if (handler) handler(pso, nil, err);
    });
}
static id xcmDev_newSampler(id self, SEL, MTLSamplerDescriptor *desc) {
    if (!gXm2vDevice || !desc) return nil;
    Xm2vSamplerDesc sd = {};
    sd.min_filter = (uint64_t)desc.minFilter;
    sd.mag_filter = (uint64_t)desc.magFilter;
    sd.mip_filter = (uint64_t)desc.mipFilter;
    sd.s_address_mode = (uint64_t)desc.sAddressMode;
    sd.t_address_mode = (uint64_t)desc.tAddressMode;
    sd.r_address_mode = (uint64_t)desc.rAddressMode;
    sd.border_color = (uint64_t)desc.borderColor;
    sd.max_anisotropy = desc.maxAnisotropy;
    sd.compare_function = (uint64_t)desc.compareFunction;
    sd.lod_min_clamp = desc.lodMinClamp;
    sd.lod_max_clamp = desc.lodMaxClamp;
    sd.normalized_coordinates = desc.normalizedCoordinates;
    Xm2vSampler *s = xm2v_sampler_new(gXm2vDevice, &sd);
    return s ? [[XcmSampler alloc] initWithHandle:s device:self] : nil;
}
static id xcmDev_newDepthStencil(id self, SEL, MTLDepthStencilDescriptor *desc) {
    if (!gXm2vDevice || !desc) return nil;
    Xm2vDepthStencilDesc dsd = {};
    dsd.depth_compare_function = (uint64_t)desc.depthCompareFunction;
    dsd.depth_write_enabled = desc.isDepthWriteEnabled;
    auto fillStencil = [](MTLStencilDescriptor *s, Xm2vStencilDesc &dst) {
        if (!s) return;
        dst.enabled = true;
        dst.stencil_compare_function = (uint64_t)s.stencilCompareFunction;
        dst.stencil_failure_operation = (uint64_t)s.stencilFailureOperation;
        dst.depth_failure_operation = (uint64_t)s.depthFailureOperation;
        dst.depth_stencil_pass_operation = (uint64_t)s.depthStencilPassOperation;
        dst.read_mask = s.readMask;
        dst.write_mask = s.writeMask;
    };
    fillStencil(desc.frontFaceStencil, dsd.front_face_stencil);
    fillStencil(desc.backFaceStencil, dsd.back_face_stencil);
    Xm2vDepthStencil *ds = xm2v_depth_stencil_new(gXm2vDevice, &dsd);
    if (!ds) return nil;
    XcmDepthStencil *obj = [[XcmDepthStencil alloc] initWithHandle:ds device:self];
    if (obj) {
        auto stencilWrites = [](MTLStencilDescriptor *st) -> BOOL {
            return st && st.writeMask != 0 &&
                   (st.stencilFailureOperation != MTLStencilOperationKeep ||
                    st.depthFailureOperation != MTLStencilOperationKeep ||
                    st.depthStencilPassOperation != MTLStencilOperationKeep);
        };
        auto stencilReads = [](MTLStencilDescriptor *st) -> BOOL {
            return st && ((st.stencilCompareFunction != MTLCompareFunctionAlways && st.readMask != 0) ||
                          st.stencilFailureOperation != MTLStencilOperationKeep ||
                          st.depthFailureOperation != MTLStencilOperationKeep ||
                          st.depthStencilPassOperation != MTLStencilOperationKeep);
        };
        auto stencilUsesDepth = [](MTLStencilDescriptor *st) -> BOOL {
            return st && (st.depthFailureOperation != MTLStencilOperationKeep ||
                          st.depthStencilPassOperation != MTLStencilOperationKeep);
        };
        MTLStencilDescriptor *fs = desc.frontFaceStencil;
        MTLStencilDescriptor *bs = desc.backFaceStencil;
        obj->_writesDepth = desc.isDepthWriteEnabled;
        obj->_readsDepth = (desc.depthCompareFunction != MTLCompareFunctionAlways) ||
                           desc.isDepthWriteEnabled || stencilUsesDepth(fs) || stencilUsesDepth(bs);
        obj->_writesStencil = stencilWrites(fs) || stencilWrites(bs);
        obj->_readsStencil = stencilReads(fs) || stencilReads(bs);
    }
    return obj;
}
static id xcmDev_newEvent(id self, SEL) {
    if (!gXm2vDevice) return nil;
    Xm2vEvent *ev = xm2v_event_new(gXm2vDevice);
    return ev ? [[XcmEvent alloc] initWithHandle:ev device:self] : nil;
}
static id xcmDev_newSharedEvent(id self, SEL) {
    (void)self;
    if (!gXm2vDevice) return nil;
    Xm2vSharedEvent *ev = xm2v_shared_event_new(gXm2vDevice);
    return ev ? [[XcmSharedEvent alloc] initWithHandle:ev] : nil;
}
static id xcmDev_newSharedEventOpts(id self, SEL, NSUInteger options) {
    (void)options;
    return xcmDev_newSharedEvent(self, nullptr);
}
static id xcmDev_newSharedEventWithHandle(id self, SEL, MTLSharedEventHandle *handle) {
    (void)self;
    if (!gXm2vDevice || !handle || ![(id)handle isKindOfClass:[XcmSharedEventHandle class]]) return nil;
    Xm2vSharedEvent *ev = xm2v_shared_event_new_with_handle(gXm2vDevice, ((XcmSharedEventHandle *)handle)->_handle);
    return ev ? [[XcmSharedEvent alloc] initWithHandle:ev] : nil;
}
static id xcmDev_newFence(id self, SEL) {
    if (!gXm2vDevice) return nil;
    Xm2vFence *f = xm2v_fence_new(gXm2vDevice);
    return f ? [[XcmFence alloc] initWithHandle:f device:self] : nil;
}
static id xcmDev_newHeap(id self, SEL, MTLHeapDescriptor *desc) {
    if (xcmTraceOn()) fprintf(stderr, "XCM newHeap(size=%lu storage=%lu)\n", (unsigned long)(desc ? desc.size : 0), (unsigned long)(desc ? desc.storageMode : 0));
    if (!desc) return nil;
    return [[XcmHeap alloc] initWithDevice:self descriptor:desc];
}
static MTLSizeAndAlign xcmDev_heapTexSizeAndAlign(id, SEL, MTLTextureDescriptor *desc) {
    NSUInteger w = desc ? MAX(1ul, desc.width) : 1;
    NSUInteger h = desc ? MAX(1ul, desc.height) : 1;
    NSUInteger d = desc ? MAX(1ul, desc.depth) : 1;
    NSUInteger sz = ((w * h * d * 16 + 255) & ~255ul);
    return MTLSizeAndAlign{sz, 256};
}
static MTLSizeAndAlign xcmDev_heapBufSizeAndAlign(id, SEL, NSUInteger len, MTLResourceOptions) { return MTLSizeAndAlign{len, 256}; }

// Metal's loader picks a slice of a binary archive / fat metallib by [device targetDeviceArchitecture] (cpuType, cpuSubtype);
// nil asserts in +[MTLLoader sliceIDForDevice:...]. This device runs AIR (through metal2vulkan), so it names the AIR type.
static id xcmDev_targetDeviceArchitecture(id, SEL) {
    static id arch;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        int type = 0x01000017, subtype = 0;
        if (const char *e = getenv("XNU_CPU_METAL_ARCH_TYPE")) type = (int)strtol(e, nullptr, 0);
        if (const char *e = getenv("XNU_CPU_METAL_ARCH_SUBTYPE")) subtype = (int)strtol(e, nullptr, 0);
        // Metal's internal MTLTargetDeviceArchitecture (cpuType, subType, driverVersion), not the public MTLArchitecture.
        Class c = objc_getClass("MTLTargetDeviceArchitecture");
        if (c) {
            arch = [[c alloc] init];
            ((void (*)(id, SEL, unsigned))objc_msgSend)(arch, sel_registerName("setCpuType:"), (unsigned)type);
            ((void (*)(id, SEL, unsigned))objc_msgSend)(arch, sel_registerName("setSubType:"), (unsigned)subtype);
            unsigned long long dv = 0;
            if (const char *e = getenv("XNU_CPU_METAL_DRIVER_VERSION")) dv = strtoull(e, nullptr, 0);
            ((void (*)(id, SEL, unsigned long long))objc_msgSend)(arch, sel_registerName("setDriverVersion:"), dv);
        }
        if (xcmTraceOn()) fprintf(stderr, "XCM targetDeviceArchitecture -> %p (0x%x/%d)\n", (__bridge void *)arch, type, subtype);
    });
    return arch;
}

static MTLArgumentBuffersTier xcmDev_argBufTier(id, SEL) { return MTLArgumentBuffersTier2; }
static BOOL xcmDev_no(id, SEL) { return NO; }
static void xcmDev_noop(id, SEL) {}
static void xcmDev_noopBool(id, SEL, BOOL) {}
static void xcmDev_noopReserve(id, SEL, NSUInteger, NSUInteger *, NSUInteger) {}
static NSUInteger xcmDev_zeroU(id, SEL) { return 0; }
static NSUInteger xcmDev_zeroU1(id, SEL, NSUInteger) { return 0; }
static NSUInteger xcmDev_singleFPConfig(id, SEL) { return 0x54; }
static NSUInteger xcmDev_halfFPConfig(id, SEL) { return 0xe; }
static NSUInteger xcmDev_maxViewportCount(id, SEL) { return 16; }
static NSUInteger xcmDev_maxArgBufSamplers(id, SEL) { return 16; }
static MTLSize xcmDev_sparseTileSize(id, SEL, MTLTextureType, MTLPixelFormat, NSUInteger) { return MTLSizeMake(0, 0, 0); }
static MTLSize xcmDev_sparseTileSizePage(id, SEL, MTLTextureType, MTLPixelFormat, NSUInteger, NSInteger) { return MTLSizeMake(0, 0, 0); }
static MTLSize xcmDev_tileSizeSparse(id, SEL, NSInteger, MTLTextureType, MTLPixelFormat, NSUInteger) { return MTLSizeMake(0, 0, 0); }
static id xcmDev_nil1(id, SEL, id) { return nil; }
static id xcmDev_nilPtr1(id, SEL, void *) { return nil; }
static id xcmDev_nil2(id, SEL, id, BOOL) { return nil; }
static id xcmDev_nilResGrp(id, SEL, const id *, NSUInteger) { return nil; }
static id xcmDev_nilICB(id, SEL, id, NSUInteger, MTLResourceOptions) { return nil; }
static id xcmDev_nilTexNoCopy(id, SEL, void *, NSUInteger, id, id) { return nil; }
static BOOL xcmDev_noMapSample(id, SEL, void *, NSUInteger, NSUInteger) { return NO; }
static BOOL xcmDev_supportsPrimitiveType(id, SEL, MTLPrimitiveType t) { return t <= MTLPrimitiveTypeTriangleStrip; }
static int xcmDev_getSurfaceMode(id, SEL, uint64_t *mode, uint32_t *w, uint32_t *h, uint32_t sid) {
    uint32_t kMode = 0, kw = 0, kh = 0, kids[4] = {};
    if (xcmGlsQuery(sid, &kMode, &kw, &kh, kids)) {
        if (mode) *mode = kMode ? (uint64_t)kMode : 4ull;
        if (w) *w = kw;
        if (h) *h = kh;
        return 0;
    }
    IOSurfaceRef s = sid ? IOSurfaceLookup(sid) : nullptr;
    if (!s) return -1;
    if (mode) *mode = 0;
    if (w) *w = (uint32_t)IOSurfaceGetWidth(s);
    if (h) *h = (uint32_t)IOSurfaceGetHeight(s);
    CFRelease(s);
    return 0;
}
static id xcmDev_newTextureWithSurfaceBuffer(id self, SEL, uint32_t sid, uint32_t bufIdx) NS_RETURNS_RETAINED;
static id xcmDev_newTextureWithSurfaceBuffer(id self, SEL, uint32_t sid, uint32_t bufIdx) {
    if (!gXm2vDevice || !sid || bufIdx >= 4) return nil;
    uint32_t kMode = 0, kw = 0, kh = 0, kids[4] = {};
    if (!xcmGlsQuery(sid, &kMode, &kw, &kh, kids)) return nil;
    IOSurfaceRef s = xcmResolveOrCreateSurfaceForSlot(sid, bufIdx, kw, kh, kids[bufIdx], true);
    if (!s) return nil;
    // Mark this XcmGLDrawable IOSurface as actively composited by WindowServer so the producer
    // process flushes every frame (classic CGLSetSurface / probe_gldraw), while un-composited
    // in-process intermediates (lzc-player Pair A -> Pair B) skip GPU->CPU readback.
    IOSurfaceSetValue(s, CFSTR("XcmGLDrawableComposited"), kCFBooleanTrue);
    NSUInteger sw = IOSurfaceGetWidth(s);
    NSUInteger sh = IOSurfaceGetHeight(s);
    MTLPixelFormat fmt = ((kMode & 0xfu) == 0xfu) ? MTLPixelFormatBGR10A2Unorm : MTLPixelFormatBGRA8Unorm;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:sw height:sh mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id tex = xcmDev_newTextureIOSurface(self, nullptr, desc, s, 0);
    CFRelease(s);
    return tex;
}
static id xcmDev_newTilePSO(id, SEL, id, NSError **error) {
    if (error) *error = xcmError(MTLLibraryErrorDomain, MTLLibraryErrorUnsupported, "Tile render pipelines not supported on CPU device");
    return nil;
}
static void xcmDev_newTilePSOAsync(id self, SEL, id desc, void (^handler)(id, NSError *)) {
    NSError *err = nil;
    id pso = xcmDev_newTilePSO(self, nullptr, desc, &err);
    if (handler) handler(pso, err);
}
static id xcmDev_newBufferWithDescriptor(id self, SEL, id desc) NS_RETURNS_RETAINED;
static id xcmDev_newBufferWithDescriptor(id self, SEL, id desc) {
    if (!gXm2vDevice || !desc) return nil;
    NSUInteger len = [desc respondsToSelector:@selector(length)] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(desc, @selector(length)) : 0;
    if (len == 0) return nil;
    MTLResourceOptions opts = [desc respondsToSelector:@selector(resourceOptions)]
        ? ((MTLResourceOptions (*)(id, SEL))objc_msgSend)(desc, @selector(resourceOptions)) : MTLResourceStorageModeShared;
    void *contents = [desc respondsToSelector:@selector(contents)] ? ((void *(*)(id, SEL))objc_msgSend)(desc, @selector(contents)) : nullptr;
    BOOL noCopy = [desc respondsToSelector:@selector(noCopy)] ? ((BOOL (*)(id, SEL))objc_msgSend)(desc, @selector(noCopy)) : NO;
    if (contents && noCopy) {
        typedef void (^XcmBufDealloc)(void *, NSUInteger);
        XcmBufDealloc dealloc = nil;
        if ([desc respondsToSelector:@selector(deallocator)])
            dealloc = ((XcmBufDealloc (*)(id, SEL))objc_msgSend)(desc, @selector(deallocator));
        return xcmDev_newBufferNoCopy(self, nullptr, contents, len, opts, dealloc);
    }
    if (contents) return xcmDev_newBufferBytes(self, nullptr, contents, len, opts);
    return xcmDev_newBufferLen(self, nullptr, len, opts);
}

static Class createBackendDeviceClass(void) {
    static Class cls = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class base = objc_getClass("_MTLDevice");
        if (!base) base = [NSObject class];
        cls = objc_allocateClassPair(base, "XcmBackendDevice", 0);
        if (!cls) { cls = objc_getClass("XcmBackendDevice"); return; }

        struct Entry { const char *sel; IMP imp; const char *types; };
        static const Entry entries[] = {
            {"name", (IMP)xcmDev_name, "@16@0:8"},
            {"vendorName", (IMP)xcmDev_vendorName, "@16@0:8"},
            {"model", (IMP)xcmDev_name, "@16@0:8"},
            {"productName", (IMP)xcmDev_name, "@16@0:8"},
            {"targetDeviceArchitecture", (IMP)xcmDev_targetDeviceArchitecture, "@16@0:8"},
            {"registryID", (IMP)xcmDev_registryID, "Q16@0:8"},
            {"isLowPower", (IMP)xcmDev_isLowPower, "B16@0:8"},
            {"isHeadless", (IMP)xcmDev_isHeadless, "B16@0:8"},
            {"isRemovable", (IMP)xcmDev_isRemovable, "B16@0:8"},
            {"hasUnifiedMemory", (IMP)xcmDev_hasUnifiedMemory, "B16@0:8"},
            {"maxBufferLength", (IMP)xcmDev_maxBufferLength, "Q16@0:8"},
            {"maxThreadsPerThreadgroup", (IMP)xcmDev_maxThreadsPerThreadgroup, "{?=QQQ}16@0:8"},
            {"maxTextureWidth2D", (IMP)xcmDev_maxTex2D, "Q16@0:8"},
            {"maxTextureHeight2D", (IMP)xcmDev_maxTex2D, "Q16@0:8"},
            {"maxTextureWidth1D", (IMP)xcmDev_maxTex2D, "Q16@0:8"},
            {"maxTextureWidth3D", (IMP)xcmDev_maxTex3D, "Q16@0:8"},
            {"maxTextureHeight3D", (IMP)xcmDev_maxTex3D, "Q16@0:8"},
            {"maxTextureDepth3D", (IMP)xcmDev_maxTex3D, "Q16@0:8"},
            {"maxTextureLayers", (IMP)xcmDev_maxTexLayers, "Q16@0:8"},
            {"maxColorAttachments", (IMP)xcmDev_maxColorAtt, "Q16@0:8"},
            {"maxViewportCount", (IMP)xcmDev_maxViewportCount, "Q16@0:8"},
            {"maxArgumentBufferSamplerCount", (IMP)xcmDev_maxArgBufSamplers, "Q16@0:8"},
            {"maxThreadgroupMemoryLength", (IMP)xcmDev_maxTGMem, "Q16@0:8"},
            {"minimumLinearTextureAlignmentForPixelFormat:", (IMP)xcmDev_minLinearAlign, "Q24@0:8Q16"},
            {"minimumTextureBufferAlignmentForPixelFormat:", (IMP)xcmDev_minTileAlign, "Q24@0:8Q16"},
            {"linearTextureAlignmentBytes", (IMP)xcmDev_align16, "Q16@0:8"},
            {"iosurfaceTextureAlignmentBytes", (IMP)xcmDev_align16, "Q16@0:8"},
            {"iosurfaceReadOnlyTextureAlignmentBytes", (IMP)xcmDev_align16, "Q16@0:8"},
            {"deviceLinearTextureAlignmentBytes", (IMP)xcmDev_align16, "Q16@0:8"},
            {"deviceLinearReadOnlyTextureAlignmentBytes", (IMP)xcmDev_align16, "Q16@0:8"},
            {"readWriteTextureSupport", (IMP)xcmDev_rwTexTier, "Q16@0:8"},
            {"argumentBuffersSupport", (IMP)xcmDev_argBufTier, "Q16@0:8"},
            {"supportsSharedStorageTextures", (IMP)xcmDev_yes, "B16@0:8"},
            {"supportsRenderToLinearTextures", (IMP)xcmDev_yes, "B16@0:8"},
            {"supportsLinearTextureFromSharedBuffer", (IMP)xcmDev_yes, "B16@0:8"},
            {"supportsTextureSwizzle", (IMP)xcmDev_yes, "B16@0:8"},
            {"supportsNonPrivateDepthStencilTextures", (IMP)xcmDev_yes, "B16@0:8"},
            {"supportsUnalignedVertexFetch", (IMP)xcmDev_yes, "B16@0:8"},
            {"supportsBaseVertexInstanceDrawing", (IMP)xcmDev_yes, "B16@0:8"},
            {"supportsDepthClipMode", (IMP)xcmDev_yes, "B16@0:8"},
            {"supportsTextureCubeArray", (IMP)xcmDev_yes, "B16@0:8"},
            {"supportsNonUniformThreadgroupSize", (IMP)xcmDev_yes, "B16@0:8"},
            {"supportsProgrammableBlending", (IMP)xcmDev_yes, "B16@0:8"},
            {"isFramebufferReadSupported", (IMP)xcmDev_yes, "B16@0:8"},
            {"isDepth24Stencil8PixelFormatSupported", (IMP)xcmDev_no, "B16@0:8"},
            {"sparseTileSizeWithTextureType:pixelFormat:sampleCount:", (IMP)xcmDev_sparseTileSize, "{?=QQQ}40@0:8Q16Q24Q32"},
            {"sparseTileSizeWithTextureType:pixelFormat:sampleCount:sparsePageSize:", (IMP)xcmDev_sparseTileSizePage, "{?=QQQ}48@0:8Q16Q24Q32q40"},
            {"tileSizeWithSparsePageSize:textureType:pixelFormat:sampleCount:", (IMP)xcmDev_tileSizeSparse, "{?=QQQ}48@0:8q16Q24Q32Q40"},
            {"supportsTextureSampleCount:", (IMP)xcmDev_supportsSampleCount, "B24@0:8Q16"},
            {"supportsSampleCount:", (IMP)xcmDev_supportsSampleCount, "B24@0:8Q16"},
            {"supportsFeatureSet:", (IMP)xcmDev_supportsFeatureSet, "B24@0:8Q16"},
            {"supportsFamily:", (IMP)xcmDev_supportsFamily, "B24@0:8q16"},
            {"singleFPConfig", (IMP)xcmDev_singleFPConfig, "Q16@0:8"},
            {"doubleFPConfig", (IMP)xcmDev_zeroU, "Q16@0:8"},
            {"halfFPConfig", (IMP)xcmDev_halfFPConfig, "Q16@0:8"},
            {"metalAssertionsEnabled", (IMP)xcmDev_no, "B16@0:8"},
            {"setMetalAssertionsEnabled:", (IMP)xcmDev_noopBool, "v20@0:8B16"},
            {"copyIOSurfaceSharedTextureProperties:", (IMP)xcmDev_nil1, "@24@0:8@16"},
            {"mapShaderSampleBufferWithBuffer:capacity:size:", (IMP)xcmDev_noMapSample, "B40@0:8^{?=III}16Q24Q32"},
            {"unmapShaderSampleBuffer", (IMP)xcmDev_noop, "v16@0:8"},
            {"newBufferWithDescriptor:", (IMP)xcmDev_newBufferWithDescriptor, "@24@0:8@16"},
            {"newBufferWithIOSurface:", (IMP)xcmDev_nilPtr1, "@24@0:8^{__IOSurface=}16"},
            {"newIndirectCommandBufferWithDescriptor:maxCount:options:", (IMP)xcmDev_nilICB, "@40@0:8@16Q24Q32"},
            {"newIndirectComputeCommandEncoderWithBuffer:", (IMP)xcmDev_nil1, "@24@0:8@16"},
            {"newIndirectRenderCommandEncoderWithBuffer:", (IMP)xcmDev_nil1, "@24@0:8@16"},
            {"newRenderPipelineStateWithTileDescriptor:error:", (IMP)xcmDev_newTilePSO, "@32@0:8@16^@24"},
            {"newRenderPipelineStateWithTileDescriptor:completionHandler:", (IMP)xcmDev_newTilePSOAsync, "v32@0:8@16@?24"},
            {"newResourceGroupFromResources:count:", (IMP)xcmDev_nilResGrp, "@32@0:8r^@16Q24"},
            {"newTextureLayoutWithDescriptor:isHeapOrBufferBacked:", (IMP)xcmDev_nil2, "@28@0:8@16B24"},
            {"newTextureWithBytesNoCopy:length:descriptor:deallocator:", (IMP)xcmDev_nilTexNoCopy, "@48@0:8^v16Q24@32@?40"},
            {"newVisibleFunctionTableWithDescriptor:", (IMP)xcmDev_nil1, "@24@0:8@16"},
            {"reserveResourceIndicesForResourceType:indices:indexCount:", (IMP)xcmDev_noopReserve, "v40@0:8Q16^Q24Q32"},
            {"resourcePatchingTypeForResourceType:", (IMP)xcmDev_zeroU1, "Q24@0:8Q16"},
            {"newCommandQueue", (IMP)xcmDev_newCommandQueue, "@16@0:8"},
            {"newCommandQueueWithMaxCommandBufferCount:", (IMP)xcmDev_newCommandQueueMax, "@24@0:8Q16"},
            {"newCommandQueueWithDescriptor:", (IMP)xcmDev_newCommandQueueDesc, "@24@0:8@16"},
            {"newBufferWithLength:options:", (IMP)xcmDev_newBufferLen, "@32@0:8Q16Q24"},
            {"newBufferWithBytes:length:options:", (IMP)xcmDev_newBufferBytes, "@40@0:8^v16Q24Q32"},
            {"newBufferWithBytesNoCopy:length:options:deallocator:", (IMP)xcmDev_newBufferNoCopy, "@48@0:8^v16Q24Q32@?40"},
            {"xcmNoCopyStats", (IMP)xcmDev_noCopyStats, "@16@0:8"},
            {"newTextureWithDescriptor:", (IMP)xcmDev_newTexture, "@24@0:8@16"},
            {"newTextureWithDescriptor:iosurface:plane:", (IMP)xcmDev_newTextureIOSurface, "@40@0:8@16^{__IOSurface=}24Q32"},
            {"newTextureWithDescriptor:iosurface:plane:slice:", (IMP)xcmDev_newTextureIOSurfaceSlice, "@48@0:8@16^{__IOSurface=}24Q32Q40"},
            {"newDefaultLibrary", (IMP)xcmDev_newDefaultLibrary, "@16@0:8"},
            {"newDefaultLibraryWithBundle:error:", (IMP)xcmDev_newDefaultLibraryWithBundle, "@32@0:8@16^@24"},
            {"newLibraryWithSource:options:error:", (IMP)xcmDev_newLibraryWithSource, "@40@0:8@16@24^@32"},
            {"newLibraryWithSource:options:completionHandler:", (IMP)xcmDev_newLibraryWithSourceAsync, "v40@0:8@16@24@?32"},
            {"newLibraryWithData:error:", (IMP)xcmDev_newLibraryWithData, "@32@0:8@16^@24"},
            {"newLibraryWithURL:error:", (IMP)xcmDev_newLibraryWithURL, "@32@0:8@16^@24"},
            {"newLibraryWithFile:error:", (IMP)xcmDev_newLibraryWithFile, "@32@0:8@16^@24"},
            {"newLibraryWithStitchedDescriptor:error:", (IMP)xcmDev_newLibraryWithStitched, "@32@0:8@16^@24"},
            {"newLibraryWithStitchedDescriptor:destinationBinaryArchive:error:", (IMP)xcmDev_newLibraryWithStitchedArchive, "@40@0:8@16@24^@32"},
            {"newLibraryWithStitchedDescriptor:completionHandler:", (IMP)xcmDev_newLibraryWithStitchedAsync, "v32@0:8@16@?24"},
            {"newFunctionWithGLCoreIR:inputsDescription:functionType:", (IMP)xcmDev_newFunctionWithGLCoreIR, "@40@0:8^v16@24Q32"},
            {"newGLDrawable", (IMP)xcmDev_newGLDrawable, "@16@0:8"},
            {"newComputePipelineStateWithFunction:error:", (IMP)xcmDev_newComputePSO, "@32@0:8@16^@24"},
            {"newComputePipelineStateWithFunction:options:reflection:error:", (IMP)xcmDev_newComputePSOOpts, "@48@0:8@16Q24^@32^@40"},
            {"newComputePipelineStateWithDescriptor:options:reflection:error:", (IMP)xcmDev_newComputePSODesc, "@48@0:8@16Q24^@32^@40"},
            {"newComputePipelineStateWithFunction:completionHandler:", (IMP)xcmDev_newComputePSOAsync, "v32@0:8@16@?24"},
            {"newRenderPipelineStateWithDescriptor:error:", (IMP)xcmDev_newRenderPSO, "@32@0:8@16^@24"},
            {"newRenderPipelineStateWithDescriptor:options:reflection:error:", (IMP)xcmDev_newRenderPSOOpts, "@48@0:8@16Q24^@32^@40"},
            {"newRenderPipelineStateWithDescriptor:completionHandler:", (IMP)xcmDev_newRenderPSOAsync, "v32@0:8@16@?24"},
            {"newRenderPipelineStateWithDescriptor:options:completionHandler:", (IMP)xcmDev_newRenderPSOOptsAsync, "v40@0:8@16Q24@?32"},
            {"newComputePipelineStateWithFunction:options:completionHandler:", (IMP)xcmDev_newComputePSOOptsAsync, "v40@0:8@16Q24@?32"},
            {"newComputePipelineStateWithDescriptor:options:completionHandler:", (IMP)xcmDev_newComputePSODescAsync, "v40@0:8@16Q24@?32"},
            {"newSamplerStateWithDescriptor:", (IMP)xcmDev_newSampler, "@24@0:8@16"},
            {"newDepthStencilStateWithDescriptor:", (IMP)xcmDev_newDepthStencil, "@24@0:8@16"},
            {"newEvent", (IMP)xcmDev_newEvent, "@16@0:8"},
            {"newSharedEvent", (IMP)xcmDev_newSharedEvent, "@16@0:8"},
            {"newSharedEventWithOptions:", (IMP)xcmDev_newSharedEventOpts, "@24@0:8Q16"},
            {"newSharedEventWithHandle:", (IMP)xcmDev_newSharedEventWithHandle, "@24@0:8@16"},
            {"newFence", (IMP)xcmDev_newFence, "@16@0:8"},
            {"newHeapWithDescriptor:", (IMP)xcmDev_newHeap, "@24@0:8@16"},
            {"heapTextureSizeAndAlignWithDescriptor:", (IMP)xcmDev_heapTexSizeAndAlign, "{?=QQ}24@0:8@16"},
            {"heapBufferSizeAndAlignWithLength:options:", (IMP)xcmDev_heapBufSizeAndAlign, "{?=QQ}32@0:8Q16Q24"},
            {"supportsPrimitiveType:", (IMP)xcmDev_supportsPrimitiveType, "B24@0:8Q16"},
            {"getSurfaceMode:width:height:forId:", (IMP)xcmDev_getSurfaceMode, "i44@0:8^Q16^I24^I32I40"},
            {"newTextureWithSurface:buffer:", (IMP)xcmDev_newTextureWithSurfaceBuffer, "@24@0:8I16I20"},
        };
        for (const auto &e : entries)
            class_addMethod(cls, sel_registerName(e.sel), e.imp, e.types);
        Protocol *mtlDevProto = objc_getProtocol("MTLDevice");
        if (mtlDevProto) class_addProtocol(cls, mtlDevProto);
        // MTLAddDevice asserts [newDevice conformsToProtocol:@protocol(MTLDeviceSPI)] (Metal's own device list).
        Protocol *mtlDevSPI = objc_getProtocol("MTLDeviceSPI");
        if (!mtlDevSPI) fprintf(stderr, "XnuCpuMetal: no MTLDeviceSPI protocol in the runtime\n");
        if (mtlDevSPI) class_addProtocol(cls, mtlDevSPI);
        objc_registerClassPair(cls);
    });
    return cls;
}

static void fillBaseLimits(id device) {
    Class base = objc_getClass("_MTLDevice");
    SEL limitsSel = sel_registerName("limits");
    if (!base || !device || ![device isKindOfClass:base] || !class_getInstanceMethod(base, limitsSel)) return;
    uint8_t *limits = ((uint8_t *(*)(id, SEL))objc_msgSend)(device, limitsSel);
    ptrdiff_t at = limits - (uint8_t *)(__bridge void *)device;
    ptrdiff_t instance = (ptrdiff_t)class_getInstanceSize(base);
    if (!limits || at <= 0 || at >= instance) return;
    ptrdiff_t end = instance;
    bool found = false;
    unsigned count = 0;
    Ivar *ivars = class_copyIvarList(base, &count);
    for (unsigned i = 0; i < count; i++) {
        ptrdiff_t off = ivar_getOffset(ivars[i]);
        if (off == at) found = true;
        else if (off > at && off < end) end = off;
    }
    free(ivars);
    if (!found || end - at < 8) return;
    size_t size = (size_t)(end - at);
    struct LimitVal { const char *sel; uint64_t val; };
    const LimitVal kLimits[] = {
        {"maxTextureWidth1D", 16384},
        {"maxTextureWidth2D", 16384},
        {"maxTextureHeight2D", 16384},
        {"maxTextureWidth3D", 2048},
        {"maxTextureHeight3D", 2048},
        {"maxTextureDepth3D", 2048},
        {"maxTextureLayers", 2048},
        {"maxColorAttachments", 8},
        {"maxThreadgroupMemoryLength", 32768},
        {"maxBufferLength", xcmDev_maxBufferLength(device, nullptr)},
        {"maxFramebufferStorageBits", 512},
        {"maxTotalComputeThreadsPerThreadgroup", 1024},
        {"maxComputeSamplers", 16},
        {"maxFragmentSamplers", 16},
        {"maxVertexSamplers", 16},
        {"maxComputeTextures", 128},
        {"maxFragmentTextures", 128},
        {"maxVertexTextures", 128},
        {"maxComputeBuffers", 31},
        {"maxFragmentBuffers", 31},
        {"maxVertexBuffers", 31},
        {"maxVertexAttributes", 31},
        {"maxInterpolants", 32},
        {"maxViewports", 16},
        {"maxCustomSamplePositions", 0},
        {"linearTextureAlignmentBytes", 64},
        {"linearTextureArrayAlignmentBytes", 16},
        {"linearTextureArrayAlignmentSlice", 128},
        {"minConstantBufferAlignmentBytes", 4},
        {"minBufferNoCopyAlignmentBytes", 4096},
        {"maxComputeThreadgroupMemoryAlignmentBytes", 16},
    };
    for (const auto &lv : kLimits) {
        SEL s = sel_registerName(lv.sel);
        Method orig = class_getInstanceMethod(base, s);
        if (!orig || method_getNumberOfArguments(orig) != 2) continue;
        char ret = method_getTypeEncoding(orig)[0];
        if (ret != 'Q' && ret != 'I') continue;
        auto getter = (NSUInteger (*)(id, SEL))method_getImplementation(orig);
        for (size_t off = 0; off + 4 <= size; off += 4) {
            uint32_t saved;
            memcpy(&saved, limits + off, 4);
            uint32_t marker = 0x5a17c000u | (uint32_t)(off & 0xfff);
            memcpy(limits + off, &marker, 4);
            NSUInteger seen = getter(device, s);
            memcpy(limits + off, &saved, 4);
            if ((uint32_t)seen != marker || (seen >> 32) != 0) continue;
            bool wide = false;
            if (off + 8 <= size) {
                uint32_t next, one = 1;
                memcpy(&next, limits + off + 4, 4);
                memcpy(limits + off, &marker, 4);
                memcpy(limits + off + 4, &one, 4);
                wide = (getter(device, s) >> 32) == 1;
                memcpy(limits + off, &saved, 4);
                memcpy(limits + off + 4, &next, 4);
            }
            if (wide) {
                memcpy(limits + off, &lv.val, 8);
            } else {
                uint32_t narrow = lv.val > UINT32_MAX ? UINT32_MAX : (uint32_t)lv.val;
                memcpy(limits + off, &narrow, 4);
            }
            break;
        }
    }
}

static void *xcmLoadDirectDriver(const std::string &dylibPath) {
    if (dylibPath.empty()) return nullptr;
    void *handle = dlopen(dylibPath.c_str(), RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        const char *err = dlerror();
        os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: dlopen(%{public}s) failed: %{public}s",
                     dylibPath.c_str(), err ?: "?");
        return nullptr;
    }
    // VK_LUNARG_direct_driver_loading requires ICD loader interface version >= 7
    // (Mesa lavapipe and Venus support v7; older ICDs like MoltenVK 1.4.2 report v5
    // and fall back to manifest-based loading).
    uint32_t ver = 7;
    auto negotiate = (int32_t (*)(uint32_t *))dlsym(handle, "vk_icdNegotiateLoaderICDInterfaceVersion");
    if (!negotiate || negotiate(&ver) != 0 || ver < 7) {
        return nullptr;
    }
    void *pfn = dlsym(handle, "vk_icdGetInstanceProcAddr");
    if (!pfn) {
        os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: dlsym(vk_icdGetInstanceProcAddr) in %{public}s failed",
                     dylibPath.c_str());
        return nullptr;
    }
    return pfn;
}

static std::string xcmResolveIcdLibraryPath(const std::string &icdJsonPath) {
    if (icdJsonPath.empty() || icdJsonPath.find(':') != std::string::npos) return {};
    NSData *data = [NSData dataWithContentsOfFile:@(icdJsonPath.c_str())];
    if (!data) return {};
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return {};
    id icd = ((NSDictionary *)obj)[@"ICD"];
    if (![icd isKindOfClass:[NSDictionary class]]) return {};
    id libPath = ((NSDictionary *)icd)[@"library_path"];
    if (![libPath isKindOfClass:[NSString class]] || [(NSString *)libPath length] == 0) return {};
    NSString *lp = (NSString *)libPath;
    if ([lp hasPrefix:@"/"]) return lp.fileSystemRepresentation;
    NSString *dir = [@(icdJsonPath.c_str()) stringByDeletingLastPathComponent];
    NSString *full = [[dir stringByAppendingPathComponent:lp] stringByStandardizingPath];
    return full.fileSystemRepresentation;
}

static id xcmMakeDeviceObject(unsigned port);

// What the registry has of the device, when it is of the driver this process would open (gCaps, gCapsKnown).
static bool xcmCapsFromRegistry(unsigned port, const char *backend) {
    if (!port) return false;
    CFTypeRef p = IORegistryEntryCreateCFProperty(port, CFSTR("XnuMetalCaps"), kCFAllocatorDefault, 0);
    if (!p) return false;
    bool ok = false;
    if (CFGetTypeID(p) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)p) == (CFIndex)sizeof(XcmCaps)) {
        XcmCaps c;
        memcpy(&c, CFDataGetBytePtr((CFDataRef)p), sizeof(c));
        c.backend[sizeof(c.backend) - 1] = 0; c.name[sizeof(c.name) - 1] = 0;
        if (c.magic == kXcmCapsMagic && c.version == kXcmCapsVersion && !strcmp(c.backend, backend) &&
            c.nFamilies <= sizeof(c.families) / sizeof(c.families[0])) {
            gCaps = c;
            ok = true;
        }
    }
    CFRelease(p);
    return ok;
}

// The open device's answers to the registry, for the processes that start later. Once a boot, and only WindowServer's
// user or root may (the kext checks): any other process leaves it to them.
static void xcmCapsToRegistry(unsigned port, const char *backend) {
    if (!port || (getuid() != 0 && getuid() != 88)) return;
    CFTypeRef have = IORegistryEntryCreateCFProperty(port, CFSTR("XnuMetalCaps"), kCFAllocatorDefault, 0);
    if (have) { CFRelease(have); return; }
    XcmCaps c = {};
    c.magic = kXcmCapsMagic; c.version = kXcmCapsVersion;
    strlcpy(c.backend, backend, sizeof(c.backend));
    if (xm2v_device_name(gXm2vDeviceOpened, c.name, sizeof(c.name)) <= 0) c.name[0] = 0;
    c.maxBufferLength = xm2v_device_max_buffer_length(gXm2vDeviceOpened);
    c.threads[0] = c.threads[1] = c.threads[2] = 256;
    xm2v_device_max_threads_per_threadgroup(gXm2vDeviceOpened, c.threads);
    for (int64_t f : kXcmCapsFamilies) {
        c.families[c.nFamilies].family = f;
        c.families[c.nFamilies].yes = xm2v_device_supports_family(gXm2vDeviceOpened, f);
        c.nFamilies++;
    }
    io_connect_t conn = IO_OBJECT_NULL;
    if (IOServiceOpen(port, mach_task_self(), 0x584e4452 /* 'XNDR': the bridge's user client */, &conn) != KERN_SUCCESS) return;
    kern_return_t kr = IOConnectCallStructMethod(conn, 3, &c, sizeof(c), nullptr, nullptr);
    IOServiceClose(conn);
    if (kr != KERN_SUCCESS) os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: the device's capabilities were not taken by the kernel (%#x)", kr);
}

extern "C" id xnu_cpu_metal_open_device_direct(const char *loader, void *direct_driver_pfn,
                                               const char *icd_json, const char *cache_dir, unsigned port) {
    if (gSingletonDevice) return gSingletonDevice;
    gXm2vDeviceOpened = xm2v_device_open_direct(loader, direct_driver_pfn, icd_json, cache_dir);
    if (!gXm2vDeviceOpened) {
        const char *err = xm2v_last_error();
        fprintf(stderr, "XnuCpuMetal: xm2v_device_open failed (cache=%s): %s\n", cache_dir ?: "(null)", err ?: "?");
        os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: xm2v_device_open failed (prog=%{public}s uid=%u cache=%{public}s): %{public}s",
                     getprogname(), (unsigned)getuid(), cache_dir ?: "(null)", err ?: "?");
        return nil;
    }
    return xcmMakeDeviceObject(port);
}

// The Metal device object. The bridge's device is open, or is being opened and its answers are in gCaps.
static id xcmMakeDeviceObject(unsigned port) {
    if (port) {
        uint64_t rid = 0;
        if (IORegistryEntryGetRegistryEntryID(port, &rid) == KERN_SUCCESS && rid != 0)
            gRegistryID = rid;
    }
    Class cls = createBackendDeviceClass();
    id dev = [[cls alloc] init];
    fillBaseLimits(dev);
    xcm_iogpu::install(dev, port);
    gSingletonDevice = dev;
    return dev;
}

extern "C" id xnu_cpu_metal_open_device(const char *loader, const char *icd_json, const char *cache_dir, unsigned port) {
    return xnu_cpu_metal_open_device_direct(loader, nullptr, icd_json, cache_dir, port);
}

/* ======================== Bundle Principal Class ======================== */

@interface XnuCpuMetalDevice : IOGPUMetalDevice
- (id)initWithAcceleratorPort:(unsigned)port;
- (id)initWithAcceleratorPort:(unsigned)port options:(unsigned long long)options;
@end

@implementation XnuCpuMetalDevice

- (id)initWithAcceleratorPort:(unsigned)port options:(unsigned long long)options {
    (void)options;
    return [self initWithAcceleratorPort:port];
}

- (id)initWithAcceleratorPort:(unsigned)port {
    static NSMutableArray *kept;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ kept = [NSMutableArray array]; });
    @synchronized(kept) { [kept addObject:self]; }

    // One device a process, whichever thread asks first: a second one waits here and gets the first one's.
    static std::mutex openLock;
    std::lock_guard<std::mutex> opening(openLock);
    if (gSingletonDevice) return gSingletonDevice;

    Dl_info info = {};
    std::string contentsDir;
    if (dladdr((const void *)&xnu_cpu_metal_open_device, &info) && info.dli_fname) {
        std::string execPath(info.dli_fname);
        size_t pos = execPath.rfind("/MacOS/");
        if (pos != std::string::npos) contentsDir = execPath.substr(0, pos);
    }

    std::string loader = contentsDir.empty() ? "libvulkan.1.dylib" : (contentsDir + "/Frameworks/libvulkan.1.dylib");
    std::string lvpIcd = contentsDir.empty() ? "" : (contentsDir + "/Resources/lvp_icd.aarch64.json");
    std::string venusIcd = contentsDir.empty() ? "" : (contentsDir + "/Resources/virtio_icd.aarch64.json");
    std::string lvpDylib = contentsDir.empty() ? "" : (contentsDir + "/Frameworks/libvulkan_lvp.dylib");
    std::string venusDylib = contentsDir.empty() ? "" : (contentsDir + "/Frameworks/libvulkan_virtio.dylib");

    // The overrides name code to load into the process: never honoured where the environment is not the process's own
    // (set-id programs), as dyld ignores DYLD_* there.
    auto xcmEnv = [](const char *name) -> const char * { return issetugid() ? nullptr : getenv(name); };
    const char *envLoader = xcmEnv("XNU_CPU_METAL_LOADER");
    if (envLoader && envLoader[0]) loader = envLoader;
    const char *envDriver = xcmEnv("XNU_CPU_METAL_DRIVER");
    const char *envIcd = xcmEnv("XNU_CPU_METAL_ICD");
    const char *envBackend = xcmEnv("XNU_CPU_METAL_BACKEND");

    bool useVenus = false;
    bool forcedBackend = false;
    bool customDriver = (envDriver && envDriver[0]) || (envIcd && envIcd[0]);
    std::string directDylib;
    std::string icdJson;
    if (envDriver && envDriver[0]) {
        directDylib = envDriver;
    } else if (envIcd && envIcd[0]) {
        icdJson = envIcd;
        // Single-ICD JSON: resolve library_path and load via VK_LUNARG_direct_driver_loading
        // (works in secure mode and avoids scanning icd.d). Multi-ICD colon lists fall back to env.
        directDylib = xcmResolveIcdLibraryPath(icdJson);
    } else {
        if (envBackend && strcasecmp(envBackend, "venus") == 0) {
            useVenus = true;
            forcedBackend = true;
        } else if (envBackend && strcasecmp(envBackend, "lavapipe") == 0) {
            useVenus = false;
            forcedBackend = true;
        } else {
            io_service_t drmSvc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("XnuDrm"));
            if (drmSvc) {
                IOObjectRelease(drmSvc);
                struct stat st = {};
                if (!venusDylib.empty() && stat(venusDylib.c_str(), &st) == 0) useVenus = true;
            }
        }
        directDylib = useVenus ? venusDylib : lvpDylib;
        icdJson = useVenus ? venusIcd : lvpIcd;
    }

    // IOSurfaces read/written by this Metal device must be linear uncompressed rows (WindowServer/QuartzCore).
    // Use in-memory NSRegistrationDomain (never persisted to any app's plist on disk).
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"CAEnableIOSurfaceCompression": @NO}];

    char cacheDir[512] = {};
    auto tryCacheDir = [&](const char *path) -> bool {
        if (!path || !path[0]) return false;
        mkdir(path, 0700);
        // Verify actual file-creation permission (matches metal2vulkan ShaderCache write probe;
        // prevents WindowServer uid=88 from failing on root-owned or sandboxed directories).
        char probe[560];
        snprintf(probe, sizeof(probe), "%s/.xcm_probe_%d", path, (int)getpid());
        int fd = open(probe, O_CREAT | O_WRONLY | O_TRUNC, 0600);
        if (fd >= 0) {
            close(fd);
            unlink(probe);
            strlcpy(cacheDir, path, sizeof(cacheDir));
            return true;
        }
        return false;
    };
    const char *envCache = getenv("XNU_CPU_METAL_CACHE_DIR");
    auto tryStickyUidCache = [&](const char *root) -> bool {
        if (mkdir(root, 01777) == 0) chmod(root, 01777);
        char uidDir[512];
        snprintf(uidDir, sizeof(uidDir), "%s/u%u", root, (unsigned)getuid());
        return tryCacheDir(uidDir);
    };
    if (!tryCacheDir(envCache)) {
        char darwinCache[512] = {};
        bool ok = tryStickyUidCache("/Library/Caches/XnuCpuMetal");
        if (!ok && confstr(_CS_DARWIN_USER_CACHE_DIR, darwinCache, sizeof(darwinCache) - 32) > 0) {
            strlcat(darwinCache, "xnu-cpu-metal-m2v", sizeof(darwinCache));
            ok = tryCacheDir(darwinCache);
        }
        if (!ok) {
            ok = tryStickyUidCache("/var/tmp/xnu-cpu-metal-cache");
        }
        if (!ok) {
            char fallback[128];
            snprintf(fallback, sizeof(fallback), "/var/tmp/xnu-cpu-metal-%u", (unsigned)getuid());
            ok = tryCacheDir(fallback);
        }
        if (!ok && confstr(_CS_DARWIN_USER_TEMP_DIR, darwinCache, sizeof(darwinCache) - 32) > 0) {
            strlcat(darwinCache, "xnu-cpu-metal-m2v", sizeof(darwinCache));
            ok = tryCacheDir(darwinCache);
        }
        if (!ok) {
            NSString *tmp = NSTemporaryDirectory();
            if (tmp.length > 0) {
                snprintf(darwinCache, sizeof(darwinCache), "%s/xnu-cpu-metal-%u", tmp.fileSystemRepresentation, (unsigned)getuid());
                ok = tryCacheDir(darwinCache);
            }
        }
        if (!ok) {
            char fallback[128];
            snprintf(fallback, sizeof(fallback), "/tmp/xnu-cpu-metal-%u", (unsigned)getuid());
            tryCacheDir(fallback);
        }
    }
    // None takes a write (a sandboxed process): the shaders are kept in memory alone
    if (!cacheDir[0])
        fprintf(stderr, "XnuCpuMetal: %s[%d]: no directory takes the shader cache: shaders are kept in memory alone\n",
                getprogname(), (int)getpid());

    auto configureLavapipeEnv = [&]() {
        // Configure Mesa lavapipe LLVM JIT disk cache (bounded, overridable by caller).
        if (cacheDir[0]) {
            char mesaCache[544];
            snprintf(mesaCache, sizeof(mesaCache), "%s/mesa", cacheDir);
            mkdir(mesaCache, 0700);
            setenv("MESA_SHADER_CACHE_DIR", mesaCache, 0);
        }
        setenv("MESA_SHADER_CACHE_MAX_SIZE", "256M", 0);

        // Multi-VM safe lavapipe thread default: 0 (inline, no worker threads) on 1-CPU hosts,
        // capped at 2 on multi-core hosts; always overridable via LP_NUM_THREADS.
        if (!getenv("LP_NUM_THREADS")) {
            int ncpu = 1;
            size_t sz = sizeof(ncpu);
            if (sysctlbyname("hw.ncpu", &ncpu, &sz, nullptr, 0) != 0 || ncpu < 1) ncpu = 1;
            int lpThreads = (ncpu <= 1) ? 0 : (ncpu > 2 ? 2 : ncpu);
            char buf[16];
            snprintf(buf, sizeof(buf), "%d", lpThreads);
            setenv("LP_NUM_THREADS", buf, 0);
        }
    };

    // Diagnostics (XNU_CPU_METAL_TRACE, metal2vulkan's METAL2VULKAN_* logs, Mesa's) go to stderr, which launchd gives a
    // daemon as /dev/null: XNU_CPU_METAL_STDERR=<path> appends them to <path>.<pid> instead.
    if (const char *path = xcmEnv("XNU_CPU_METAL_STDERR"); path && path[0]) {
        char file[600];
        int n = snprintf(file, sizeof(file), "%s.%d", path, (int)getpid());
        if (n > 0 && (size_t)n < sizeof(file)) {
            int fd = open(file, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
            if (fd >= 0) {
                fflush(stderr);
                if (dup2(fd, STDERR_FILENO) >= 0) setvbuf(stderr, nullptr, _IOLBF, 0);
                if (fd != STDERR_FILENO) close(fd);
            }
        }
    }

    if (!customDriver && !useVenus) configureLavapipeEnv();

    // The driver this process opens by itself (no override names another), where its device is one to open behind the
    // Metal device: what the registry's answers must be of. Venus only: its open waits for the host and loads nothing
    // (below), and lavapipe's makes LLVM's JIT, which asks dyld for the process's images.
    const char *backend = (customDriver || forcedBackend || (envLoader && envLoader[0]) || !useVenus) ? nullptr : "venus";

    void *directPfn = directDylib.empty() ? nullptr : xcmLoadDirectDriver(directDylib);

    // Behind the Metal device nothing is loaded: the caller may be inside an image's initializer under a dlopen, where
    // dyld lets no other thread load an image until the initializer returns, and a thread that loads one behind a
    // caller waiting for the device would wait for the caller. The driver is loaded (above) and the Vulkan loader is
    // loaded here, on the caller's thread; the bridge finds the loader loaded (patches/metal2vulkan/0005).
    if (backend && directPfn && xcmCapsFromRegistry(port, backend) && dlopen(loader.c_str(), RTLD_NOW | RTLD_LOCAL)) {
        gCapsKnown = true;
        gDeviceOpenGroup = dispatch_group_create();
        dispatch_group_enter(gDeviceOpenGroup);
        gDeviceOpening.store(true, std::memory_order_release);
        std::string cache(cacheDir);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            Xm2vDevice *d = xm2v_device_open_direct(loader.c_str(), directPfn, icdJson.c_str(), cache.c_str());
            if (!d) {
                // Metal has this process's device already, with the answers of the device WindowServer opened: no other
                // driver can stand in for it now (lavapipe's limits are not the bridge's), and a device that makes
                // nothing would fail later, somewhere else. The process stops here and says why.
                const char *err = xm2v_last_error();
                fprintf(stderr, "XnuCpuMetal: the %s device did not open behind its Metal device: %s\n", backend, err ?: "?");
                os_log_fault(OS_LOG_DEFAULT, "XnuCpuMetal: the %{public}s device did not open behind its Metal device (prog=%{public}s uid=%u): %{public}s",
                             backend, getprogname(), (unsigned)getuid(), err ?: "?");
                abort();
            }
            gXm2vDeviceOpened = d;
            gDeviceOpening.store(false, std::memory_order_release);
            dispatch_group_leave(gDeviceOpenGroup);
        });
        return xcmMakeDeviceObject(port);
    }

    id dev = nil;
    if (directPfn || !icdJson.empty()) {
        dev = xnu_cpu_metal_open_device_direct(loader.c_str(), directPfn, icdJson.c_str(), cacheDir, port);
        if (dev && backend) xcmCapsToRegistry(port, backend);
    }
    if (!dev && useVenus && !forcedBackend && !customDriver && !lvpDylib.empty()) {
        os_log_error(OS_LOG_DEFAULT, "XnuCpuMetal: Venus backend open failed (%{public}s), falling back to lavapipe",
                     xm2v_last_error() ?: "?");
        configureLavapipeEnv();
        void *lvpPfn = xcmLoadDirectDriver(lvpDylib);
        dev = xnu_cpu_metal_open_device_direct(loader.c_str(), lvpPfn, lvpIcd.c_str(), cacheDir, port);
    }
    return dev;
}

@end
