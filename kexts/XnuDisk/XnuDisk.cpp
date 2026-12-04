// SPDX-License-Identifier: APSL-2.0
// XnuDisk: the hosted macOS's internal disk (slot 0) and hot-pluggable external SSDs (slots 1..8),
// backed by files or block devices on the Linux side.
//
// Slot 0 is a whole disk as macOS makes one (GPT + APFS container), published after IOBSD so root mount cannot deadlock.
// Slots 1..8 are polled from the host via linux64_edisk_poll and attached/ejected dynamically as external removable SSDs.
// I/O goes through the host: bsd/kern/linux64_host.c -> xnu.ko, using zero-copy physical SG when aligned and bounce
// slots otherwise, with TRIM/UNMAP (doUnmap) and fsync (doSynchronize).
// IOBlockStorageDevice.h declares some of its virtual methods (doLockUnlockMedia, reportLockability,
// reportPollRequirements, doDiscard) only under TARGET_OS_OSX; the collection's IOStorageFamily is the macOS one, so
// without it this class's vtable is three slots short of the family's and the family's calls land on the wrong methods
// (a PAC failure at the first, reportRemovability, from IOBlockStorageDriver::handleStart).
#include <TargetConditionals.h>
#undef TARGET_OS_OSX
#define TARGET_OS_OSX 1
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/storage/IOBlockStorageDevice.h>
#include <IOKit/storage/IOStorage.h>
#include <IOKit/storage/IOStorageProtocolCharacteristics.h>
#include <IOKit/storage/IOStorageDeviceCharacteristics.h>
#include <kern/thread.h>

#define XNU_EDISK_MAX_SLOTS 8U
#define XNU_EDISK_PRESENT   (1U << 0)
#define XNU_EDISK_READONLY  (1U << 1)
#define XNU_EDISK_REMOVABLE (1U << 2)
#define XNU_EDISK_EJECT_REQ (1U << 3)

struct XnuDiskSgEnt {
    uint64_t pa;
    uint64_t len;
};

struct XnuEdiskInfo {
    uint32_t slot;
    uint32_t gen;
    uint32_t flags;
    uint32_t block_size;
    uint64_t size;
    char label[32];
    int64_t result;
};

extern "C" uint64_t linux64_disk_size(void);
extern "C" long linux64_disk_rw(int write, void *buffer, unsigned long length, unsigned long offset);
extern "C" long linux64_disk_rw_sg(int write, const XnuDiskSgEnt *ents, uint32_t nents, unsigned long length, unsigned long offset);
extern "C" long linux64_disk_discard(unsigned long offset, unsigned long length);
extern "C" long linux64_disk_sync(void);

extern "C" long linux64_edisk_poll(uint32_t slot, XnuEdiskInfo *info);
extern "C" long linux64_edisk_rw(uint32_t slot, uint32_t gen, int write, void *buffer, unsigned long length, unsigned long offset);
extern "C" long linux64_edisk_rw_sg(uint32_t slot, uint32_t gen, int write, const XnuDiskSgEnt *ents, uint32_t nents,
                                    unsigned long length, unsigned long offset);
extern "C" long linux64_edisk_discard(uint32_t slot, uint32_t gen, unsigned long offset, unsigned long length);
extern "C" long linux64_edisk_sync(uint32_t slot, uint32_t gen);
extern "C" long linux64_edisk_ejected(uint32_t slot, uint32_t gen);

namespace {
constexpr UInt64 kBlockSize = 512;          // the partition table's LBA size as the host tools wrote it
constexpr IOByteCount kBounce = 1024 * 1024; // the largest piece one upcall moves
constexpr unsigned kBounceSlots = 32;        // concurrent bounce slots for parallel disk I/O across CPUs
constexpr unsigned kExtraBounceSlots = 8;    // concurrent bounce slots for external hotplug SSDs
constexpr unsigned kSgMaxEnts = 64;          // physical scatter-gather segments per zero-copy upcall
constexpr uint32_t kHotplugPollMs = 500;     // host extra-disk poll interval
}

class XnuDisk : public IOBlockStorageDevice {
    OSDeclareDefaultStructors(XnuDisk)
    uint32_t fSlot = 0;
    uint32_t fGen = 0;
    UInt64 fSize = 0;
    UInt64 fBlocks = 0, fBlockSize = kBlockSize;
    IOLock *fLock = nullptr;
    uint8_t *fBounce[kBounceSlots] = {};
    unsigned fNumSlots = 0;
    uint32_t fBusyMask = 0;
    volatile bool fSgSupported = true;
    bool fReadOnly = false;
    bool fRemovable = false;
    volatile bool fEjected = false;
    volatile bool fMediaChanged = false;
    XnuDisk *fChildren[XNU_EDISK_MAX_SLOTS] = {};
    char fVendor[8] = "Apple", fProduct[32] = "xnulinux Disk", fRevision[8] = "1.0", fInfo[4] = "";

    int acquireBounceSlot();
    void releaseBounceSlot(unsigned slot);
    long diskRw(int write, void *buffer, unsigned long length, unsigned long offset) const;
    long diskRwSg(int write, const XnuDiskSgEnt *ents, uint32_t nents, unsigned long length, unsigned long offset) const;
    long diskDiscard(unsigned long offset, unsigned long length) const;
    long diskSync() const;
    bool initSlot(uint32_t slot, const XnuEdiskInfo &info);
    void ejectFromHost();
    void pollHotplug(bool &unsupported);

public:
    bool start(IOService *provider) override;
    static void publishAfterBSD(void *self, wait_result_t);
    static void hotplugLoop(void *self, wait_result_t);
    void free() override;
    IOReturn doEjectMedia() override;
    IOReturn doFormatMedia(UInt64) override { return kIOReturnUnsupported; }
    UInt32 doGetFormatCapacities(UInt64 *capacities, UInt32 max) const override
    {
        if (capacities && max)
            capacities[0] = fBlocks * fBlockSize;
        return 1;
    }
    char *getVendorString() override { return fVendor; }
    char *getProductString() override { return fProduct; }
    char *getRevisionString() override { return fRevision; }
    char *getAdditionalDeviceInfoString() override { return fInfo; }
    IOReturn reportBlockSize(UInt64 *size) override { *size = fBlockSize; return kIOReturnSuccess; }
    IOReturn reportEjectability(bool *ejectable) override { *ejectable = (fSlot > 0); return kIOReturnSuccess; }
    IOReturn reportMaxValidBlock(UInt64 *block) override { *block = fBlocks - 1; return kIOReturnSuccess; }
    IOReturn reportMediaState(bool *present, bool *changed) override
    {
        *present = !fEjected;
        if (changed) {
            *changed = fMediaChanged;
            fMediaChanged = false;
        }
        return kIOReturnSuccess;
    }
    IOReturn reportRemovability(bool *removable) override { *removable = fRemovable; return kIOReturnSuccess; }
    IOReturn reportWriteProtection(bool *protect) override { *protect = fReadOnly; return kIOReturnSuccess; }
    IOReturn getWriteCacheState(bool *enabled) override { *enabled = false; return kIOReturnSuccess; }
    IOReturn setWriteCacheState(bool) override { return kIOReturnSuccess; }
    IOReturn doSynchronize(UInt64, UInt64, IOStorageSynchronizeOptions) override;
    IOReturn doUnmap(IOBlockStorageDeviceExtent *extents, UInt32 extentsCount, IOStorageUnmapOptions options = 0) override;
    IOReturn doAsyncReadWrite(IOMemoryDescriptor *buffer, UInt64 block, UInt64 nblks, IOStorageAttributes *attributes,
                              IOStorageCompletion *completion) override;
};

OSDefineMetaClassAndStructors(XnuDisk, IOBlockStorageDevice)

long XnuDisk::diskRw(int write, void *buffer, unsigned long length, unsigned long offset) const
{
    if (fSlot == 0)
        return linux64_disk_rw(write, buffer, length, offset);
    return linux64_edisk_rw(fSlot, fGen, write, buffer, length, offset);
}

long XnuDisk::diskRwSg(int write, const XnuDiskSgEnt *ents, uint32_t nents, unsigned long length, unsigned long offset) const
{
    if (fSlot == 0)
        return linux64_disk_rw_sg(write, ents, nents, length, offset);
    return linux64_edisk_rw_sg(fSlot, fGen, write, ents, nents, length, offset);
}

long XnuDisk::diskDiscard(unsigned long offset, unsigned long length) const
{
    if (fSlot == 0)
        return linux64_disk_discard(offset, length);
    return linux64_edisk_discard(fSlot, fGen, offset, length);
}

long XnuDisk::diskSync() const
{
    if (fSlot == 0)
        return linux64_disk_sync();
    return linux64_edisk_sync(fSlot, fGen);
}

bool XnuDisk::initSlot(uint32_t slot, const XnuEdiskInfo &info)
{
    if (!IOBlockStorageDevice::init(nullptr))
        return false;
    fSlot = slot;
    fGen = info.gen;
    fSize = info.size;
    fBlockSize = (info.block_size == 4096) ? 4096 : kBlockSize;
    fReadOnly = (info.flags & XNU_EDISK_READONLY) != 0;
    fRemovable = true;
    fEjected = false;
    fMediaChanged = false;
    if (info.label[0] != '\0') {
        size_t i = 0;
        for (; i + 1 < sizeof(fProduct) && info.label[i] != '\0'; i++)
            fProduct[i] = info.label[i];
        fProduct[i] = '\0';
    } else {
        static const char pfx[] = "xnulinux Disk ";
        size_t i = 0;
        for (; pfx[i] != '\0' && i + 2 < sizeof(fProduct); i++)
            fProduct[i] = pfx[i];
        fProduct[i++] = static_cast<char>('0' + (slot % 10U));
        fProduct[i] = '\0';
    }
    return true;
}

bool XnuDisk::start(IOService *provider)
{
    UInt64 bytes = (fSlot == 0) ? linux64_disk_size() : fSize;
    if (bytes < 2 * 4096 || !IOBlockStorageDevice::start(provider))
        return false;
    fLock = IOLockAlloc();
    if (!fLock)
        return false;
    bool bounceAligned = true;
    unsigned wantSlots = (fSlot == 0) ? kBounceSlots : kExtraBounceSlots;
    for (unsigned i = 0; i < wantSlots; i++) {
        fBounce[i] = (uint8_t *)IOMallocData(kBounce);
        if (!fBounce[i])
            break;
        if (((uintptr_t)fBounce[i] & 4095u) != 0)
            bounceAligned = false;
        ++fNumSlots;
    }
    if (fNumSlots == 0)
        return false;
    if (!bounceAligned)
        IOLog("XnuDisk: warning: bounce buffer not 4K-aligned\n");
    // ... or 4096, when the GPT header (LBA 1) is at byte 4096 and not at 512
    if (diskRw(0, fBounce[0], 8, 4096) == 8 && !memcmp(fBounce[0], "EFI PART", 8) &&
        !(diskRw(0, fBounce[0], 8, 512) == 8 && !memcmp(fBounce[0], "EFI PART", 8)))
        fBlockSize = 4096;
    fBlocks = bytes / fBlockSize;
    // Slot 0 is internal (the Mac's boot SSD); slots 1..8 are external hot-pluggable SSDs.
    OSDictionary *protocol = OSDictionary::withCapacity(2);
    OSDictionary *device = OSDictionary::withCapacity(3);
    if (protocol && device) {
        OSString *virt = OSString::withCString(kIOPropertyPhysicalInterconnectTypeVirtual);
        OSString *location = OSString::withCString(fSlot == 0 ? kIOPropertyInternalKey : kIOPropertyExternalKey);
        OSString *product = OSString::withCString(fProduct);
        OSString *vendor = OSString::withCString(fVendor);
        OSString *medium = OSString::withCString(kIOPropertyMediumTypeSolidStateKey);
        protocol->setObject(kIOPropertyPhysicalInterconnectTypeKey, virt);
        protocol->setObject(kIOPropertyPhysicalInterconnectLocationKey, location);
        device->setObject(kIOPropertyProductNameKey, product);
        device->setObject(kIOPropertyVendorNameKey, vendor);
        if (medium)
            device->setObject(kIOPropertyMediumTypeKey, medium);
        IORegistryEntry *chosen = fSlot == 0 ? IORegistryEntry::fromPath("/chosen", gIODTPlane) : nullptr;
        OSData *value = chosen ? OSDynamicCast(OSData, chosen->getProperty("disk-medium-type")) : nullptr;
        if (value && value->getLength() > 1 && !((const char *)value->getBytesNoCopy())[value->getLength() - 1]) {
            OSString *type = OSString::withCString((const char *)value->getBytesNoCopy());
            if (type) device->setObject(kIOPropertyMediumTypeKey, type);
            OSSafeReleaseNULL(type);
        }
        OSSafeReleaseNULL(chosen);
        setProperty(kIOPropertyProtocolCharacteristicsKey, protocol);
        setProperty(kIOPropertyDeviceCharacteristicsKey, device);
        OSSafeReleaseNULL(virt);
        OSSafeReleaseNULL(location);
        OSSafeReleaseNULL(product);
        OSSafeReleaseNULL(vendor);
        OSSafeReleaseNULL(medium);
    }
    OSSafeReleaseNULL(protocol);
    OSSafeReleaseNULL(device);
    if (OSDictionary *features = OSDictionary::withCapacity(1)) {
        features->setObject(kIOStorageFeatureUnmap, kOSBooleanTrue);
        setProperty(kIOStorageFeaturesKey, features);
        features->release();
    }
    if (fSlot == 0) {
        /*
         * The disk is published once the IOBSD resource is (bsd_init's IOKitBSDInit publishes it, then waits for the root
         * disk). Published earlier, it can deadlock the boot: APFS starts the first container's volumes holding its lock and
         * waits there for IOBSD on IOResources, while IOResources' own matching (re-run when IOBSD is published) probes
         * an APFS personality that needs that lock; the main container is never probed and bsd_init waits for its root
         * volume forever (often, on one CPU). A Mac's internal disk sits under its PCIe controller and
         * appears in its own time; ours hangs off IOResources and appears at once.
         */
        thread_t thread;
        retain();
        if (kernel_thread_start(&XnuDisk::publishAfterBSD, this, &thread) == KERN_SUCCESS) {
            thread_deallocate(thread);
        } else {
            release();
            registerService();
        }
        IOLog("XnuDisk: %llu blocks of %llu bytes (%llu MB, %u bounce slots)\n", fBlocks, fBlockSize, bytes >> 20, fNumSlots);
    } else {
        IOLog("XnuDisk[slot %u gen %u]: %s %llu blocks of %llu bytes (%llu MB%s)\n",
              fSlot, fGen, fProduct, fBlocks, fBlockSize, bytes >> 20, fReadOnly ? ", ro" : "");
    }
    return true;
}

void XnuDisk::publishAfterBSD(void *arg, wait_result_t)
{
    XnuDisk *self = (XnuDisk *)arg;
    OSDictionary *match = IOService::resourceMatching("IOBSD");
    IOService *bsd = match ? IOService::waitForMatchingService(match) : nullptr;
    OSSafeReleaseNULL(match);
    OSSafeReleaseNULL(bsd);
    self->registerService();
    IOLog("XnuDisk: published after IOBSD\n");

    thread_t hpThread;
    self->retain();
    if (kernel_thread_start(&XnuDisk::hotplugLoop, self, &hpThread) == KERN_SUCCESS) {
        thread_deallocate(hpThread);
    } else {
        self->release();
    }

    self->release();
    thread_terminate(current_thread());
}

void XnuDisk::ejectFromHost()
{
    bool already = false;
    if (fLock)
        IOLockLock(fLock);
    already = fEjected;
    fEjected = true;
    fMediaChanged = true;
    if (fLock)
        IOLockUnlock(fLock);
    if (!already) {
        doSynchronize(0, 0, 0);
        terminate();
        linux64_edisk_ejected(fSlot, fGen);
    }
}

void XnuDisk::pollHotplug(bool &unsupported)
{
    IOService *provider = getProvider();
    if (!provider)
        provider = getResourceService();

    for (uint32_t slot = 1; slot <= XNU_EDISK_MAX_SLOTS; slot++) {
        XnuEdiskInfo info = {};
        long r = linux64_edisk_poll(slot, &info);
        if (r == -38) {
            IOLog("XnuDisk: host does not support hotplug disks (-ENOSYS)\n");
            unsupported = true;
            return;
        }
        if (r != 0)
            continue;

        unsigned idx = slot - 1U;
        XnuDisk *cur = fChildren[idx];
        bool wantActive = (info.flags & XNU_EDISK_PRESENT) != 0 &&
                          (info.flags & XNU_EDISK_EJECT_REQ) == 0 &&
                          info.size >= 2 * 4096;

        if (cur && (!wantActive || cur->fGen != info.gen || cur->fEjected)) {
            IOLog("XnuDisk[slot %u gen %u]: detaching\n", slot, cur->fGen);
            cur->ejectFromHost();
            cur->release();
            fChildren[idx] = nullptr;
            cur = nullptr;
        }

        if (!cur && wantActive && provider) {
            XnuDisk *child = OSTypeAlloc(XnuDisk);
            if (!child)
                continue;
            if (!child->initSlot(slot, info) || !child->attach(provider)) {
                child->release();
                continue;
            }
            if (!child->start(provider)) {
                child->detach(provider);
                child->release();
                continue;
            }
            child->registerService();
            fChildren[idx] = child;
        }
    }
}

void XnuDisk::hotplugLoop(void *arg, wait_result_t)
{
    XnuDisk *self = (XnuDisk *)arg;
    bool unsupported = false;

    while (!self->isInactive() && !unsupported) {
        self->pollHotplug(unsupported);
        if (unsupported || self->isInactive())
            break;
        IOSleep(kHotplugPollMs);
    }
    self->release();
    thread_terminate(current_thread());
}

IOReturn XnuDisk::doEjectMedia()
{
    if (fSlot == 0)
        return kIOReturnUnsupported;
    bool already = false;
    if (fLock)
        IOLockLock(fLock);
    already = fEjected;
    fEjected = true;
    fMediaChanged = true;
    if (fLock)
        IOLockUnlock(fLock);
    if (!already) {
        doSynchronize(0, 0, 0);
        retain();
        terminate();
        linux64_edisk_ejected(fSlot, fGen);
        release();
    }
    return kIOReturnSuccess;
}

void XnuDisk::free()
{
    for (unsigned i = 0; i < XNU_EDISK_MAX_SLOTS; i++)
        OSSafeReleaseNULL(fChildren[i]);
    for (unsigned i = 0; i < kBounceSlots; i++) {
        if (fBounce[i]) {
            IOFreeData(fBounce[i], kBounce);
            fBounce[i] = nullptr;
        }
    }
    fNumSlots = 0;
    if (fLock)
        IOLockFree(fLock);
    fLock = nullptr;
    IOBlockStorageDevice::free();
}

int XnuDisk::acquireBounceSlot()
{
    IOLockLock(fLock);
    for (;;) {
        for (unsigned i = 0; i < fNumSlots; i++) {
            if (!(fBusyMask & (1u << i))) {
                fBusyMask |= (1u << i);
                IOLockUnlock(fLock);
                return static_cast<int>(i);
            }
        }
        IOLockSleep(fLock, &fBusyMask, THREAD_UNINT);
    }
}

void XnuDisk::releaseBounceSlot(unsigned slot)
{
    IOLockLock(fLock);
    fBusyMask &= ~(1u << slot);
    IOLockWakeup(fLock, &fBusyMask, true);
    IOLockUnlock(fLock);
}

IOReturn XnuDisk::doUnmap(IOBlockStorageDeviceExtent *extents, UInt32 extentsCount, IOStorageUnmapOptions)
{
    if (fEjected)
        return kIOReturnNoMedia;
    if (fReadOnly)
        return kIOReturnNotWritable;
    if (!extents || extentsCount == 0)
        return kIOReturnSuccess;
    for (UInt32 i = 0; i < extentsCount; i++) {
        UInt64 start = extents[i].blockStart;
        UInt64 count = extents[i].blockCount;
        if (count == 0)
            continue;
        if (start > fBlocks || count > fBlocks - start)
            return kIOReturnBadArgument;
        diskDiscard(start * fBlockSize, count * fBlockSize);
    }
    return kIOReturnSuccess;
}

IOReturn XnuDisk::doAsyncReadWrite(IOMemoryDescriptor *buffer, UInt64 block, UInt64 nblks, IOStorageAttributes *,
                                   IOStorageCompletion *completion)
{
    if (!buffer || block > fBlocks || nblks > fBlocks - block)
        return kIOReturnBadArgument;
    if (fEjected) {
        IOStorage::complete(completion, kIOReturnNoMedia, 0);
        return kIOReturnSuccess;
    }
    if (nblks == 0) {
        IOStorage::complete(completion, kIOReturnSuccess, 0);
        return kIOReturnSuccess;
    }
    bool write = buffer->getDirection() == kIODirectionOut;
    if (write && fReadOnly) {
        IOStorage::complete(completion, kIOReturnNotWritable, 0);
        return kIOReturnSuccess;
    }
    IOByteCount total = nblks * fBlockSize, done = 0;
    UInt64 baseOff = block * fBlockSize;
    IOReturn status = buffer->prepare();
    if (status == kIOReturnSuccess) {
        // Zero-copy physical scatter-gather fast path: bypasses XnuDisk bounce memcpy & host AT page walks.
        if (fSgSupported && ((baseOff | total) & 4095u) == 0) {
            while (done < total) {
                XnuDiskSgEnt ents[kSgMaxEnts];
                uint32_t nents = 0;
                IOByteCount chunk = 0;
                IOByteCount maxChunk = total - done < kBounce ? total - done : kBounce;
                bool sgOk = true;
                while (chunk < maxChunk && nents < kSgMaxEnts) {
                    IOByteCount segLen = 0;
                    addr64_t pa = buffer->getPhysicalSegment(done + chunk, &segLen, kIOMemoryMapperNone);
                    if (pa == 0 || segLen == 0) {
                        sgOk = false;
                        break;
                    }
                    if (segLen > maxChunk - chunk)
                        segLen = maxChunk - chunk;
                    if (((pa | segLen) & 4095u) != 0) {
                        sgOk = false;
                        break;
                    }
                    ents[nents].pa = pa;
                    ents[nents].len = segLen;
                    ++nents;
                    chunk += segLen;
                }
                if (!sgOk || nents == 0)
                    break;
                long moved = diskRwSg(write, ents, nents, chunk, baseOff + done);
                if (moved == -38) {
                    fSgSupported = false;
                    break;
                }
                if (moved == -22)
                    break;
                if (moved != (long)chunk) {
                    IOLog("XnuDisk: sg %s of %llu bytes at block %llu failed (%ld)\n", write ? "write" : "read",
                          (UInt64)chunk, block + done / fBlockSize, moved);
                    status = moved == -30 ? kIOReturnNotWritable : moved == -6 ? kIOReturnNoMedia : kIOReturnIOError;
                    break;
                }
                done += chunk;
            }
        }
        if (status == kIOReturnSuccess && done < total) {
            int slot = acquireBounceSlot();
            uint8_t *bounce = fBounce[slot];
            while (done < total) {
                IOByteCount piece = total - done < kBounce ? total - done : kBounce;
                if (write && buffer->readBytes(done, bounce, piece) != piece) {
                    status = kIOReturnIOError;
                    break;
                }
                long moved = diskRw(write, bounce, piece, baseOff + done);
                if (moved != (long)piece) {
                    IOLog("XnuDisk: %s of %llu bytes at block %llu failed (%ld)\n", write ? "write" : "read", (UInt64)piece,
                          block + done / fBlockSize, moved);
                    status = moved == -30 ? kIOReturnNotWritable : moved == -6 ? kIOReturnNoMedia : kIOReturnIOError;
                    break;
                }
                if (!write && buffer->writeBytes(done, bounce, piece) != piece) {
                    status = kIOReturnIOError;
                    break;
                }
                done += piece;
            }
            releaseBounceSlot(static_cast<unsigned>(slot));
        }
        buffer->complete();
    }
    IOStorage::complete(completion, status, status == kIOReturnSuccess ? total : done);
    return kIOReturnSuccess;
}

// The written blocks to the host's disk. Reads and writes may go on meanwhile (no lock: the bounce buffer is not used).
IOReturn XnuDisk::doSynchronize(UInt64, UInt64, IOStorageSynchronizeOptions)
{
    if (fEjected && fSlot > 0)
        return kIOReturnSuccess;
    long status = diskSync();
    if (status == 0 || status == -38 || (fSlot > 0 && status == -6))   // -ENOSYS: an xnu.ko from before the call, which cannot flush (as it was)
        return kIOReturnSuccess;
    IOLog("XnuDisk: the host could not flush the disk (%ld)\n", status);
    return kIOReturnIOError;
}

// Module start/stop for the collection's kext entry; the driver starts through IOKit matching.
#include <mach/kmod.h>
extern "C" {
kern_return_t native_kext_start(kmod_info_t *, void *) { return KERN_SUCCESS; }
kern_return_t native_kext_stop(kmod_info_t *, void *) { return KERN_SUCCESS; }
}
