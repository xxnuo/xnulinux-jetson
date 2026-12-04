# xnulinux-jetson

NVIDIA Jetson AGX Orin (64GB) & Jetson AGX Thor (128GB) edition of
[AFK-surf/xnulinux](https://github.com/AFK-surf/xnulinux) — running macOS 27 userspace natively on stock arm64
L4T/Tegra Linux by loading XNU as a kernel module (`xnu.ko`) alongside `fki.ko` with no hypervisor between them.

> **Branches & Upstream Sync**
> - **`main`**: Selectively integrates upstream changes. The [Jetson difference list](docs/jetson-upstream-delta.md) records the upstream revision, local adaptations, and deferred changes.
> - **`dev`**: Active development / hardware integration branch (`jetson` legacy integration history).
> - **Upstream contributions**: Split into standalone Draft PRs `#114`–`#134` with hardware benchmarks & review overview
>   in [AFK-surf/xnulinux#135](https://github.com/AFK-surf/xnulinux/issues/135) and detailed bring-up logs in
>   [`docs/jetson-orin-64g-xnulinux-worklog.md`](docs/jetson-orin-64g-xnulinux-worklog.md).

With a stock L4T / Ubuntu arm64 kernel, `insmod xnu.ko` boots a macOS 27 system disk made by Apple's own installer to the
desktop: `loginwindow`, `WindowServer`, Dock, Finder, Safari, Chrome, and GPU-accelerated Vulkan/Metal apps.

| Jetson AGX Orin 64GB | Jetson AGX Thor 128GB |
|---|---|
| ![Jetson AGX Orin macOS 27 Desktop](docs/images/orin-macos-desktop.jpg) | ![Jetson AGX Thor macOS 27 Desktop](docs/images/thor-macos-desktop.jpg) |
| ![Jetson AGX Orin HiDPI Desktop](docs/images/orin-macos-hidpi.jpg) | ![Jetson AGX Thor HiDPI Desktop](docs/images/thor-macos-hidpi.jpg) |
| ![Jetson AGX Orin M2 & GUI Apps](docs/images/orin-macos-m2-apps.jpg) | ![Jetson AGX Thor M2 & GUI Apps](docs/images/thor-macos-m2-apps.jpg) |

![Jetson AGX Orin Safari WebGL](docs/images/orin-safari-webgl.jpg)

![macOS and Linux userspace side by side](docs/images/macos-and-linux.jpg)

*Upstream reference: Terminal in hosted macOS 27.2.1 side by side with SSH into the host Linux.*

## Key Additions in xnulinux-jetson

- **ARMv8.2-A & Tegra Host Bring-Up**:
  - `fki.ko` VHE EL2 opt-in/default (`allow_vhe=1`), Linux 6.8+ TTBR1 L1 window allocation & 2M-aligned contiguous
    range scan, `MPIDR_EL1` `Aff2` multi-cluster CPU slot mapping (`0020`), and non-`CONFIG_KPROBES` kernels via
    `kallsyms_addr` + `VBAR_EL1` exception vectors.
  - Default `armv8.2-a+aes+sha2+pauth` codegen (`kcc.py`, `venus`) plus scalar EL0 trap-and-emulation for
    ARMv8.2-SHA3 (`EOR3`/`BCAX`/`RAX1`/`XAR`), `FJCVTZS`, and `FRINT{32,64}{Z,X}` (`0021`) on Cortex-A78AE.
- **Large Memory (`vm16k=1`, >55 GiB UMA) & Scheme B Sparse Shared Memory**:
  - `vm16k=1` 16 KiB guest page mode paired with 4 KiB host DRM page mappings, 4 GiB pin/message ceiling (`0022`),
    and >55 GiB UMA physmap below `VM_MIN_KERNEL_ADDRESS` (`0023` — tested up to `96–105+ GiB` contiguous on Thor).
  - Opt-in `SPARSE_MEM=1` (`0025`, `0026`): 2 MiB on-demand shared memory chunks (`xnu-memd`), idle chunk
    scavenging, and closed-loop VM balloon reclamation so guest macOS can see `56 GiB` (Orin) / `112 GiB` (Thor)
    without statically pinning all host RAM.
- **Zero-Copy I/O, Network, DRM, Display & NVIDIA UMA Metal**:
  - `XnuDisk` `O_DIRECT` zero-copy scatter-gather (`SG`) + `TRIM/UNMAP` (`0024`) + `doSynchronize` `vfs_fsync`;
    `XnuEthernet` persistent MAC, event-driven 64-frame batch RX, and jumbo MTU 9000.
  - `fki_hostcall` 8-slot mmap SHM pool (`24 MiB` max payload), multi-worker `xnudrmd` with `ppoll` fence waiting,
    Thor coherent UMA `PA_WC -> WB` dmabuf promotion, Venus capset v0 caching, bounded lock-free NVDEC teardown,
    and `metal2vulkan` NVIDIA UMA (`Orin`/`Thor`/`GB10`/`Tegra`) + safe `NoCopy` / `IOSurface` sync.
  - `gpu/xnu-m2v-remote` extended with same-host `AF_UNIX` loopback (`unix:PATH`) and 8 MiB socket buffers alongside
    upstream remote rendering fixes.
- **Hosted Desktop, HiDPI, Audio, Streaming & Ops Tooling**:
  - Zero-copy `/dev/xnu-fb` mmap/poll device + dynamic HiDPI (`FB_WIDTH`/`FB_HEIGHT`/`FB_HIDPI`), `xrandr`-aware
    `FB_HZ` (>1440p defaults to 60 Hz), and `awaitFrame()` anti-livelock + L1-hot row-hash dirty copy in `XnuDisplay`;
    1000 Hz reusable-descriptor `XnuInput`; `xnu-sdl-viewer` + `xnu-evdev-forward.py`; balanced host QoS weights
    (`xnudrmd`/`xnu-display`/`xnu-selkies` vs `xnu-tune-host`), Selkies/NVENC desktop streaming
    (`tools/hosted/xnu-selkies.sh`), CoreAudio UDP bridge (`tools/hosted/xnu-audio/`), clipboard sync
    (`xnu-clip-sync.py`), WebDAV share (`xnu-share.sh`), persistent identity/networking
    (`scripts/vm-net-up.sh`, `scripts/xnu-stack.sh`, `scripts/xnu-tune-host.sh`, `scripts/macos-dev-tune.sh`).

### Jetson Quick Start

```bash
# 1. Start with on-demand 2 MiB sparse memory + balloon, HiDPI, GPU, and persistent identity:
SPARSE_MEM=1 RAM_MB=57344 CPUS=10 GPU=auto FB_WIDTH=2560 FB_HEIGHT=1600 FB_HIDPI=1 \
  XNU_MTU=9000 bash scripts/xnulinux-boot.sh

# 2. Optional daily-driver desktop/streaming stack (SDL2 / Selkies / Audio / Clipboard / WebDAV / Host tuning):
bash scripts/xnu-stack.sh start
# Install systemd service + full stack:
sudo scripts/install-service.sh --with-stack
```

## How it works

```
 macOS processes (launchd, WindowServer, Safari...)    Linux processes (systemd, sshd, xnudrmd...)
 ──────────────────────────────────────────────────    ────────────────────────────────────────────
 XNU (source-built, LINUX64 machine layer, kexts)  │
   ↕ linux64 host calls (xnu-patches/include/linux64_abi.h)
 xnu.ko   (APSL side: loads and runs the kernel collection)
   ↕ FKI, the foreign kernel interface (fki_*)
 fki.ko   (GPL side: CPUs, memory, faults, IPIs, files, network, host calls)
 Linux kernel (stock distro kernel, 4K pages, PAC)
```

- **CPUs**: each hosted CPU is a Linux kernel thread pinned to a Linux CPU. XNU runs on it until it calls the host
  (idle, I/O, a timer); Linux keeps its own exception vectors, and `fki.ko` forwards the faults and user exceptions of
  XNU code to XNU's handlers.
- **Memory**: XNU gets one physically contiguous block from Linux (CMA) and manages it with its own pmap; XNU and Linux
  share the user half of the address space layout (4K pages).
- **Devices**: kexts in `kexts/` give macOS a disk (a file on the Linux side), a display (a framebuffer Linux reads), a
  keyboard and pointer, an Ethernet link (a Linux network interface), a keystore and a GPU bridge.
- **GPU**: Metal in the hosted macOS runs on `gpu/xnu-cpu-metal` (metal2vulkan over Vulkan). Vulkan reaches the Linux
  host's GPU through the DRM bridge (`kexts/XnuDrm` → host call → `gpu/xnu-drm/xnudrmd` → the Linux render node), using
  Mesa's Venus driver; without a supported DRM bridge backend it falls back to Mesa lavapipe on the CPU.

## Status

Working on two arm64 Linux setups:

- **Apple Silicon Mac in an arm64 Linux VM (`krunkit`, 1 to 6 hosted CPUs)**:
  - macOS 27.2.1 boots to the desktop with auto-login in 31–48 s (an Apple Virtualization macOS VM on the same Mac:
    49 s).
  - Apps open and quit, Spotlight and the file system work; a 30-minute stress run (40 rounds of Safari, Notes,
    Calculator, TextEdit, System Settings, Spotlight and a disk walk) finishes with no panic and no crash report.
  - Runs as a systemd service: started at boot, stopped cleanly with the VM, restarted after a hosted-kernel panic, each
    run's log kept in `/var/log/xnulinux/`.
  - The GPU bridge gives hosted apps the host GPU (`Virtio-GPU Venus (Apple M5 Max)`) and is enabled by default
    (`GPU=auto`) when a virtio-gpu render node is present, falling back to CPU rendering (`GPU=off`) otherwise.
- **Bare-metal NVIDIA DGX Spark (Ubuntu 24.04.5 LTS aarch64, Linux `7.0.0-1025-nvidia`)**:
  - Boots to the full macOS desktop (Screen Sharing and SSH working) directly on bare-metal arm64 Linux with `CPUS=4`
    and 8 GiB of RAM reserved for XNU.
  - Renders on the GB10 (`Virtio-GPU Venus (NVIDIA GB10)`, `GPU=auto`) through `xnudrmd`'s virglrenderer backend for a
    render node that is not virtio-gpu (`gpu/xnu-drm/xnudrmd_virgl.c`, virglrenderer 1.2.0: `tools/dgx-spark/README.md`),
    or on the CPU (Mesa lavapipe, `GPU=off`).

Shipping it as a hosted service (what is distributed, what a user installs to run Apple's macOS) is in
[`docs/hosted-service.md`](docs/hosted-service.md).

What is still a stopgap is listed in [`docs/production.md`](docs/production.md). Notably: the OS cryptex is merged into
the system volume, AMFI is patched and SIP relaxed, and memory access is slower than a native VM (4K pages vs 16K).

## Requirements

- An arm64 Linux host with PAC (`FEAT_PAuth`), 4K pages, and at least 16 GB of RAM (8 GB reserved for the hosted
  kernel). Tested on:
  - **NVIDIA DGX Spark** (bare-metal Ubuntu 24.04.5 LTS aarch64, Linux `7.0.0-1025-nvidia`; CPU rendering for now).
  - **Apple Silicon Mac (M1 or later)** running an arm64 Linux VM (`krunkit` for GPU access via virtio-gpu Venus, or
    `tart`).
- A Mac with Xcode to make the system disk and build the GPU parts.
- A macOS 27 installation (an Apple Virtualization VM disk) of your own. **No Apple binaries are in this repository or
  distributed by it**: the kexts Apple ships, the macOS system disk and its trust cache come from your own installation.

## Building and running

1. `scripts/vm-xnu-build.sh` (on the arm64 Linux host, once): sets up the macOS-DroidVM Linux toolchain and builds XNU
   (`xnu-12377.121.6`) natively on arm64.
2. `scripts/vm-xnu-rebuild.sh`: applies `xnu-patches/`, builds the kernel and `kexts/`, and links the kernel collection
   (`/lib/firmware/xnu/kc.bin`) with Apple's kexts from macOS 27.2's kernelcache (`scripts/kclink`), when that is at
   `~/w/dvm/out/kc/kc27.bin`; without it no collection is linked. It comes from Apple's IPSW:
   `python3 scripts/apple-kc/im4p.py URL ~/w/dvm/out/kc/kc27.bin`, the URL in `~/w/dvm/configs/macos-27.2-26B123.json`.
   To link that collection without building anything, `scripts/apple-kc/link.sh`, on the machine that runs `xnu.ko`,
   takes a kit of the built kernel and kexts and macOS 27.2's kernelcache, read from Apple's IPSW
   ([docs/free-kc.md](docs/free-kc.md)).
3. `scripts/mk-macvm-disk.sh` (on the Mac): turns a macOS VM disk made by Apple's installer into the hosted system's disk
   and copies it into the Linux VM.
4. `scripts/vm-install-fki-service.sh` (on the arm64 Linux host, once, then reboot): Linux's `mem=`, and `fki.ko` loaded
   at boot with the carve-out that is the hosted kernel's DRAM (without it the boot stops: `fki: carve-out ... overlaps
   IORESOURCE_SYSTEM_RAM`). Then
   `scripts/xnulinux-boot.sh` (on the arm64 Linux host): builds `fki.ko` and `xnu.ko` against the running kernel, brings
   up the network (and the GPU bridge when there is a render node) and boots the hosted system. Its console is
   `scripts/xnu-console.sh`, its screen `tools/hosted/fb2png.py`, input `tools/hosted/xnu-input.py`. On a bare-metal
   host (such as a DGX Spark), set the carve-out (`mem=`, `carve_base=`, `carve_mb=`) to fit the machine's physical
   memory layout; its GPU needs virglrenderer installed before `xnudrmd` is built (`tools/dgx-spark/README.md`), or
   `GPU=off`.
5. `scripts/install-service.sh` (on the arm64 Linux host): runs it as `xnulinux.service`, configured in
   `/etc/xnulinux.conf` (CPUs, memory, disk, GPU). On the Mac, `scripts/install-krun-agent.sh` keeps the VM itself
   running.
6. GPU (optional, on the Mac): `gpu/venus/build-darwin.sh` builds the hosted Vulkan driver, `gpu/xnu-cpu-metal/` the
   Metal plugin (see its README).
7. Local display/input and audio (optional): `make -C tools/hosted` builds `xnu-sdl-viewer` (60 Hz SDL2 zero-copy
   `/dev/xnu-fb` / `fb_dump` viewer + HID forwarder; `tools/hosted/xnu-evdev-forward.py` forwards physical
   `/dev/input/event*` devices) and `xnu-stream-server` (for `tools/hosted/xnu-selkies.sh`). For audio,
   `tools/hosted/xnu-audio/build-darwin.sh` (on the Mac) builds `XnuAudio.driver`, `enable-audio.sh` installs it in the
   guest, and `tools/hosted/xnu-audio/xnu-audio-recv.py` plays the UDP PCM stream via `pw-play`/`aplay`.

## Repository layout and licenses

The Linux side and the XNU side are kept apart by license and meet only at FKI. Every source file carries an
`SPDX-License-Identifier`; the license texts are in [`LICENSES/`](LICENSES).

| Path | License | What |
|---|---|---|
| `fki-ko/`, `linux/` | GPL-2.0-only | FKI: the out-of-tree module for stock kernels, and the same as an in-tree driver |
| `xnu-ko/` | APSL-2.0 | `xnu.ko`: loads XNU's kernel collection and runs it; calls Linux only through `fki_*` |
| `xnu-patches/` | APSL-2.0 | The LINUX64 machine layer and the other changes to XNU's sources, and their shared headers |
| `kexts/` | APSL-2.0 | The hosted system's kexts (CPU, disk, keystore, Metal accelerator, DRM bridge) |
| `kexts/XnuDisplay/`, `kexts/XnuEthernet/`, `kexts/XnuInput/` | BSD-2-Clause-Patent | Derived from [macOS-DroidVM](https://github.com/Droid-VM/macOS-DroidVM)'s kexts |
| `gpu/xnu-cpu-metal/` | GPL-2.0-or-later | The Metal plugin over metal2vulkan (GPL-2.0-or-later); `XnuCpuMetalShim.h` is BSD-2-Clause-Patent (from [AdrenoMetal](https://github.com/UniXNU/AdrenoMetal)) |
| `gpu/xnu-m2v-remote/` | GPL-2.0-or-later | The Metal plugin's renderer on another machine: the bridge's interface over a network (optional, `GPU=remote`) |
| `gpu/xnu-drm/` | GPL-2.0-only, MIT | `xnudrmd` (the Linux end of the DRM bridge) is GPL; the protocol header and `darwin/` (built into Mesa) are MIT |
| `gpu/venus/` | GPL-2.0-only; patches MIT | Build scripts and tests; the patches to Mesa and virglrenderer are under their upstream license (MIT) |
| `gpu/xnu-cpu-metal/patches/` | upstream's | Patches to Mesa (MIT) and metal2vulkan (GPL-2.0-or-later) |
| `scripts/`, `tools/`, `tests/`, `docs/` | GPL-2.0-only | Build, disk, boot, debugging and test tools; documentation |

`xnu.ko` is on the XNU side of the line: it runs XNU's code in its own address space, so it is APSL-2.0 like XNU, and
Linux reports it as a non-GPL module (`MODULE_LICENSE("Proprietary")`, which taints the kernel as ZFS does). It must not
include Linux headers beyond the module ABI, call Linux functions other than `fki_*`, or carry Linux code. Upstream code
(XNU, macOS-DroidVM's toolchain, Mesa, metal2vulkan, the Vulkan loader, LLVM) is fetched at pinned revisions and patched at
build time; it is never committed.

## Acknowledgements

- [macOS-DroidVM](https://github.com/Droid-VM/macOS-DroidVM) and [UniXNU](https://github.com/UniXNU): the 4K-page XNU
  base, the Linux-hosted XNU toolchain, and the display, Ethernet and input kexts these are derived from.
- [metal2vulkan](https://github.com/steelbrain/metal2vulkan), [Mesa](https://mesa3d.org) (Venus, lavapipe),
  [virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer) and [krunkit](https://github.com/containers/krunkit).
- Apple's open-source XNU.

macOS, Metal and XNU are trademarks of Apple Inc. This project is not affiliated with or endorsed by Apple.

Copyright © 2026 Heyang Zhou and contributors.
