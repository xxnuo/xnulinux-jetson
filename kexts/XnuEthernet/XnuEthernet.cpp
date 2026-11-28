// SPDX-License-Identifier: BSD-2-Clause-Patent
// XnuEthernet: en0 of the hosted macOS, an IOEthernetController whose frames go through the host. It follows DroidVMEthernet of
// Droid-VM/macOS-DroidVM (overlay/kext/DroidVMEthernet.cpp, BSD-2-Clause-Patent) without its virtio-net: the transport is the
// hosted kernel's (bsd/kern/linux64_host.c, LINUX64_CALL_NET_SEND/RECV to the Linux netdev xnu0, where Linux routes, NATs and answers DHCP).
//
// Why a driver and not only the kernel's own ifnet: IOTimeSyncClockManager takes the TimeSync clock identifier from a built-in
// IOEthernetInterface's MAC, once, at its start; without one it never registers, clocksyncd waits for it and WindowServer
// (QuartzCore's TimeSync clock) waits on clocksyncd. The collection gates IOTimeSyncRootService on the resource published here.
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOLocks.h>
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-anon-enum-enum-conversion"   // the family's headers mix anonymous enums
#define __PRIVATE_SPI__   // the shipped family uses IONetworkController's reserved slots 2-5 (outputStart ... networkInterfaceNotification)
#include <IOKit/network/IOEthernetController.h>
#include <IOKit/network/IOEthernetInterface.h>
#include <IOKit/network/IONetworkMedium.h>
#include <IOKit/network/IOOutputQueue.h>   // kIOReturnOutputSuccess, kIOReturnOutputDropped
#pragma clang diagnostic pop
#include <kern/thread.h>
#include <net/ethernet.h>

// bsd/kern/linux64_host.c (the xnulinux kernel patch): frames to/from the host and event-driven RX wakeup.
extern "C" long linux64_net_send(const void *frame, unsigned long length);
extern "C" long linux64_net_recv(void *buffer, unsigned long size);
extern "C" long linux64_net_recv_batch(void *buffer, unsigned long size);
extern "C" unsigned int linux64_net_pending(void);
extern "C" void linux64_net_wake(void);
extern "C" void linux64_net_wait(uint32_t timeout_ms);

namespace {
constexpr unsigned frameBytes = 9018;       // jumbo frame up to 9000 MTU + 14-byte header + 4-byte FCS/VLAN headroom
constexpr unsigned frameBufBytes = frameBytes + 64;
constexpr unsigned rxBatchBufBytes = 65536; // 64 KiB RX batch buffer (~42 1500B frames or ~7 jumbo frames per upcall)
constexpr unsigned rxBatchMax = 512;
constexpr unsigned burstPollUs = 5, burstPollRounds = 40;    // 200 us zero-upcall active RX micro-poll burst
constexpr unsigned microPollUs = 20, microPollRounds = 15;   // +300 us zero-upcall tail micro-poll
constexpr unsigned fastPollMs = 2, idlePollMs = 50, fastPollTicks = 250;   // event-woken sleep; 50 ms idle safety fallback
constexpr UInt64 linkSpeed = 1000 * 1000000ULL;
}

class XnuEthernet : public IOEthernetController {
    OSDeclareDefaultStructors(XnuEthernet)

    IOEthernetInterface *fInterface = nullptr;
    IONetworkStats *fStats = nullptr;   // the interface's counts of packets and errors sent: the driver keeps them (netstat's Opkts, Oerrs)
    IOEthernetAddress fAddress = {{0x02, 0x58, 0x4e, 0x55, 0x00, 0x01}};   // locally administered, "XNU" (the kernel's en0 had it)
    IOLock *fTxLock = nullptr;
    uint8_t *fTx = nullptr, *fRx = nullptr, *fRxBatch = nullptr;
    volatile bool fEnabled = false, fActive = false;
    bool fBatchSupported = true;
    UInt64 fRxPackets = 0, fTxPackets = 0, fRxDrops = 0, fTxDrops = 0;

    void deliverFrame(const uint8_t *data, unsigned length);
    unsigned pollReceive();
    static void pollThread(void *self, wait_result_t);

public:
    bool start(IOService *provider) override;
    void stop(IOService *provider) override;
    void free() override;
    IOReturn getHardwareAddress(IOEthernetAddress *address) override;
    IOReturn getMaxPacketSize(UInt32 *maxSize) const override;
    IOReturn setMaxPacketSize(UInt32 maxSize) override;
    IOReturn enable(IONetworkInterface *interface) override;
    IOReturn disable(IONetworkInterface *interface) override;
    // IOBSD is up (our IOResourceMatch); the family's wait for it from start() needs IOResources matched, which it is not while
    // IOResources' own matching starts us (DroidVMEthernet)
    UInt32 getFeatures() const override { return kIONetworkFeatureNoBSDWait; }
    UInt32 outputPacket(mbuf_t packet, void *param) override;
    IOReturn setPromiscuousMode(bool active) override { return kIOReturnSuccess; }
    IOReturn setMulticastMode(bool active) override { return kIOReturnSuccess; }
    IOReturn setMulticastList(IOEthernetAddress *addresses, UInt32 count) override { return kIOReturnSuccess; }
};

OSDefineMetaClassAndStructors(XnuEthernet, IOEthernetController)

bool XnuEthernet::start(IOService *provider)
{
    if (!IOEthernetController::start(provider))
        return false;
    fTxLock = IOLockAlloc();
    fTx = static_cast<uint8_t *>(IOMallocData(frameBufBytes));
    fRx = static_cast<uint8_t *>(IOMallocData(frameBufBytes));
    fRxBatch = static_cast<uint8_t *>(IOMallocData(rxBatchBufBytes));
    if (!fTxLock || !fTx || !fRx || !fRxBatch)
        return false;
    OSDictionary *media = OSDictionary::withCapacity(1);
    IONetworkMedium *medium = IONetworkMedium::medium(IOMediumType(kIOMediumEthernetAuto) | IOMediumType(kIOMediumOptionFullDuplex), linkSpeed);
    if (!media || !medium || !IONetworkMedium::addMedium(media, medium) || !publishMediumDictionary(media)) {
        OSSafeReleaseNULL(media);
        OSSafeReleaseNULL(medium);
        IOLog("XnuEthernet: cannot publish the medium\n");
        return false;
    }
    media->release();
    setSelectedMedium(medium);
    setLinkStatus(kIONetworkLinkValid | kIONetworkLinkActive, medium, linkSpeed);
    medium->release();
    if (IORegistryEntry *chosen = IORegistryEntry::fromPath("/chosen", gIODTPlane)) {
        OSObject *prop = chosen->copyProperty("en0-mac-address");
        OSData *macData = OSDynamicCast(OSData, prop);
        if (macData && macData->getLength() == kIOEthernetAddressSize) {
            uint8_t b[kIOEthernetAddressSize];
            memcpy(b, macData->getBytesNoCopy(), kIOEthernetAddressSize);
            if ((b[0] & 1) == 0 && (b[0] | b[1] | b[2] | b[3] | b[4] | b[5]) != 0)
                memcpy(fAddress.bytes, b, kIOEthernetAddressSize);
        }
        OSSafeReleaseNULL(prop);
        chosen->release();
    }
    if (!attachInterface(reinterpret_cast<IONetworkInterface **>(&fInterface), false)) {
        IOLog("XnuEthernet: cannot attach the interface\n");
        return false;
    }
    if (IONetworkData *data = fInterface->getNetworkData(kIONetworkStatsKey))
        fStats = static_cast<IONetworkStats *>(const_cast<void *>(data->getBuffer()));
    // IOTimeSyncClockManager takes the clock identifier from the built-in interfaces only and looks once, at its start
    fInterface->setProperty(kIOBuiltin, true);
    fInterface->registerService(kIOServiceSynchronous);
    publishResource("XnuEthernet");
    thread_t thread;
    if (kernel_thread_start(pollThread, this, &thread) == KERN_SUCCESS)
        thread_deallocate(thread);
    const uint8_t *m = fAddress.bytes;
    IOLog("XnuEthernet: en0 through the host's xnu0, MAC %02x:%02x:%02x:%02x:%02x:%02x\n", m[0], m[1], m[2], m[3], m[4], m[5]);
    return true;
}

void XnuEthernet::stop(IOService *provider)
{
    if (fInterface) {
        detachInterface(fInterface);
        OSSafeReleaseNULL(fInterface);
    }
    IOEthernetController::stop(provider);
}

void XnuEthernet::free()
{
    if (fTx) {
        IOFreeData(fTx, frameBufBytes);
        fTx = nullptr;
    }
    if (fRx) {
        IOFreeData(fRx, frameBufBytes);
        fRx = nullptr;
    }
    if (fRxBatch) {
        IOFreeData(fRxBatch, rxBatchBufBytes);
        fRxBatch = nullptr;
    }
    if (fTxLock)
        IOLockFree(fTxLock);
    fTxLock = nullptr;
    IOEthernetController::free();
}

IOReturn XnuEthernet::getHardwareAddress(IOEthernetAddress *address)
{
    *address = fAddress;
    return kIOReturnSuccess;
}

IOReturn XnuEthernet::getMaxPacketSize(UInt32 *maxSize) const
{
    if (!maxSize)
        return kIOReturnBadArgument;
    *maxSize = frameBytes;
    return kIOReturnSuccess;
}

IOReturn XnuEthernet::setMaxPacketSize(UInt32 maxSize)
{
    if (maxSize < kIOEthernetMinPacketSize || maxSize > frameBytes)
        return kIOReturnBadArgument;
    return kIOReturnSuccess;
}

IOReturn XnuEthernet::enable(IONetworkInterface *interface)
{
    fEnabled = true;
    return kIOReturnSuccess;
}

IOReturn XnuEthernet::disable(IONetworkInterface *interface)
{
    fEnabled = false;
    return kIOReturnSuccess;
}

// No output queue: the interface calls in from the stack's threads, so the one transmit buffer is taken under a lock.
// The return value goes to the stack as if_output's errno (IONetworkInterface::if_output): a frame dropped here is lost like one
// dropped on the wire, 0; an output queue's kIOReturnOutputDropped (1) would be EPERM to the sender.
UInt32 XnuEthernet::outputPacket(mbuf_t packet, void *param)
{
    size_t length = mbuf_pkthdr_len(packet);
    if (!fEnabled || length < ETHER_HDR_LEN || length > frameBytes) {
        ++fTxDrops;
        freePacket(packet);
        return kIOReturnOutputSuccess;
    }
    long sent = 0;
    if (mbuf_next(packet) == nullptr && mbuf_len(packet) >= length) {
        sent = linux64_net_send(mbuf_data(packet), length);
    } else {
        IOLockLock(fTxLock);
        sent = mbuf_copydata(packet, 0, length, fTx) == 0 ? linux64_net_send(fTx, length) : 0;
        IOLockUnlock(fTxLock);
    }
    if (fStats)   // with no output queue the interface takes the output counts from here (IONetworkInterface::if_output)
        __atomic_fetch_add(sent > 0 ? &fStats->outputPackets : &fStats->outputErrors, 1u, __ATOMIC_RELAXED);
    freePacket(packet);
    if (sent <= 0) {
        ++fTxDrops;
        return kIOReturnOutputSuccess;
    }
    ++fTxPackets;
    fActive = true;
    linux64_net_wake();
    return kIOReturnOutputSuccess;
}

void XnuEthernet::deliverFrame(const uint8_t *data, unsigned length)
{
    mbuf_t packet = nullptr;
    int copied = -1;
    if (fEnabled && fInterface && length >= ETHER_HDR_LEN && length <= frameBytes &&
        (packet = allocatePacket(static_cast<UInt32>(length))) &&
        (copied = mbuf_copyback(packet, 0, static_cast<size_t>(length), data, MBUF_DONTWAIT)) == 0) {
        fInterface->inputPacket(packet, static_cast<UInt32>(length));
        ++fRxPackets;
    } else {
        if (packet)
            freePacket(packet);
        if (++fRxDrops <= 3 && fEnabled)   // frames before the interface is enabled (boot) are dropped as expected
            IOLog("XnuEthernet: frame of %u bytes dropped (packet %p, copyback %d)\n", length, packet, copied);
    }
    fActive = true;
}

// Takes every frame the host has queued and hands it to the interface. One thread only, so the interface's inputPacket calls are
// serialized as the family requires. The host's xnu0 delivers only what Linux routes to this guest: no filter here.
unsigned XnuEthernet::pollReceive()
{
    unsigned count = 0;
    if (fBatchSupported) {
        if (!linux64_net_pending())
            return 0;
        while (count < rxBatchMax) {
            long bytes = linux64_net_recv_batch(fRxBatch, rxBatchBufBytes);
            if (bytes == -38) {
                fBatchSupported = false;
                break;
            }
            if (bytes <= 0)
                return count;
            size_t pos = 0;
            while (pos + 4 <= static_cast<size_t>(bytes)) {
                uint32_t flen = 0;
                memcpy(&flen, fRxBatch + pos, sizeof(flen));
                size_t step = 4 + ((static_cast<size_t>(flen) + 3u) & ~3u);
                if (flen < ETHER_HDR_LEN || pos + step > static_cast<size_t>(bytes))
                    break;
                deliverFrame(fRxBatch + pos + 4, flen);
                ++count;
                pos += step;
            }
            if (!linux64_net_pending())
                return count;
        }
        if (fBatchSupported)
            return count;
    }
    for (; count < rxBatchMax; count++) {
        long length = linux64_net_recv(fRx, frameBufBytes);
        if (length < ETHER_HDR_LEN)
            break;
        deliverFrame(fRx, static_cast<unsigned>(length));
    }
    return count;
}

// Event-driven RX thread: zero-upcall micro-poll on active bursts, then race-free linux64_net_wait() woken on TX or host RX.
void XnuEthernet::pollThread(void *self, wait_result_t)
{
    XnuEthernet *ethernet = static_cast<XnuEthernet *>(self);
    unsigned quiet = fastPollTicks;
    unsigned micro = burstPollRounds + microPollRounds;
    for (;;) {
        unsigned rx = ethernet->pollReceive();
        if (rx > 0 || ethernet->fActive) {
            ethernet->fActive = false;
            quiet = 0;
            micro = 0;
            if (rx >= rxBatchMax)
                continue;
        }
        if (micro < burstPollRounds) {
            ++micro;
            IODelay(burstPollUs);
            continue;
        }
        if (micro < burstPollRounds + microPollRounds) {
            ++micro;
            IODelay(microPollUs);
            continue;
        }
        if (quiet < fastPollTicks)
            ++quiet;
        unsigned sleepMs = quiet < fastPollTicks ? fastPollMs : idlePollMs;
        if (ethernet->fBatchSupported)
            linux64_net_wait(sleepMs);
        else
            IOSleep(sleepMs);
    }
}

// Module start/stop for the collection's kext entry; the driver starts through IOKit matching.
#include <mach/kmod.h>
extern "C" {
kern_return_t native_kext_start(kmod_info_t *, void *) { return KERN_SUCCESS; }
kern_return_t native_kext_stop(kmod_info_t *, void *) { return KERN_SUCCESS; }
}
