// SPDX-License-Identifier: APSL-2.0
// XnuDisk: the hosted macOS's internal disk, a block storage device whose blocks are a file on the Linux side.
//
// The file is a whole disk as macOS makes one: a GUID partition table and an APFS container (System and Data volumes),
// built on a macOS host with Apple's own tools (scripts/mk-macvm-disk.sh). IOStorageFamily's IOBlockStorageDriver takes
// this device, publishes its media, the GUID partition scheme finds the container partition and APFS mounts its volumes,
// as on a Mac's internal SSD. I/O goes through the host: xnu.ko disk=, LINUX64_CALL_DISK_RW and _SIZE in
// bsd/kern/linux64_host.c, done synchronously through a bounce buffer (the host reads and writes the file in Linux context).
// A flush (doSynchronize: DKIOCSYNCHRONIZE, which F_FULLFSYNC and the file systems' journal and checkpoint barriers come
// down to) has the host fsync the file via LINUX64_CALL_DISK_SYNC.
// IOBlockStorageDevice.h declares some of its virtual methods (doLockUnlockMedia, reportLockability,
// reportPollRequirements, doDiscard) only under TARGET_OS_OSX; the collection's IOStorageFamily is the macOS one, so
// without it this class's vtable is three slots short of the family's and the family's calls land on the wrong methods
// (a PAC failure at the first, reportRemovability, from IOBlockStorageDriver::handleStart).
#include <TargetConditionals.h>
#undef TARGET_OS_OSX
#define TARGET_OS_OSX 1
#include <IOKit/IOLib.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/storage/IOBlockStorageDevice.h>
#include <IOKit/storage/IOStorage.h>
#include <IOKit/storage/IOStorageProtocolCharacteristics.h>
#include <IOKit/storage/IOStorageDeviceCharacteristics.h>
#include <kern/thread.h>

struct XnuDiskSgEnt {
    uint64_t pa;
    uint64_t len;
};

extern "C" uint64_t linux64_disk_size(void);
extern "C" long linux64_disk_rw(int write, void *buffer, unsigned long length, unsigned long offset);
extern "C" long linux64_disk_rw_sg(int write, const XnuDiskSgEnt *ents, uint32_t nents, unsigned long length, unsigned long offset);
extern "C" long linux64_disk_discard(unsigned long offset, unsigned long length);
extern "C" long linux64_disk_sync(void);

namespace {
constexpr UInt64 kBlockSize = 512;          // the partition table's LBA size as the host tools wrote it
constexpr IOByteCount kBounce = 1024 * 1024; // the largest piece one upcall moves
constexpr unsigned kBounceSlots = 32;        // concurrent bounce slots for parallel disk I/O across CPUs
constexpr unsigned kSgMaxEnts = 64;          // physical scatter-gather segments per zero-copy upcall
}

class XnuDisk : public IOBlockStorageDevice {
    OSDeclareDefaultStructors(XnuDisk)
    UInt64 fBlocks = 0, fBlockSize = kBlockSize;
    IOLock *fLock = nullptr;
    uint8_t *fBounce[kBounceSlots] = {};
    unsigned fNumSlots = 0;
    uint32_t fBusyMask = 0;
    volatile bool fSgSupported = true;
    char fVendor[8] = "Apple", fProduct[24] = "xnulinux Disk", fRevision[8] = "1.0", fInfo[4] = "";

    int acquireBounceSlot();
    void releaseBounceSlot(unsigned slot);

public:
    bool start(IOService *provider) override;
    static void publishAfterBSD(void *self, wait_result_t);
    void free() override;
    IOReturn doEjectMedia() override { return kIOReturnUnsupported; }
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
    IOReturn reportEjectability(bool *ejectable) override { *ejectable = false; return kIOReturnSuccess; }
    IOReturn reportMaxValidBlock(UInt64 *block) override { *block = fBlocks - 1; return kIOReturnSuccess; }
    IOReturn reportMediaState(bool *present, bool *changed) override
    {
        *present = true;
        if (changed)
            *changed = false;
        return kIOReturnSuccess;
    }
    IOReturn reportRemovability(bool *removable) override { *removable = false; return kIOReturnSuccess; }
    IOReturn reportWriteProtection(bool *protect) override { *protect = false; return kIOReturnSuccess; }
    IOReturn getWriteCacheState(bool *enabled) override { *enabled = false; return kIOReturnSuccess; }
    IOReturn setWriteCacheState(bool) override { return kIOReturnSuccess; }
    IOReturn doSynchronize(UInt64, UInt64, IOStorageSynchronizeOptions) override;
    IOReturn doUnmap(IOBlockStorageDeviceExtent *extents, UInt32 extentsCount, IOStorageUnmapOptions options = 0) override;
    IOReturn doAsyncReadWrite(IOMemoryDescriptor *buffer, UInt64 block, UInt64 nblks, IOStorageAttributes *attributes,
                              IOStorageCompletion *completion) override;
};

OSDefineMetaClassAndStructors(XnuDisk, IOBlockStorageDevice)

bool XnuDisk::start(IOService *provider)
{
    UInt64 bytes = linux64_disk_size();
    if (bytes < 2 * 4096 || !IOBlockStorageDevice::start(provider))
        return false;
    fLock = IOLockAlloc();
    if (!fLock)
        return false;
    bool bounceAligned = true;
    for (unsigned i = 0; i < kBounceSlots; i++) {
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
    if (linux64_disk_rw(0, fBounce[0], 8, 4096) == 8 && !memcmp(fBounce[0], "EFI PART", 8) &&
        !(linux64_disk_rw(0, fBounce[0], 8, 512) == 8 && !memcmp(fBounce[0], "EFI PART", 8)))
        fBlockSize = 4096;
    fBlocks = bytes / fBlockSize;
    // an internal disk, as the Mac's own: APFS and the system treat the container on it as the boot disk's
    OSDictionary *protocol = OSDictionary::withCapacity(2);
    OSDictionary *device = OSDictionary::withCapacity(3);
    if (protocol && device) {
        OSString *virt = OSString::withCString(kIOPropertyPhysicalInterconnectTypeVirtual);
        OSString *internal = OSString::withCString(kIOPropertyInternalKey);
        OSString *product = OSString::withCString(fProduct);
        OSString *vendor = OSString::withCString(fVendor);
        OSString *medium = OSString::withCString(kIOPropertyMediumTypeSolidStateKey);
        protocol->setObject(kIOPropertyPhysicalInterconnectTypeKey, virt);
        protocol->setObject(kIOPropertyPhysicalInterconnectLocationKey, internal);
        device->setObject(kIOPropertyProductNameKey, product);
        device->setObject(kIOPropertyVendorNameKey, vendor);
        if (medium)
            device->setObject(kIOPropertyMediumTypeKey, medium);
        setProperty(kIOPropertyProtocolCharacteristicsKey, protocol);
        setProperty(kIOPropertyDeviceCharacteristicsKey, device);
        OSSafeReleaseNULL(virt);
        OSSafeReleaseNULL(internal);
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
    self->release();
    thread_terminate(current_thread());
}

void XnuDisk::free()
{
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
    if (!extents || extentsCount == 0)
        return kIOReturnSuccess;
    for (UInt32 i = 0; i < extentsCount; i++) {
        UInt64 start = extents[i].blockStart;
        UInt64 count = extents[i].blockCount;
        if (count == 0)
            continue;
        if (start > fBlocks || count > fBlocks - start)
            return kIOReturnBadArgument;
        linux64_disk_discard(start * fBlockSize, count * fBlockSize);
    }
    return kIOReturnSuccess;
}

IOReturn XnuDisk::doAsyncReadWrite(IOMemoryDescriptor *buffer, UInt64 block, UInt64 nblks, IOStorageAttributes *,
                                   IOStorageCompletion *completion)
{
    if (!buffer || block > fBlocks || nblks > fBlocks - block)
        return kIOReturnBadArgument;
    if (nblks == 0) {
        IOStorage::complete(completion, kIOReturnSuccess, 0);
        return kIOReturnSuccess;
    }
    bool write = buffer->getDirection() == kIODirectionOut;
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
                long moved = linux64_disk_rw_sg(write, ents, nents, chunk, baseOff + done);
                if (moved == -38) {
                    fSgSupported = false;
                    break;
                }
                if (moved == -22)
                    break;
                if (moved != (long)chunk) {
                    IOLog("XnuDisk: sg %s of %llu bytes at block %llu failed (%ld)\n", write ? "write" : "read",
                          (UInt64)chunk, block + done / fBlockSize, moved);
                    status = kIOReturnIOError;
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
                long moved = linux64_disk_rw(write, bounce, piece, baseOff + done);
                if (moved != (long)piece) {
                    IOLog("XnuDisk: %s of %llu bytes at block %llu failed (%ld)\n", write ? "write" : "read", (UInt64)piece,
                          block + done / fBlockSize, moved);
                    status = kIOReturnIOError;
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
    long status = linux64_disk_sync();
    if (status == 0 || status == -38)   // -ENOSYS: an xnu.ko from before the call, which cannot flush (as it was)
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
