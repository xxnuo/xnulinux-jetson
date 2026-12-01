// SPDX-License-Identifier: APSL-2.0
// XnuDrm: the hosted macOS's door to the Linux host's GPU (the DRM bridge, gpu/xnu-drm). A process opens a user client
// (libxnudrm, inside Mesa's Venus driver); each of its requests is one host call (linux64_hostcall: LINUX64_CALL_HOSTCALL, xnu.ko,
// fki) answered by xnudrmd, the Linux service that owns the DRM render node. Buffer mappings come back as the physical
// pages Linux mapped, which this kext maps into the calling task: the process and the GPU share the memory, no copies.
//
// Processes open the user client on the Metal accelerator service (kexts/XnuCpuMetal names it as its IOUserClientClass):
// the sandbox profiles of processes that draw allow user clients of an IOAccelerator (system.sb's system-graphics) and
// refuse others ("IOUC ... failed MACF"). The class is named AGXDeviceUserClient, Apple GPUs' device user client, which
// the profiles that list classes by name admit too; no AGX kext is in the hosted collection, so the name is free. The
// XnuDrm service itself only says the bridge is there.
//
// Methods (IOConnectCallScalarMethod):
//   0 call(in_ptr, in_len, out_ptr, out_max) -> reply_len   a message for xnudrmd (xnudrm_proto.h), client id filled in
//   1 map(gem_handle, size) -> (user address, map id)        XNUDRM_MAP, then the pages mapped into the task
//   2 unmap(map id)
//
// In addition to 'XNDR' DRM clients, WindowServer opens IOAccelerator with type 0 / 0x20 (IOAccelSurface / IOAccelSurface2)
// and XnuCpuMetal.bundle opens type 'XGLS' to share backing IOSurface IDs between OpenGL clients and WindowServer.
#include <IOKit/IOService.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOLocks.h>
#include <mach/kmod.h>
#include <sys/errno.h>
#include <libkern/copyio.h>
#include <sys/kauth.h>
#include "../../gpu/xnu-drm/xnudrm_proto.h"

static constexpr UInt32 kAccelSurfaceType = 0u;
static constexpr UInt32 kAccelSurface2Type = 0x20u;
static constexpr UInt32 kGlSurfaceRegType = 0x58474C53u; // 'XGLS'
static constexpr unsigned kMaxGlSurfaces = 256;

extern "C" {
long linux64_hostcall(const void *req, unsigned long len, void *reply, unsigned long max);
/* struct linux64_drm_range is declared in osfmk/vm/pmap.h (via IOMemoryDescriptor.h) */
kern_return_t linux64_drm_map_4k(task_t task, const struct linux64_drm_range *ranges, uint32_t nranges,
    uint64_t *va_out, void **handle_out);
void linux64_drm_unmap_4k(void *handle);
}

// Pool of bounce buffers matching fki_hostcall's 6 small + 2 large SHM slots so multiple macOS processes
// (e.g. WindowServer and background Metal clients) issue GPU host calls concurrently without serializing.
#define XNUDRM_SMALL_SLOTS 6
#define XNUDRM_LARGE_SLOTS 2
#define XNUDRM_SMALL_CAP   (256u << 10)
#define XNUDRM_LARGE_CAP   (sizeof(xnudrm_hdr) + XNUDRM_MAX_MSG)

static IOLock *gPoolLock;
static uint8_t *gSmallBuf[XNUDRM_SMALL_SLOTS];
static uint8_t *gLargeBuf[XNUDRM_LARGE_SLOTS];
static uint32_t gSmallBusy;	// bitmask of in-use small bounce buffers
static uint32_t gLargeBusy;	// bitmask of in-use large bounce buffers

static uint8_t *acquireSlot(bool large, int *idxOut)
{
	uint32_t *mask = large ? &gLargeBusy : &gSmallBusy;
	int n = large ? XNUDRM_LARGE_SLOTS : XNUDRM_SMALL_SLOTS;
	uint8_t **pool = large ? gLargeBuf : gSmallBuf;

	IOLockLock(gPoolLock);
	for (;;) {
		for (int i = 0; i < n; i++) {
			if (!(*mask & (1u << i))) {
				*mask |= (1u << i);
				IOLockUnlock(gPoolLock);
				*idxOut = i;
				return pool[i];
			}
		}
		IOLockSleep(gPoolLock, mask, THREAD_UNINT);
	}
}

static void releaseSlot(bool large, int idx)
{
	uint32_t *mask = large ? &gLargeBusy : &gSmallBusy;
	IOLockLock(gPoolLock);
	*mask &= ~(1u << idx);
	IOLockWakeup(gPoolLock, mask, true);
	IOLockUnlock(gPoolLock);
}

// A message to xnudrmd and its reply (in == out is safe: fki_hostcall copies req before waiting and reply after).
static long hostcallBuf(const void *in, unsigned long len, void *out, unsigned long max)
{
	long r = linux64_hostcall(in, len, out, max);
	if (r >= 0 && ((size_t)r < sizeof(xnudrm_hdr) || ((const xnudrm_hdr *)out)->magic != XNUDRM_MAGIC)) r = -EPROTO;
	return r;
}

struct GlSurfaceEntry {
	bool inUse;
	uint32_t sid;
	uint32_t mode;
	uint32_t width;
	uint32_t height;
	uint32_t scaledW;
	uint32_t scaledH;
	uint32_t iosurfId[4];
	uint32_t refcnt;
};

static IOLock *gSurfLock;
static GlSurfaceEntry gSurfaces[kMaxGlSurfaces];

static GlSurfaceEntry *findSurfaceLocked(uint32_t sid)
{
	if (!sid) return nullptr;
	for (unsigned i = 0; i < kMaxGlSurfaces; i++) {
		if (gSurfaces[i].inUse && gSurfaces[i].sid == sid) return &gSurfaces[i];
	}
	return nullptr;
}

static GlSurfaceEntry *allocSurfaceLocked(uint32_t sid)
{
	if (!sid) return nullptr;
	GlSurfaceEntry *e = findSurfaceLocked(sid);
	if (e) return e;
	for (unsigned i = 0; i < kMaxGlSurfaces; i++) {
		if (!gSurfaces[i].inUse) {
			gSurfaces[i] = (GlSurfaceEntry){ .inUse = true, .sid = sid };
			return &gSurfaces[i];
		}
	}
	return nullptr;
}

class XnuDrm : public IOService {
	OSDeclareDefaultStructors(XnuDrm)
public:
	bool start(IOService *provider) override;
};

class AGXDeviceUserClient : public IOUserClient {
	OSDeclareDefaultStructors(AGXDeviceUserClient)
	enum ClientKind { kClientNone = 0, kClientDrm = 1, kClientAccelSurface = 2, kClientGlRegistry = 3 };
	ClientKind fKind = kClientNone;
	task_t fTask = nullptr;
	uint32_t fClient = 0;		// xnudrmd's client id (0: not open)
	uint32_t fSurfaceID = 0;	// WindowServer IOAccelSurface ID
	struct Slot { uint64_t id; IOMemoryMap *map; IOMemoryDescriptor *md; void *drm4k; };
	IOLock *fSlotLock = nullptr;
	Slot *fSlots = nullptr;
	unsigned fNSlots = 0;
	long simple(uint32_t op, uint64_t a0, uint64_t a1, xnudrm_hdr *reply);
	IOReturn doCall(IOExternalMethodArguments *a);
	IOReturn doMap(IOExternalMethodArguments *a);
	IOReturn doUnmap(IOExternalMethodArguments *a);
	IOReturn doAccelSurface(uint32_t selector, IOExternalMethodArguments *a);
	IOReturn doGlRegistry(uint32_t selector, IOExternalMethodArguments *a);
	IOReturn doSetCaps(IOExternalMethodArguments *a);
public:
	bool initWithTask(task_t owningTask, void *securityID, UInt32 type) override;
	IOReturn clientClose() override;
	void free() override;
	IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments *arguments, IOExternalMethodDispatch *dispatch,
	    OSObject *target, void *reference) override;
};

OSDefineMetaClassAndStructors(XnuDrm, IOService)
OSDefineMetaClassAndStructors(AGXDeviceUserClient, IOUserClient)

static bool bridgeInit()
{
	if (!gSurfLock) {
		gSurfLock = IOLockAlloc();
		if (!gSurfLock) return false;
	}
	if (gPoolLock) return true;
	IOLock *lk = IOLockAlloc();
	if (!lk) return false;
	for (int i = 0; i < XNUDRM_SMALL_SLOTS; i++) {
		gSmallBuf[i] = (uint8_t *)IOMallocData(XNUDRM_SMALL_CAP);
		if (!gSmallBuf[i]) goto fail;
	}
	for (int i = 0; i < XNUDRM_LARGE_SLOTS; i++) {
		gLargeBuf[i] = (uint8_t *)IOMallocData(XNUDRM_LARGE_CAP);
		if (!gLargeBuf[i]) goto fail;
	}
	gPoolLock = lk;
	return true;
fail:
	for (int i = 0; i < XNUDRM_SMALL_SLOTS; i++) {
		if (gSmallBuf[i]) { IOFreeData(gSmallBuf[i], XNUDRM_SMALL_CAP); gSmallBuf[i] = nullptr; }
	}
	for (int i = 0; i < XNUDRM_LARGE_SLOTS; i++) {
		if (gLargeBuf[i]) { IOFreeData(gLargeBuf[i], XNUDRM_LARGE_CAP); gLargeBuf[i] = nullptr; }
	}
	IOLockFree(lk);
	return false;
}

bool XnuDrm::start(IOService *provider)
{
	if (!IOService::start(provider)) return false;
	if (!bridgeInit()) return false;
	setProperty("IOUserClientClass", "AGXDeviceUserClient");
	registerService();
	IOLog("XnuDrm: GPU bridge ready\n");
	return true;
}

bool AGXDeviceUserClient::initWithTask(task_t owningTask, void *securityID, UInt32 type)
{
	if (type != XNUDRM_CONNECT_TYPE && type != kAccelSurfaceType &&
	    type != kAccelSurface2Type && type != kGlSurfaceRegType) {
		return false;
	}
	if (!IOUserClient::initWithTask(owningTask, securityID, type)) return false;
	if (!bridgeInit()) return false;	// opened on the accelerator before XnuDrm started
	fTask = owningTask;
	if (type == kAccelSurfaceType || type == kAccelSurface2Type) {
		fKind = kClientAccelSurface;
		return true;
	}
	if (type == kGlSurfaceRegType) {
		fKind = kClientGlRegistry;
		return true;
	}
	fKind = kClientDrm;
	xnudrm_hdr r;
	long n = simple(XNUDRM_OPEN, XNUDRM_VERSION, 0, &r);
	if (n < 0 || r.status) {
		IOLog("XnuDrm: xnudrmd did not open a client (%ld, %d)\n", n, n < 0 ? 0 : r.status);
		return false;
	}
	fClient = r.client;
	return true;
}

// A message without payload; uses stack-local buffers with max=sizeof(xnudrm_hdr) so it never takes a bounce-pool
// slot and always routes to fki_hostcall's concurrent small SHM slots.
long AGXDeviceUserClient::simple(uint32_t op, uint64_t a0, uint64_t a1, xnudrm_hdr *reply)
{
	xnudrm_hdr req = { .magic = XNUDRM_MAGIC, .op = op, .client = fClient, .arg0 = a0, .arg1 = a1 };
	xnudrm_hdr rep = {};
	long n = hostcallBuf(&req, sizeof(req), &rep, sizeof(rep));
	if (n >= 0) *reply = rep;
	return n;
}

IOReturn AGXDeviceUserClient::doCall(IOExternalMethodArguments *a)
{
	user_addr_t in = a->scalarInput[0], out = a->scalarInput[2];
	uint64_t inlen = a->scalarInput[1], outmax = a->scalarInput[3];
	if (inlen < sizeof(xnudrm_hdr) || inlen > XNUDRM_LARGE_CAP) return kIOReturnBadArgument;

	// Fast lockless stack path for header-only requests (FENCE_WAIT, FENCE_CLOSE, etc.).
	if (inlen == sizeof(xnudrm_hdr)) {
		xnudrm_hdr req = {}, rep = {};
		if (copyin(in, &req, sizeof(req))) return kIOReturnVMError;
		req.magic = XNUDRM_MAGIC;
		req.client = fClient;
		req.payload_len = 0;
		if (req.op != XNUDRM_IOCTL && req.op != XNUDRM_FENCE_WAIT && req.op != XNUDRM_FENCE_CLOSE)
			return kIOReturnUnsupported;
		long n = hostcallBuf(&req, sizeof(req), &rep, sizeof(rep));
		if (n < 0) { IOLog("XnuDrm: host call failed (%ld)\n", n); return kIOReturnNotResponding; }
		if ((uint64_t)n > outmax) return kIOReturnNoSpace;
		if (copyout(&rep, out, n)) return kIOReturnVMError;
		a->scalarOutput[0] = n;
		return kIOReturnSuccess;
	}

	// XNUDRM_IOCTL replies are at most inlen bytes (same layout); route <= 256 KiB calls to the 6 small slots.
	bool large = (inlen > XNUDRM_SMALL_CAP);
	int slotIdx = -1;
	uint8_t *buf = acquireSlot(large, &slotIdx);
	IOReturn ret = kIOReturnSuccess;
	xnudrm_hdr *h = (xnudrm_hdr *)buf;
	long n = -1;
	unsigned long replyMax;
	if (copyin(in, buf, inlen)) { ret = kIOReturnVMError; goto out; }
	h->magic = XNUDRM_MAGIC;
	h->client = fClient;
	h->payload_len = (uint32_t)(inlen - sizeof(*h));
	if (h->op != XNUDRM_IOCTL && h->op != XNUDRM_FENCE_WAIT && h->op != XNUDRM_FENCE_CLOSE) { ret = kIOReturnUnsupported; goto out; }
	replyMax = (h->op == XNUDRM_IOCTL) ? (unsigned long)inlen : sizeof(xnudrm_hdr);
	if (outmax < replyMax) replyMax = (unsigned long)outmax;
	n = hostcallBuf(buf, inlen, buf, replyMax);
	if (n < 0) { IOLog("XnuDrm: host call failed (%ld)\n", n); ret = kIOReturnNotResponding; goto out; }
	if ((uint64_t)n > outmax) { ret = kIOReturnNoSpace; goto out; }
	if (copyout(buf, out, n)) { ret = kIOReturnVMError; goto out; }
	a->scalarOutput[0] = n;
out:
	releaseSlot(large, slotIdx);
	return ret;
}

IOReturn AGXDeviceUserClient::doMap(IOExternalMethodArguments *a)
{
	uint64_t handle = a->scalarInput[0], size = a->scalarInput[1];
	// Worst-case 4 KiB-fragmented range reply is ((size + 4095) >> 12) * sizeof(xnudrm_range) = 16 B per 4K page.
	uint64_t pages = (size + 4095ull) >> 12;
	uint64_t worstReply = sizeof(xnudrm_hdr) + pages * sizeof(xnudrm_range);
	bool large = (pages == 0 || pages > (XNUDRM_SMALL_CAP - sizeof(xnudrm_hdr)) / sizeof(xnudrm_range));
	unsigned long replyMax = large ? XNUDRM_LARGE_CAP : (unsigned long)worstReply;
	int slotIdx = -1;
	uint8_t *buf = acquireSlot(large, &slotIdx);
	xnudrm_hdr *h = (xnudrm_hdr *)buf;
	*h = (xnudrm_hdr){ .magic = XNUDRM_MAGIC, .op = XNUDRM_MAP, .client = fClient, .arg0 = handle, .arg1 = size };
	long n = hostcallBuf(buf, sizeof(*h), buf, replyMax);
	xnudrm_hdr *r = (xnudrm_hdr *)buf;
	if (n < (long)sizeof(xnudrm_hdr) || r->status) {
		int rstatus = (n >= (long)sizeof(xnudrm_hdr)) ? r->status : 0;
		releaseSlot(large, slotIdx);
		IOLog("XnuDrm: map of handle %llu failed (%ld, %d)\n", handle, n, rstatus);
		return kIOReturnNoMemory;
	}
	uint64_t id = r->arg0;
	size_t avail = (size_t)n - sizeof(xnudrm_hdr);
	if (r->payload_len != avail || r->payload_len == 0 || (r->payload_len % sizeof(xnudrm_range)) != 0) {
		releaseSlot(large, slotIdx);
		xnudrm_hdr ur;
		simple(XNUDRM_UNMAP, id, 0, &ur);
		return kIOReturnBadArgument;
	}
	uint32_t nr = r->payload_len / sizeof(xnudrm_range);
	IOMemoryDescriptor *md = nullptr;
	IOMemoryMap *map = nullptr;
	void *drm4k = nullptr;
	uint64_t userAddr = 0;

	// Linux's pages, outside of XNU's own memory: map with the same cacheability and Inner-Shareable domain
	// Linux uses (MT_NORMAL_NC / MT_NORMAL with SH_INNER_MEMORY). Always prefer linux64_drm_map_4k under hosted
	// EL1 and fall back to IOMemoryDescriptor only on linux64_el0 (KERN_NOT_SUPPORTED with 4K pages).
	const xnudrm_range *rg = (const xnudrm_range *)(buf + sizeof(xnudrm_hdr));
	uint64_t maxCache = 0;
	for (uint32_t i = 0; i < nr; i++) {
		uint64_t c = rg[i].pa & 3ULL;
		if (c > maxCache) maxCache = c;
	}

	linux64_drm_range *ranges = (linux64_drm_range *)IOMallocData(nr * sizeof(linux64_drm_range));
	if (!ranges) {
		releaseSlot(large, slotIdx);
		xnudrm_hdr ur;
		simple(XNUDRM_UNMAP, id, 0, &ur);
		return kIOReturnNoMemory;
	}
	for (uint32_t i = 0; i < nr; i++) ranges[i] = (linux64_drm_range){ rg[i].pa, rg[i].len };
	releaseSlot(large, slotIdx);

	kern_return_t kr = linux64_drm_map_4k(fTask, ranges, nr, &userAddr, &drm4k);
	if (kr == KERN_NOT_SUPPORTED && PAGE_SIZE == 4096) {
		IOAddressRange *ioRanges = (IOAddressRange *)IOMallocData(nr * sizeof(IOAddressRange));
		if (ioRanges) {
			for (uint32_t i = 0; i < nr; i++) ioRanges[i] = (IOAddressRange){ ranges[i].pa & ~3ULL, ranges[i].len };
		}
		IOFreeData(ranges, nr * sizeof(linux64_drm_range));
		if (!ioRanges) {
			xnudrm_hdr ur;
			simple(XNUDRM_UNMAP, id, 0, &ur);
			return kIOReturnNoMemory;
		}
		IOOptionBits opts = kIODirectionInOut;
		opts |= kIOMemoryTypePhysical64;
		opts |= kIOMemoryMapperNone;
		IOOptionBits cacheOpt = (maxCache >= 2) ? kIOMapInhibitCache :
		                        (maxCache == 1) ? kIOMapWriteCombineCache : kIOMapCopybackCache;
		md = IOMemoryDescriptor::withAddressRanges(ioRanges, nr, opts, nullptr);
		IOFreeData(ioRanges, nr * sizeof(IOAddressRange));
		map = md ? md->createMappingInTask(fTask, 0, kIOMapAnywhere | cacheOpt) : nullptr;
		if (!map) {
			if (md) md->release();
			xnudrm_hdr ur;
			simple(XNUDRM_UNMAP, id, 0, &ur);
			return kIOReturnNoMemory;
		}
		userAddr = map->getAddress();
	} else {
		IOFreeData(ranges, nr * sizeof(linux64_drm_range));
		if (kr != KERN_SUCCESS) {
			xnudrm_hdr ur;
			simple(XNUDRM_UNMAP, id, 0, &ur);
			return kr == KERN_RESOURCE_SHORTAGE ? kIOReturnNoMemory : kIOReturnVMError;
		}
	}

	if (!fSlotLock) fSlotLock = IOLockAlloc();
	if (fSlotLock) IOLockLock(fSlotLock);
	unsigned i;
	for (i = 0; i < fNSlots && (fSlots[i].map || fSlots[i].drm4k); i++) ;
	if (i == fNSlots) {
		unsigned nn = fNSlots ? fNSlots * 2 : 64;
		Slot *s = (Slot *)IOMallocZeroData(nn * sizeof(Slot));
		if (!s) {
			if (fSlotLock) IOLockUnlock(fSlotLock);
			if (map) { map->release(); md->release(); }
			else if (drm4k) { linux64_drm_unmap_4k(drm4k); }
			xnudrm_hdr ur;
			simple(XNUDRM_UNMAP, id, 0, &ur);
			return kIOReturnNoMemory;
		}
		if (fSlots) { memcpy(s, fSlots, fNSlots * sizeof(Slot)); IOFreeData(fSlots, fNSlots * sizeof(Slot)); }
		fSlots = s; fNSlots = nn;
	}
	fSlots[i] = (Slot){ id, map, md, drm4k };
	if (fSlotLock) IOLockUnlock(fSlotLock);
	a->scalarOutput[0] = userAddr;
	a->scalarOutput[1] = id;
	return kIOReturnSuccess;
}

IOReturn AGXDeviceUserClient::doUnmap(IOExternalMethodArguments *a)
{
	uint64_t id = a->scalarInput[0];
	Slot hit = {};
	if (fSlotLock) IOLockLock(fSlotLock);
	for (unsigned i = 0; i < fNSlots; i++) {
		if ((fSlots[i].map || fSlots[i].drm4k) && fSlots[i].id == id) {
			hit = fSlots[i];
			fSlots[i] = (Slot){};
			break;
		}
	}
	if (fSlotLock) IOLockUnlock(fSlotLock);
	if (!hit.map && !hit.drm4k) return kIOReturnBadArgument;

	if (hit.map) {
		hit.map->release();	// unmaps from the task before Linux lets go of the pages
		hit.md->release();
	} else {
		linux64_drm_unmap_4k(hit.drm4k);
	}
	xnudrm_hdr r;
	simple(XNUDRM_UNMAP, id, 0, &r);
	return kIOReturnSuccess;
}

static bool readStructIn(IOExternalMethodArguments *a, void *dst, uint32_t len)
{
	if (a->structureInput && a->structureInputSize >= len) {
		memcpy(dst, a->structureInput, len);
		return true;
	}
	if (a->structureInputDescriptor && a->structureInputDescriptor->getLength() >= len) {
		return a->structureInputDescriptor->readBytes(0, dst, len) == len;
	}
	return false;
}

IOReturn AGXDeviceUserClient::doAccelSurface(uint32_t selector, IOExternalMethodArguments *a)
{
	switch (selector) {
	case 7: { // kIOAccelSurfaceSetIDMode
		if (a->scalarInputCount < 2) return kIOReturnBadArgument;
		uint32_t sid = (uint32_t)a->scalarInput[0];
		uint32_t mode = (uint32_t)a->scalarInput[1];
		if (!sid) return kIOReturnBadArgument;
		IOLockLock(gSurfLock);
		if (fSurfaceID && fSurfaceID != sid) {
			GlSurfaceEntry *prev = findSurfaceLocked(fSurfaceID);
			if (prev && prev->refcnt > 0 && --prev->refcnt == 0) *prev = (GlSurfaceEntry){};
			fSurfaceID = 0;
		}
		GlSurfaceEntry *e = allocSurfaceLocked(sid);
		if (!e) {
			IOLockUnlock(gSurfLock);
			return kIOReturnNoMemory;
		}
		if (fSurfaceID != sid) {
			e->refcnt++;
			fSurfaceID = sid;
		}
		e->mode = mode;
		IOLockUnlock(gSurfLock);
		return kIOReturnSuccess;
	}
	case 8: { // kIOAccelSurfaceSetScale
		struct { int16_t bx, by, bw, bh; int16_t sw, sh; } sc;
		if (fSurfaceID && readStructIn(a, &sc, sizeof(sc))) {
			IOLockLock(gSurfLock);
			GlSurfaceEntry *e = findSurfaceLocked(fSurfaceID);
			if (e) {
				if (e->width == 0 && sc.bw > 0 && sc.bh > 0) {
					e->width = (uint32_t)sc.bw;
					e->height = (uint32_t)sc.bh;
				}
				if (sc.sw > 0 && sc.sh > 0) {
					uint32_t nsw = (uint32_t)sc.sw, nsh = (uint32_t)sc.sh;
					if ((e->scaledW && e->scaledW != nsw) || (e->scaledH && e->scaledH != nsh)) {
						for (int i = 0; i < 4; i++) e->iosurfId[i] = 0;
					}
					e->scaledW = nsw;
					e->scaledH = nsh;
				}
			}
			IOLockUnlock(gSurfLock);
		}
		return kIOReturnSuccess;
	}
	case 6:  // kIOAccelSurfaceSetShapeBacking
	case 9:  // kIOAccelSurfaceSetShape
	case 17: { // kIOAccelSurfaceSetShapeBackingAndLength
		struct { uint32_t num_rects; int16_t x, y, w, h; } rgn;
		if (fSurfaceID && readStructIn(a, &rgn, sizeof(rgn)) && rgn.w > 0 && rgn.h > 0) {
			uint32_t nw = (uint32_t)rgn.w, nh = (uint32_t)rgn.h;
			IOLockLock(gSurfLock);
			GlSurfaceEntry *e = findSurfaceLocked(fSurfaceID);
			if (e) {
				if ((e->width && e->width != nw) || (e->height && e->height != nh)) {
					for (int i = 0; i < 4; i++) e->iosurfId[i] = 0;
				}
				e->width = nw;
				e->height = nh;
			}
			IOLockUnlock(gSurfLock);
		}
		return kIOReturnSuccess;
	}
	case 2: // kIOAccelSurfaceGetState
		if (a->scalarOutputCount >= 1) a->scalarOutput[0] = 1; // kIOAccelSurfaceStateIdleBit
		return kIOReturnSuccess;
	case 16: // kIOAccelSurfaceControl
		if (a->scalarOutputCount >= 1) a->scalarOutput[0] = 0;
		return kIOReturnSuccess;
	default:
		if (a->structureOutput && a->structureOutputSize > 0)
			memset(a->structureOutput, 0, a->structureOutputSize);
		if (a->scalarOutput && a->scalarOutputCount > 0) {
			for (uint32_t i = 0; i < a->scalarOutputCount; i++) a->scalarOutput[i] = 0;
		}
		return kIOReturnSuccess;
	}
}

IOReturn AGXDeviceUserClient::doGlRegistry(uint32_t selector, IOExternalMethodArguments *a)
{
	switch (selector) {
	case 0: { // QUERY_SURFACE(sid) -> (mode, w, h, id0, id1, id2, id3)
		if (a->scalarInputCount != 1 || a->scalarOutputCount < 7) return kIOReturnBadArgument;
		uint32_t sid = (uint32_t)a->scalarInput[0];
		IOLockLock(gSurfLock);
		GlSurfaceEntry *e = findSurfaceLocked(sid);
		if (!e) {
			IOLockUnlock(gSurfLock);
			return kIOReturnNotFound;
		}
		uint32_t w = e->width ? e->width : e->scaledW;
		uint32_t h = e->height ? e->height : e->scaledH;
		a->scalarOutput[0] = e->mode;
		a->scalarOutput[1] = w;
		a->scalarOutput[2] = h;
		for (int i = 0; i < 4; i++) a->scalarOutput[3 + i] = e->iosurfId[i];
		IOLockUnlock(gSurfLock);
		return kIOReturnSuccess;
	}
	case 1: { // BIND_IOSURFACE(sid, bufIdx, iosurfId, w, h, expectedOldId) -> (storedIosurfId)
		if (a->scalarInputCount < 5 || a->scalarOutputCount < 1) return kIOReturnBadArgument;
		uint32_t sid = (uint32_t)a->scalarInput[0];
		uint32_t bufIdx = (uint32_t)a->scalarInput[1];
		uint32_t iosId = (uint32_t)a->scalarInput[2];
		uint32_t w = (uint32_t)a->scalarInput[3];
		uint32_t h = (uint32_t)a->scalarInput[4];
		uint32_t expectedOld = (a->scalarInputCount >= 6) ? (uint32_t)a->scalarInput[5] : 0u;
		if (!sid || bufIdx >= 4) return kIOReturnBadArgument;
		IOLockLock(gSurfLock);
		GlSurfaceEntry *e = findSurfaceLocked(sid);
		if (!e) {
			IOLockUnlock(gSurfLock);
			return kIOReturnNotFound;
		}
		if (e->width == 0 && w > 0 && h > 0) {
			e->width = w;
			e->height = h;
		}
		if (iosId != 0 && (e->iosurfId[bufIdx] == 0 || e->iosurfId[bufIdx] == expectedOld)) {
			e->iosurfId[bufIdx] = iosId;
		}
		a->scalarOutput[0] = e->iosurfId[bufIdx];
		IOLockUnlock(gSurfLock);
		return kIOReturnSuccess;
	}
	case 2: { // CLEAR_IOSURFACES(sid)
		if (a->scalarInputCount != 1) return kIOReturnBadArgument;
		uint32_t sid = (uint32_t)a->scalarInput[0];
		IOLockLock(gSurfLock);
		GlSurfaceEntry *e = findSurfaceLocked(sid);
		if (e) {
			for (int i = 0; i < 4; i++) e->iosurfId[i] = 0;
		}
		IOLockUnlock(gSurfLock);
		return kIOReturnSuccess;
	}
	default:
		return kIOReturnUnsupported;
	}
}

// What the Metal device can do (a blob the Metal plugin makes and reads: gpu/xnu-cpu-metal, XcmCaps), kept on the service
// the client was opened on as the property "XnuMetalCaps". The first process to open the GPU after a boot (WindowServer)
// leaves it here once it has the device; a process that starts later takes it from the registry and does not wait for
// its own device to answer. Written once a boot, by WindowServer's user or root: it says what every later process will
// believe of the GPU.
IOReturn AGXDeviceUserClient::doSetCaps(IOExternalMethodArguments *a)
{
	if (!a->structureInput || a->structureInputSize < 16 || a->structureInputSize > 4096) return kIOReturnBadArgument;
	uid_t uid = kauth_cred_getuid(kauth_cred_get());
	if (uid != 0 && uid != 88) return kIOReturnNotPermitted;	// 88: _windowserver
	IOService *sv = getProvider();
	if (!sv) return kIOReturnNotAttached;
	OSData *d = OSData::withBytes(a->structureInput, a->structureInputSize);
	if (!d) return kIOReturnNoMemory;
	IOLockLock(gSurfLock);	// written once: of two callers at once, one finds it there
	IOReturn ret = kIOReturnExclusiveAccess;
	if (!sv->getProperty("XnuMetalCaps")) ret = sv->setProperty("XnuMetalCaps", d) ? kIOReturnSuccess : kIOReturnNoMemory;
	IOLockUnlock(gSurfLock);
	d->release();
	return ret;
}

IOReturn AGXDeviceUserClient::externalMethod(uint32_t selector, IOExternalMethodArguments *a, IOExternalMethodDispatch *,
    OSObject *, void *)
{
	if (fKind == kClientAccelSurface) return doAccelSurface(selector, a);
	if (fKind == kClientGlRegistry) return doGlRegistry(selector, a);
	if (fKind != kClientDrm) return kIOReturnNotOpen;
	switch (selector) {
	case 0: if (a->scalarInputCount != 4 || a->scalarOutputCount != 1) return kIOReturnBadArgument; return doCall(a);
	case 1: if (a->scalarInputCount != 2 || a->scalarOutputCount != 2) return kIOReturnBadArgument; return doMap(a);
	case 2: if (a->scalarInputCount != 1) return kIOReturnBadArgument; return doUnmap(a);
	case 3: return doSetCaps(a);
	}
	return kIOReturnUnsupported;
}

IOReturn AGXDeviceUserClient::clientClose()
{
	if (fKind == kClientAccelSurface && fSurfaceID && gSurfLock) {
		IOLockLock(gSurfLock);
		GlSurfaceEntry *e = findSurfaceLocked(fSurfaceID);
		if (e && e->refcnt > 0 && --e->refcnt == 0) *e = (GlSurfaceEntry){};
		fSurfaceID = 0;
		IOLockUnlock(gSurfLock);
	}
	if (fSlotLock) IOLockLock(fSlotLock);
	for (unsigned i = 0; i < fNSlots; i++) {
		if (fSlots[i].map) { fSlots[i].map->release(); fSlots[i].md->release(); fSlots[i] = (Slot){}; }
		else if (fSlots[i].drm4k) { linux64_drm_unmap_4k(fSlots[i].drm4k); fSlots[i] = (Slot){}; }
	}
	if (fSlotLock) IOLockUnlock(fSlotLock);
	if (fClient) {
		xnudrm_hdr r;
		simple(XNUDRM_CLOSE, 0, 0, &r);	// xnudrmd drops the client's mappings, fences and DRM file
		fClient = 0;
	}
	terminate();
	return kIOReturnSuccess;
}

void AGXDeviceUserClient::free()
{
	if (fSlots) IOFreeData(fSlots, fNSlots * sizeof(Slot));
	if (fSlotLock) IOLockFree(fSlotLock);
	IOUserClient::free();
}

extern "C" {
kern_return_t native_kext_start(kmod_info_t *, void *) { return KERN_SUCCESS; }
kern_return_t native_kext_stop(kmod_info_t *, void *) { return KERN_SUCCESS; }
}
