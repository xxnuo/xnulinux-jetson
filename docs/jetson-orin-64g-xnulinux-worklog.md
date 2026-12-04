# Jetson AGX Orin 64G 上的 xnulinux 工作记录

截至 2026-11-27，Jetson 已恢复 SSH，运行适配过的 Linux。PureDarwin 上机到达 FKI 为 XNU 建立启动映射的阶段，尚未执行 XNU。完整 macOS 镜像已在 M4 制备和校验，Jetson 尚待接收完整镜像。以下按实际工作顺序记录。

## 1. 换板、恢复与重刷

最初在 `ssh gpu` 对应的 Orin 上准备自定义内核和运行环境，随后获准上机并选择 `xnulinux-orin` 为默认项。用户观察到启动输出较慢，接入本机 USB-C debug console。换板后沿用旧 SSD，系统进入 recovery。串口显示系统枚举到 `/dev/nvme0n1`，但启动脚本找不到预期的 `/dev/nvme?n1p1`，随后按原 PARTUUID 查找 rootfs 也失败。后续启动记录出现 kernel panic，用户关机后重刷完整系统，SSH 恢复。旧板启动耗时和 panic 的具体原因未独立确认。

本地原始记录位于 `.tmp/orin-new-board-probe.log`、`.tmp/orin-recovery-console.log`、`.tmp/orin-newboot.log`、`.tmp/orin-poweroff.log`。重刷后以下工作均以新板系统为基线。

## 2. 在重刷后的 Jetson 重建宿主内核和环境

- Jetson 工作目录为 `~/projects/xnulinux-orin-r39.2.1`。NVIDIA L4T 为 R39.2.1，内核源码位于 `source/kernel/kernel-noble`，NVIDIA 外置模块源码包括 `nvidia-oot`、`nvgpu`、`nvdisplay` 等。Ubuntu 配套源码位于 `source/ubuntu/`，包括 `initramfs-tools 0.142ubuntu25.8` 和 `lvm2 2.03.16-3ubuntu3.2`。
- 本项目提交 `94b7649` 适配 Linux 6.8 的 PFN 和 arm64 NEON 接口。构建产物在 Jetson 的 `artifacts/`，包括 `Image`、`config`、`initrd`、模块树、`fki.ko`、`xnu.ko` 和校验清单。宿主与模块使用相同的 `6.8.12-1021-tegra-xnulinux` release。
- 暂存脚本 `.tmp/orin-r39-stage.sh` 记录了模块签名、NVIDIA 外置模块和 Realtek `r8125`、`rtw89` 的构建方式。它按原 initrd 的模块清单加入新内核对应模块及依赖，保留原启动环境，并检查 LVM 工具、模块数量和 vermagic。宿主根文件系统使用 `/dev/mapper/ssd_vg-ssd_lv`。
- 上机日志为本地 `.tmp/orin-r39-test.console`。归档时实机 `lsmod` 可见 `rtw89_8852be`、`rtw89_pci`、`tegra_camera`、`nvhost_nvcsi`、`tegra_capture_isp` 等。无线关联、传输和具体相机传感器的出帧情况仍待功能测试。
- Jetson 的 `logs/` 保留 `kernel-build.log`、`ubuntu-source.log`、`nvidia-build.log`、`nvidia-stage.log`、`r8125.log`、`rtw89.log`、`initrd-final-index` 和 `pack.log`。

## 3. M4 上制备完整 macOS 资源

使用 `ssh tm` 对应的 M4 Mac、Tart 2.42.0 和 Xcode 27.2，在 `~/projects/xnulinux-resources/` 准备 macOS 27.2.1（26B131）。构建 `XnuCpuMetal.bundle`，包含 arm64 和 arm64e，使用 metal2vulkan、Vulkan loader 及 Mesa lavapipe（LLVM 22.1.8）。M4 本机两种架构的 `MTLDevice` 向量加法均返回 `N=1024`、`completedHandler=1`、`bad=0`，设备名为 `llvmpipe (LLVM 22.1.8, 128 bits)`。原始输出位于本地 `.tmp/metal-final-check.log`。这项测试覆盖软件 Metal 路径，Jetson 客体内的 Metal 仍待验证。

首次运行 `/bin/bash ./prepare-orin-disk.sh` 时，`hdiutil attach` 返回“权限被拒绝”。组件就绪后用户重新运行，脚本完成并输出 `Prepared .../hosted-disk/mac.img`。此次输出中的 `hdiutil` 弃用提示未中断处理。镜像内已检查以下内容：

- System、Data、Preboot 卷，以及 OS Cryptex（约 2.5G）、App Cryptex（约 40M）。OS Cryptex 合并后的系统卷包含 `usr/lib/libLaunchServicesSupport.dylib`。
- `ROOT_UUID=64E13137-B8FA-45D7-98B7-A5CBE5F88651`，`BOOT_UUID=FC50F94F-5F12-455A-B393-74F5964C22F7`。
- 自动登录用户 `xnu`（UID 501）、模板 home、`xnulinux.shell` 控制台任务及关闭屏保等配置。脚本报告禁用 11 个服务。
- 从 Preboot 提取的 v2 trust cache 含 18,480 项、443,544 字节。镜像内 Metal bundle 曾与构建目录逐文件比对。

M4 的手动拷贝目录为 `~/projects/xnulinux-resources/manual-transfer/`，包含以下三个制品、`SHA256SUMS` 和 `README.txt`。制备时 `mac.img` 与 `hosted-disk/mac.img` 做过完整 SHA-256 比对。归档时再次读取目录和校验清单，镜像逻辑大小为 50,000,000,000 字节（约 46.6 GiB）。

| 制品 | SHA-256 |
| --- | --- |
| `mac.img` | `bb505fae45a20f33580d73af774c4058f1c6ff017930d0c8cb66829f56c5d062` |
| `mac.conf` | `bcb4c08ab6349407f49da52fd7fb81be844ffc1895091a36a072df3f033b2c8e` |
| `trustcache-mac.bin` | `4541afe40d0dfce3aefd77517e9f37d90d431a8040a6d98db7ab5c5655c71f8b` |

## 4. Jetson 上准备两套客体资源

Apple 路径使用 `guest-inputs/kernelcache.release.vma2`（SHA-256 `d38b044b59e856754e573885d592979c26ec016a8406bf1dc344cf146dc82625`）、`mac.conf`、`trustcache-mac.bin`。已构建和部署 `/lib/firmware/xnu/{kc.bin,kernel.macho,trustcache-mac.bin}`。链接检查覆盖 `XnuCpuMetalAccelerator`、`XnuDisplay`、`XnuEthernet`、`XnuHIDDevice` 等，vtable 检查报告 0 个问题槽位。构建日志在 Jetson 的 `logs/xnu-kc-build.log`。

按用户要求先验证 PureDarwin。单独构建的 `kc-free.bin` 包含 corecrypto、AMFI、pthread、IOStorageFamily、HFSEncodings、hfs、XnuCPU、XnuDisk 和 XnuDrm。归档时在 Jetson 实读两个内核集合的 SHA-256：

| `/lib/firmware/xnu/` 下的文件 | SHA-256 |
| --- | --- |
| `kc.bin`（Apple 配置） | `96a1d0d8e6e4ef64760b424884984ec8f28a55b644c3d45eb8866ea9a885e361` |
| `kc-free.bin`（PureDarwin 配置） | `e8b5830e3879604a651162a50dbf39dbebfa0ba827925a525957ea6e6e1817ed` |

PureDarwin 用户态在 Jetson ARM 上构建时，`installhdrs` 出现 segmentation fault，改在本地 x86 Docker/Nix 环境构建 minimal root。从构建镜像的 ext4 根分区复制至独立的 1 GiB HFS+ 测试盘，核对 `bin/zsh`、`sbin/launchd`、`usr/lib/dyld`，卸载后通过 HFS+ fsck。Jetson 使用工作目录下的 `.tmp/pd/pd.img` 和 `.tmp/pd/pd.conf`，测试分区 GUID 为 `0D6556AA-0E0D-4ADD-AD76-0F215B19F1B7`。本地制盘脚本为 `.tmp/pd-fill.sh`，构建记录在 `.tmp/pd-local/`。

## 5. PureDarwin 上机结果与故障边界

测试使用临时宿主 init 和串口。宿主 CPU 从 EL2 启动，常规启动曾报告 KVM VHE；临时启动试过 `kvm-arm.mode=nvhe`、`cpuidle.off=1` 和 `mem=32G`。`.tmp/pd-boot2.console` 记录 CMA 预留 4096 MiB 失败。保存了详细 FKI 输出的另一次启动同样带 `mem=32G`，FKI 明确记录从宿主管理范围外取得 4096 MiB。不能据此认定 CMA 预留成功。

宿主进入临时 init，加载 FKI，并执行到 `xnu.ko` 的初始化路径。FKI 识别 1 GiB 块设备和客体内核映像，从 `.tmp/pd-orin-kernel.log` 摘录如下：

```text
fki: 4096 MiB at 0xa00000000 for the foreign kernel's DRAM (outside the host's memory)
fki: xnu: block disk bytes 0x0000000040000000
fki: xnu: contiguous DRAM at phys 0x0000000a00000000
fki: xnu: contiguous DRAM size 0x0000000084c00000
fki: xnu: bootstrap window base 0xfffffff007000000
fki: xnu: bootstrap window bytes 0x0000000039000000
fki: xnu: no L1 table for the top window
```

宿主测试退出码为 1，`insmod xnu.ko` 向用户态报告 `Unknown symbol in module`。同次内核日志已经输出客体窗口参数，并定位到 L1 查找失败。Linux 配置为 4 KiB 页、48 位 VA、4 级页表。`xnu-ko/xnu_main.c` 调用 `fki_window_l1(XNU_WINDOW_BASE, ...)`，`fki-ko/fki_arm64.c` 从 `TTBR1_EL1` 取页表基址，按 `(va >> 39) & 511` 读顶级表项。需在相同启动模式下核实实际页表根及该表项，再决定如何适配。现有记录只确定了失败位置。

本地串口原始记录为 `.tmp/pd-boot1.console`、`.tmp/pd-boot2.console`、`.tmp/pd-boot3.console`。Jetson 完整内核日志为 `~/projects/xnulinux-orin-r39.2.1/logs/pd-metal-ff10e7d2-3f21-47d1-b2c4-8d6419bedf7b.kernel`，同前缀还有 `.host`、`.first.insmod`、`.first.input` 和 `.iomem`。本次测试使用独立 PureDarwin 盘，未执行到 XNU、`launchd` 或 shell，也未读取完整 `mac.img`。

## 6. 回退状态与下次测试起点

测试后恢复原有 Apple 资源配置，保留 `kc-free.bin` 供复测。归档时经 SSH 实机复查，默认项为 `DEFAULT lzc-orin-runtime`，运行内核为 `6.8.12-1021-tegra-xnulinux`，`/factory` 为只读，`/sys/module/fki`、`/sys/module/xnu` 及临时脚本 `/usr/local/sbin/xnulinux-pd-test-init` 均不存在。此时运行的是 Jetson Linux。

1. 核实并适配 FKI 窗口页表查找，重建与当前宿主匹配的模块，保留现有 Linux 回退项。复用 `pd.img`、`pd.conf` 和 `kc-free.bin`。
2. PureDarwin 验收顺序为 XNU 启动、`launchd` 启动、进入 `zsh`、控制台输入输出、HFS+ 写文件、二次启动读回、停止客体、卸载模块并确认宿主 SSH 恢复。以上均待实测。
3. PureDarwin 通过后再切回 Apple 测试。大文件只需从 M4 的 `manual-transfer/mac.img` 手动复制到 Jetson 的 `~/projects/xnulinux-orin-r39.2.1/guest-inputs/mac.img`。归档时目标目录只有 237,125,632 字节的 `mac.img.incomplete`，完整镜像尚未就位。
4. 拷贝完成后，在 Jetson 的 `guest-inputs/` 运行 `sha256sum -c SHA256SUMS`，确认镜像、配置和 trust cache 三项均为 `OK` 后再启动。Apple 客体启动与客体内图形、网络、Metal 仍待验证。

---

*(以上第 1–6 节为 2026-11-27 阶段基线记录；以下第 7–12 节记录 2026-11-27 晚至 2026-11-28 完成的 PureDarwin 多簇/原厂内核突破、Jetson Orin 与 Jetson Thor 完整 macOS 27.2.1 启动、GPU/UMA/I/O 性能优化、本地大模型推理与全外设验证。)*

## 7. PureDarwin 多簇适配与双机免重编译原厂内核突破

### 7.1 Linux 6.8 `TTBR1 L0[511]` 空窗口与多簇 `MPIDR Aff2` 突破（Orin 10 核 + 40 GiB）
- **`0d8f6d8`（空 `L0[511]` 页表分配与卸载）**：Linux 6.8 arm64 48 位 VA 下 `TTBR1 L0[511]` 默认为空，在 `fki_arm64.c` 中新增 `fki_window_l1` 按需分配并安装 4 KiB L1 页、退出时由 `fki_window_release()` 释放；同时修正 `alloc_contig_pages` 回退路径的 2 MiB 对齐，以及 `fki_net_xmit()` 通过 `fki_cpu_map(0)` 唤醒主核。
- **`fbdb843`（Orin 工具链与启动脚本适配）**：`scripts/free-kc/kcc.py` 默认 `-march` 由 `armv8.5a+crypto` 改为 `armv8.2-a+aes+sha2+pauth`（消除 `com.apple.kec.corecrypto` 在 Cortex-A78AE 上生成的 `eor3.16b` `esr=0x02000000` 陷阱）；`scripts/xnulinux-boot.sh` 支持自动模块签名与裸机 `CARVE_*`/`CPU_LIST`/`NET` 参数；`scripts/xnu-console.sh` 支持 `journalctl` 原生日志模式。
- **`d5821ac` + `1e96161`（ABI v6, `0016-linux64-mpidr-aff2.patch`）**：Jetson Orin 采用 3x4 cluster（`Aff2=0,1,2`），原先 8 位 `LINUX64_CPU_SLOT` 忽略 `Aff2` 导致最多只能点亮 4 核。将 `LINUX64_CPU_SLOTS` 扩至 4096（编码 12 位 `Aff2:Aff1:Aff0`）并同步拓宽 `k27/segaddrs.sh` `__DATA` 段后，Orin 在 1/4/8/10 核跨 3 cluster 全部跑通 PureDarwin（10x `yes` 负载无迁移异常）。

### 7.2 免重编译原厂 `6.8.12-1021-tegra` 支持与 Thor / Orin 高内存验证
- **`86e51ec` + `5b80941`（无 `CONFIG_KPROBES` 原厂内核适配）**：Orin 与 Thor 原厂 `6.8.12-1021-tegra` 内核均未启用 `CONFIG_KPROBES=y`（`sig_enforce=N`、`CONFIG_CONTIG_ALLOC=y`、`CONFIG_ARM64_PTR_AUTH=y`、`CONFIG_KALLSYMS_ALL=y`）。通过 `fki.ko` `kallsyms_addr` 参数、`xnu.ko` 世界切换时将 `VBAR_EL1` 换入 2 KiB 对齐且含 `bti c`/`bti jc` 着陆点的 `xnu_el1_vectors`，以及 `/usr/src/linux-headers-$(uname -r)*` 自动探测，彻底免除重编译宿主内核。
- **`851fb53`（`fki_contig_alloc_scan()` 动态高内存分配）**：使用 `walk_iomem_res_desc` + `alloc_contig_range()` 以 `max(pageblock_nr_pages, 2 MiB)` 粒度扫描全物理内存，使 Orin 无需启动参数 `mem=` 即可动态分配最高 **40 GiB（`RAM_MB=40960`）** 连续内存启动 PureDarwin（`arm_init -> zsh` 耗时 `654 ms`），卸载 `xnu`/`fki` 后内存完整归还 Linux。
- **Orin 旧定制内核启动项清理**：实机从 `/boot/extlinux/extlinux.conf` 移除测试期 `LABEL xnulinux-orin` 与 `/boot/xnulinux-r39/`（保留 `artifacts/backup-extlinux/extlinux.conf.pre-clean`），维持原厂默认 `DEFAULT lzc-orin-runtime`（`6.8.12-1021-tegra`）。
- **Thor（`ssh thor1-2`, 14x Neoverse-V3AE `0xd83`, `1 GHz` timer, 128 GiB）原厂内核验证**：停掉占位 AI 服务前于 512 MiB CMA 内验证 1/8/12 核 PureDarwin（`229.97 ms` 到 `zsh`，`sleep 2` 实测 `2.486 s` 验证 `1 GHz` 时钟换算）；停服务并干净重启消除 17 天 `PageSlab` 碎片后解出 **`107.631 GiB`（`110,214 MiB`）** 连续区间。

## 8. Jetson Orin macOS 27.2.1（`26B131`）完整点亮与 Ampere Venus GPU 接入

- **本地镜像就绪与保护**：从本地 `manual-transfer/` 校验 `SHA256SUMS`（`mac.img`、`mac.conf`、`trustcache-mac.bin` 三项全 `OK`）并拷贝至 `gpu:~/projects/xnulinux-orin-r39.2.1/guest-inputs/`，全部实验仅在稀疏副本 `mac-work.img` 上执行，黄金 `mac.img` 保持只读未改。
- **EL0 `FEAT_SHA3`/`FJCVTZS`/`FRINTTS` 标量模拟（`c5716db`、`4fcfc9d`、`31e7d29`）**：Cortex-A78AE 缺少硬件 `FEAT_SHA3`、`FJCVTZS` 与 `FRINTTS`，macOS `WindowServer`、`apsd`、`mds_stores` 与 `softwareupdated` 会触发 `SIGILL`。`0017-linux64-emulate-sha3.patch` 在 `osfmk/arm64/sleh.c` `handle_uncategorized()` 中以纯通用寄存器（含 `noinline` + `__asm__ volatile("" : "+r"(...))` 屏障避免 clang 在 `-march=armv8.5a` 下自动向量化生成 `eor3`/`bcax`/`rax1`）模拟 `EOR3`/`BCAX`/`RAX1`/`XAR`、`FJCVTZS` 及 `FRINT32/64{Z,X}`，经 `llvm-objdump` 确认 `kernel-k27.macho` 含 **0** 条上述指令，使桌面进程全程 `0` `SIGILL` 崩溃。
- **Port 上游 `remote-render` 优化与网络修正（`4845f6e`、`75aa660`、`4aeac09`、`e92b800`、`da527ed`）**：合入 `0018`（`ISR_EL1` 中断检查与 `linux64_idle_poll_us=200`）、`XnuDisplay` 非阻塞帧缓冲 swap围栏、Venus `0009`/`0010` 补丁、`build-darwin.sh` 默认 `-march=armv8.2-a+aes+sha2+pauth`（零 `eor3` 通用 `arm64 + arm64e` `libvulkan_virtio.dylib`），并在 `scripts/vm-net-up.sh` 中标记 `nmcli dev set xnu0 managed no`（同时在 Orin 停用占用 UDP `:67` 的 `nv-l4t-usb-device-mode`），使客体 `en0` DHCP 稳定获取 `192.168.77.37/24` 且公网 HTTPS 正常。
- **Orin Ampere `virglrenderer 1.3.0` + `xnudrmd --virgl`**：在 Orin 编译安装带 `0001-vkr-tombstone-failed-pipelines.patch` 的 `virglrenderer 1.3.0` 与 `xnudrmd`（`VIRGL=1`），实测 `/dev/dri/renderD128` 自动通过 `virgl_render_server` 对接 `NVIDIA Tegra Orin (nvgpu)`（Vulkan `1.4.329`，驱动 `595.78`），`test-virgl` 退出码 0，`DMA_BUF_BIT_EXT` 支持导出与导入（`features=0x6`）。

## 9. 双机通用底层突破：16 KB 大页 Venus、4 GiB Pin、I/O 与 >55 GiB UMA

为在两块板子上充分释放硬件性能并缩小与原生 Linux 的差距，合入以下通用架构优化：

1. **`vm16k=1` + 零拷贝 `XnuDrm`（`1334ea5`, `f1f010c`, `0019-linux64-vm16k-drm-4k-map.patch`）**：此前使用 `virglrenderer` 时为映射 Linux 4 KiB 零散共享页不得不强制 `vm16k=0`，引发 4 倍缺页开销。新增 `pmap_enter_4k_range()` 与 `linux64_drm_map_4k()`/`unmap_4k()`，在 `task->map` 中保留 16 KiB 对齐、`MEMORY_OBJECT_COPY_NONE` + `VM_PROT_NONE` 空洞并将 Linux 物理页直接写入 4 KiB L3 PTE，使两块板子在 `vm16k=1`（`hw.pagesize=16384`）下同时开启 Venus 硬件加速。
2. **`HC_PIN_MAX` 升至 4 GiB 与 `XNUDRM_MAX_MSG` 扩至 20 MiB（`3b736a7`）**：突破单次 1 GiB 锁页限制（`HC_MAX` 升至 `24 MiB`），满足 `llama.cpp` 等大模型多 GB GGUF 权重存储缓冲区的零拷贝映射需求。
3. **Thor >55 GiB 超大统一内存（`9a363f5`, `0020-linux64-large-memory-physmap.patch`, ABI v7）**：无 `ARM_LARGE_MEMORY` 的 XNU 原被 `arm_vm_init.c`（`< 56 GiB`）与 `LOW_GLOBAL_BASE_ADDRESS` 64 GiB 区间、以及 `xnu_main.c` `ram_mb <= 65536` 截断。将 `physmap_base` 下移至 `TTBR1 L0[511]` 未使用空窗 `0xffffff8000000000` 并抬高上限至 `131072`，在 Thor 成功跑通 **`80 GiB` 与 `96 GiB`（`hw.memsize=103175684096`）** macOS。
4. **Hostcall、磁盘与网络热路径优化（`3d43947`, `a6d316d`, `69c880c`, `5a1174b`, `832a2c6`, `12e2536`, `39c2ceb`, `8ad146e`）**：
   - `scripts/xnulinux-boot.sh` 对**全部 CPU（含 `HOSTCPUS`）**关闭深休眠 `cpuidle`，实测消除宿主核 `c7` 唤醒使原生 Vulkan 分发/围栏延迟降 **3.5x（`1.18 -> 0.334 ms`）**。
   - `fki_hostcall.c` 增加双端 `hc_poll_us=200` 微秒忙等；`xnudrmd_virgl.c` 实现自适应自旋-休眠 `fence_wait()`（并修复 GCC 内联 `yield`）。
   - `fki_common.c` 使用 16 槽预分配 `1 MiB` 磁盘缓冲池消除跨核 `vmalloc` TLB shootdown；`XnuDisk.cpp` 改为 16 槽并发 `bounce` 池。
   - `fki_netdev` 与 `XnuEthernet.cpp` 支持 **Jumbo MTU `9000`**、`4096` 队列、`5 us` 主动微轮询及 `fki_net_pending()` 零唤醒快路径；`xnu_main.c` 支持 `fb_dump_ms=0` 零后台写盘。
   - 移植优化同机回环 `gpu/xnu-m2v-remote/`（`7c1f19c`, `AF_UNIX` + `TCP_NODELAY` + `8 MiB` 缓冲），与 `bundle-v2` 一并验证通过。

## 10. Orin 与 Thor 原生基准 vs macOS 多阶段性能实测对比

> 所有测试均在 `MAXN` + `jetson_clocks` + `scaling_governor=performance` 下测得，诊断程序源码已整理至 [darwin-bench.c](file:///home/xxnuo/projects/xnulinux/tools/hosted/darwin-bench.c) 与 [vk-ai-probe.c](file:///home/xxnuo/projects/xnulinux/tools/hosted/vk-ai-probe.c)。

### 10.1 Jetson AGX Orin（`CPUS=10`, `RAM_MB=32768`）对比表

| 指标 | Phase 4（`vm16k=0` Venus） | Phase 6（`vm16k=1` + Venus + `hc_poll_us=200` + `9000B`） | 原生 Orin 100% 硬件基准 |
|---|---|---|---|
| 页大小 / 启动时间（`arm_init -> xnulinux#`） | 4 KB / `33.82 s` | **16 KB / `7.41 s`（提速 4.56 倍）** | Linux 4 KB |
| `en0` HTTP 下载 / RTT | `410.0 MB/s` / `1.542 ms` | **`1,535.4 MB/s`（3.74 倍）** / `1.333 ms` | loopback |
| `mt`（`tri.metallib`）/ `t2` Metal | `0.409 ms` / `1.813 ms`（`GPU=remote`） | **`0.207 ms`（~4,831 FPS）** / **`0.527 ms`** | `0.174–0.182 ms`（原生 `t2`） |
| `venus-compute`（4M 元素，5 次） | 中位 `2.13 ms` | 中位 `3.23 ms`（`0 bad`） | `1.23 ms` 冷态 / `0.334 ms` 热态 |
| LPDDR5 10T `R+W` / `read` 带宽 | `65.09` / `47.83 GB/s` | **`65.69` / `50.45 GB/s`**（原生 **102.7%**） | `63.94` / `47.96 GB/s` |
| APFS `F_NOCACHE` 顺序读 & 4K 随机 IOPS | `1,846.3 MB/s` · `33.4k/36.3k` | **`2,270.1 MB/s`（+23%）** · `31.9k/18.1k`（10T） | `O_DIRECT` `1202(QD1)/3077(QD4)` · `16.8k/26.1k` |
| **`Qwen2.5-1.5B-Q4_K_M` (`Vulkan0`)** | 未运行 | `pp512 3596.10`（**97.3%**）/ `tg128 66.70`（`CPUS=11` **`72.51` t/s** = **85.5%**） | `Vulkan0 3696.21 / 84.83` (`CUDA0 4436.08 / 88.47`) |
| **`Qwen2.5-7B-Q4_K_M` (`Vulkan0`, 4.36G)** | 超 `1G` pin 上限 | **`pp512 830.01`（96.3%） / `tg128 23.80`（原生 Vulkan 98.3% / CUDA 82.8%）** | `Vulkan0 861.89 / 24.21` (`CUDA0 1081.21 / 28.76`) |

*注：Orin 物理 `iomem` 在 `[0x0312860000..0x0fa9000000)` 有 `50.35 GiB` 连续 RAM，但重启后受 Linux KASLR 与内核分配分布影响当前连续 span 为 `33,432 MiB（32.65 GiB）`，故安全工作在 `32 GiB`；另测得 `CPUS=11`（仅留 1 核给 Linux）虽可将 1.5B 解码升至 `72.51 t/s`，但会饿死主机 I/O（`seqR` 降至 `70.5 MB/s`），`CPUS=10` 为最佳配置。*

### 10.2 Jetson AGX Thor（`CPUS=12`, `CPU_LIST=2..13`）对比表

| 指标 | Phase 4（`55G`, `vm16k=0`） | Phase 5（`8ad146e`, `55G`） | Phase 6（`9a363f5`, `vm16k=1`, `80–96 GiB`） | 原生 Thor 100% 硬件基准 |
|---|---|---|---|---|
| UMA 内存实测容量 | `55 GiB` | `55 GiB` | **`96.09 GiB`（`RAM_MB=98304`）/ `80.09 GiB`** | 128 GiB（`105.4 GiB` 连续） |
| 页大小 / 启动时间 | 4 KB / `29.39 s` | 4 KB / `24.70 s` | **16 KB / `3.91 s`（96G）· `4.36 s`（80G）（7.5x）** | Linux 4 KB |
| `venus-compute`（4M 元素） | `5.41 ms` | `1.83–1.88 ms` | **`1.78–1.90 ms`（3.0x 提速）** | `0.60 ms` 冷态 |
| `en0` HTTP 下载 / RTT | — | `436.63 MB/s` / `1.619 ms` | **`1,952.40 MB/s`（4.47x, ~15.6 Gbps）** / `0.903 ms` | loopback |
| LPDDR5x 12T `R+W` / `read` | — | `221.63` / `199.49 GB/s` | **`229.74` / `205.06 GB/s`（原生 112.7%）** | `203.80` / `195.63 GB/s` |
| APFS `F_NOCACHE` 顺序 R/W & `sips` | `—` / `9.28 s` | `3442 / 1318 MB/s` · `7.09 s` | **`4398.5 / 1858.0 MB/s`（+28%/+41%）· `5.81 s`** | `O_DIRECT QD1 3824 / 4086 MB/s` |
| **`Qwen2.5-1.5B-Q4_K_M` (`Vulkan0`)** | — | `-p128 -n32`: `2877.6 / 110.30` | **`pp512 5268.94`（95.3%） / `tg128 113.05`（82.7% Vulkan / 75.6% CUDA）** | `Vulkan0 5530.09 / 136.65` (`CUDA0 7053.43 / 149.50`) |
| **`Qwen2.5-7B-Q4_K_M` (`Vulkan0`)** | 超 `1G` pin 上限 | — | **`pp512 1418.45`（99.94%） / `tg128 36.98`（93.8% Vulkan / 87.0% CUDA）** | `Vulkan0 1419.36 / 39.41` (`CUDA0 1678.95 / 42.51`) |
| **`Qwen2.5-14B-Q4_K_M` (`Vulkan0`)** | 超 `1G` pin 上限 | — | **`pp512 693.83`（99.7%） / `tg128 21.05`（104.0% Vulkan / 96.6% CUDA）** | `Vulkan0 696.24 / 20.25` (`CUDA0 821.84 / 21.80`) |

- **LLM 关键发现**：两块板子经 `Virtio-GPU Venus` 直连原生 Vulkan 均暴露完整 `VK_KHR_cooperative_matrix`（11 组 `f16`/`bf16`/`u8`/`i8` Tensor Core 配置）、FP16/Int8 与 `integer_dot_product`（159–162 项扩展），从而在 `Qwen2.5-7B/14B` 上达到原生 Vulkan **96%–104%**（原生 CUDA **82.8%–96.6%**）性能；而走 `metal2vulkan` 的 `MTL0`（无 `simdgroup_matrix` + `degrade-copied-host-pages`）仅 `0.31–5.06 t/s`。

## 11. 完整外设驱动与真实桌面应用实测（Orin）

- **音频（[tools/hosted/xnu-audio/](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-audio/XnuAudioPlugIn.c)）**：用户态 CoreAudio `AudioServerPlugIn`（`Orin HDA Audio`, 48 kHz 立体声）实播 `Glass.aiff`、`Submarine.aiff` 与 `say "Hello Jetson Orin"`，通过 UDP `192.168.77.1:47130` 接入 Orin PipeWire，实收 852 个 UDP 包（847 个非零，`4.544 s`，`overall_rms = 3090.11` / `-20.51 dBFS`），输出 WAV 无损验证。
- **显示与键鼠 HID（[xnu-sdl-viewer.c](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-sdl-viewer.c)、[xnu-evdev-forward.py](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-evdev-forward.py)）**：`XnuInput` 实测点击苹果菜单触发 `100,268/1,024,000` 像素变更、`Cmd+Space` 调起 Spotlight 触发 `192,736/1,024,000` 像素变更；`xnu-sdl-viewer` 通过 `dlopen("libSDL2-2.0.so.0")` 实现零开发包依赖的 60 Hz 本地 HDMI 渲染与键鼠回传，已在 Orin 零警告编过。
- **真实桌面应用**：**Safari**（打开 `https://example.com` 与本地 WebGL/Canvas2D/JS 测试页，`WEBGL_RENDERER=Apple GPU`, `STATUS=OK`, 零崩溃）、**Finder**、**Terminal**、**TextEdit**、**Calculator**、**Preview**（5 应用并发）、**Activity Monitor**、**System Settings** 均验证可用；`DiagnosticReports` 全程 **0** 例 `SIGILL`/`FJCVTZS`/`FRINTTS` 陷阱，[orin-macos-desktop.jpg](file:///home/xxnuo/projects/xnulinux/docs/images/orin-macos-desktop.jpg)、[orin-safari-webgl.jpg](file:///home/xxnuo/projects/xnulinux/docs/images/orin-safari-webgl.jpg) 与 [thor-macos-desktop.jpg](file:///home/xxnuo/projects/xnulinux/docs/images/thor-macos-desktop.jpg) 已入库保存。

## 12. 已知边界与当前主机洁净状态

- **已知边界**：
  1. 6–7 个 GUI 应用极端同屏并发打开 Activity Monitor 时曾出现 3 例 `WindowServer` `SIGSEGV`（`metal2vulkan_runtime::copied::copy_in_untagged` 越界），日常单/五应用并发稳定；
  2. 首次冷启动 `7B` 模型编译宿主 Vulkan SPIR-V 管线超过 400s，热身后正常；
  3. Orin 高核占满（`CPUS=11`）或高 I/O 卸载阶段偶发一次 `Tegra186 WDT` 复位，恢复后主机正常；
  4. 客体内置 `com.apple.screensharing` 系统守护进程默认未激活（`:5900` 未监听）。
- **主机安全与可逆状态**：Orin 与 Thor 的 `/boot/extlinux/extlinux.conf` 与黄金 `guest-inputs/mac.img` 始终未动，`xnu`/`fki` 均已干净卸载并恢复 `cpuidle` 与 `scaling_governor=schedutil`。两台机上为释放连续大内存而临时停用/禁用了 `docker.service`、`docker.socket`、`containerd.service`、`lzc-ai-agent.service`，如需恢复原有业务只需执行：
  ```bash
  sudo systemctl enable --now docker.socket docker.service containerd.service lzc-ai-agent.service
  ```

![Orin Safari WebGL](images/orin-safari-webgl.jpg)

![Orin Phase 6 Multi-App Desktop](images/orin-macos-desktop.jpg)

![Thor 80-96 GiB macOS Desktop](images/thor-macos-desktop.jpg)

---

## 13. Milestone 1–3 日常可用性与极致性能冲刺（2026-11-28）

为使两块 Jetson 上的 macOS 27.2.1 达到“非常流畅的日常桌面 + 本地与宿主协同 AI”状态，连续完成三大里程碑改造与双机实测验收：

### 13.1 Milestone 1：零拷贝显示、HiDPI 体验、全外设与持久化（提交 `cfeee5d`）
- **零拷贝帧缓冲 `/dev/xnu-fb`（[xnu_main.c](file:///home/xxnuo/projects/xnulinux/xnu-ko/xnu_main.c)）**：提供 `XNU_FB_GET_INFO`、基于线性映射 `remap_pfn_range` 的只读共享 `mmap` 与 `.poll` 帧通知，VMA/文件打开引用计数（`xnu_fb_users` + `xnu_fb_close_wait`）保障模块卸载前用户态映射安全退出；帧缓冲上限提升至 `3840x2160`。
- **HiDPI Retina 与 120 Hz 显示（[XnuDisplay.cpp](file:///home/xxnuo/projects/xnulinux/kexts/XnuDisplay/XnuDisplay.cpp)）**：支持 `xnu-hidpi` boot-arg（`>=2560x1600` 自动启用，~240 DPI 点距、最高 `120 Hz`），两块板子实测以 **`2560x1600`** Retina 桌面运行。
- **1000 Hz HID 输入链路（[XnuInput.cpp](file:///home/xxnuo/projects/xnulinux/kexts/XnuInput/XnuInput.cpp)）**：活动期 `1 ms` / 空闲退避 `4 ms` 自适应轮询，新增 5 键、AC Pan 水平滚轮与第 3 路 `Kind::mouse` 相对指针设备。
- **日常桌面生态服务**：
  - [xnu-stream-server.c](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-stream-server.c)：零拷贝读取 `/dev/xnu-fb` 帧并通过 WebSocket 推送及回注键鼠事件；
  - [xnu-clip-sync.py](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-clip-sync.py) 与 [xnu-share.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-share.sh)：宿主与 macOS 双向剪贴板及 WebDAV（`192.168.77.1`）文件共享（验证 `SHARE_GUEST_FILE=hello_from_guest_macos`）；
  - [XnuAudioPlugIn.c](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-audio/XnuAudioPlugIn.c) 与 [xnu-audio-recv.py](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-audio/xnu-audio-recv.py)：通用 `arm64 + arm64e` `XnuAudio.driver`（已通过 `tm` 编译与签名）；
  - [scripts/xnulinux-boot.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnulinux-boot.sh)：`PERSIST_KEYSTORE=1`、持久 Mesa/Vulkan 着色器缓存 `/var/cache/xnudrmd-{shaders,mesa}`。

### 13.2 Milestone 2：多核并发 Hostcall/DRM、`O_DIRECT` 存储与 Metal 稳定性（提交 `a93ef4f`）
- **8 槽位共享内存 Hostcall 池（[fki_hostcall.c](file:///home/xxnuo/projects/xnulinux/fki-ko/fki_hostcall.c)）**：由单槽位互斥升级为 8 槽（6x `2 MiB` + 2x `24 MiB`）`vmalloc_user` 共享池（`60 MiB`），提供 `mmap` + `XNU_HOSTCALL_{SHM_INFO,DEQUEUE,COMPLETE}`，零 `copy_from_user`/`copy_to_user` 大块拷贝且兼容 `read`/`write`。
- **4 线程 `xnudrmd`（[xnudrmd.c](file:///home/xxnuo/projects/xnulinux/gpu/xnu-drm/xnudrmd.c)、[xnudrmd_virgl.c](file:///home/xxnuo/projects/xnulinux/gpu/xnu-drm/xnudrmd_virgl.c)）**：4 个工作线程并发出队，`vg_mu` 仅保护非线程安全的 `virgl_renderer_*` 与状态数组，`fence_wait()` 休眠阶段释放 `vg_mu`，避免阻塞 `WindowServer`。
- **`O_DIRECT` 零拷贝 `XnuDisk`（[fki_common.c](file:///home/xxnuo/projects/xnulinux/fki-ko/fki_common.c)、[xnu_main.c](file:///home/xxnuo/projects/xnulinux/xnu-ko/xnu_main.c)、[XnuDisk.cpp](file:///home/xxnuo/projects/xnulinux/kexts/XnuDisk/XnuDisk.cpp)）**：在内核路径直接用 `at s1e1w` / `at s1e1r` + `par_el1` 将 XNU DMA 缓冲区页翻译为宿主线性 VA，以 32 槽 `bio_vec` + `iov_iter_bvec` + `vfs_iter_{read,write}` 直接对 `mac-work.img`（`O_DIRECT`）零拷贝读写，并暴露 `SSD` 特性与 `kBounceSlots=32`。
- **`metal2vulkan` 与 `XnuCpuMetal` 修复（[0005-safe-copied-pages-and-nvidia-uma.patch](file:///home/xxnuo/projects/xnulinux/gpu/xnu-cpu-metal/patches/metal2vulkan/0005-safe-copied-pages-and-nvidia-uma.patch)、[XnuCpuMetalPlugin.mm](file:///home/xxnuo/projects/xnulinux/gpu/xnu-cpu-metal/src/xnu-cpu-metal-bundle/XnuCpuMetalPlugin.mm)）**：修复 `copied::copy_in_untagged` 未映射页导致的 `WindowServer` `SIGSEGV`（`driver_facts`: 11/11，`tests::copied`: macOS 28/28 & Linux Orin 29/29 通过）；新增 NVIDIA `0x10de` UMA 识别、`/Library/Caches/XnuCpuMetal` 持久化缓存及 `mach_vm_remap` 零拷贝别名。重建 `arm64 + arm64e` 通用 `libxnu_m2v_local.dylib`（`71 MiB`，0 条禁用指令）。

### 13.3 Milestone 3：CPU/Workqueue 强隔离、动态调频、NVDEC 硬解、CUDA AI 桥接与 DMA-BUF
- **WDT 根因定位与全面隔离（[scripts/xnulinux-boot.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnulinux-boot.sh)）**：排查确认两台板卡均有 2 分钟 `Tegra186 WDT`（`/dev/watchdog0`），此前 `init.scope`、`system.slice`、`user.slice` 默认 `AllowedCPUs` 为空且 `workqueue/cpumask` 包含所有核，导致 Orin 在高负载或停机时 `systemd[1]`、`journald`、`jbd2` 迁移到屏蔽中断的 XNU 核并触发 WDT 复位；且在客体执行 `shutdown -h now` 会先关闭从核再退出主核，阻塞宿主 IPI。改造为：**未显式指定 `CPU_LIST` 时自动保留低号核给 Linux（Orin 自动分配 `2..11`，Thor `2..13`），启动时将 `init.scope`、`system.slice`、`user.slice` 与 `/sys/devices/virtual/workqueue/cpumask` 运行时限定在 `$HOSTCPUS`，并在 `stop`/`collect()` 无条件恢复**，结合主机侧 `scripts/xnulinux-boot.sh stop` 原子停机，两机均实现零复位平稳退出。
- **温度/负载感知 Hostcall 调频器（[xnu-tune-host.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnu-tune-host.sh)）**：自动依据 SoC 温区（`>= 78 °C` 退避至 `0 us`）与 `xnudrmd` 活跃度在 `100 us` / `25 us` / `0 us` 间动态调节 `/sys/module/fki/parameters/hc_poll_us`。
- **Jetson 4K NVDEC 硬解桥接（[xnu-nvdec-bridge.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-nvdec-bridge.sh)）**：通过 `gst-launch-1.0` + `nvv4l2decoder` 对 4K H.264/HEVC 视频流硬件加速解码。
- **主机 CUDA / Blackwell AI 卸载桥接（[xnu-ai-bridge.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-ai-bridge/xnu-ai-bridge.sh)、[macos-ai-client.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-ai-bridge/macos-ai-client.sh)）**：在宿主启动绑定 `HOSTCPUS` 的 CUDA `llama-server`（支持 `Qwen2.5-7B-Instruct-Q4_K_M.gguf` 等模型，OpenAI `/v1/chat/completions` 接口 `192.168.77.1:11434`），macOS 客体通过纯 POSIX + `curl` 客户端直连调用（当客体申请大块 CMA 内存如 Thor 64 GiB 时需先启动 XNU 再启动 `xnu-ai-bridge.sh` 以避免 CMA 碎片）。
- **DMA-BUF / EGL 零拷贝渲染探测（[xnudrmd_virgl.c](file:///home/xxnuo/projects/xnulinux/gpu/xnu-drm/xnudrmd_virgl.c)、[dmabuf-scanout-probe.c](file:///home/xxnuo/projects/xnulinux/tools/hosted/dmabuf-scanout-probe.c)）**：支持 `XNUDRMD_PROBE_DMABUF=1` 可选导出探测及独立 DMA-BUF + `EGL_EXT_image_dma_buf_import` 检查，两机均就绪。

### 13.4 双机实测对比汇总（Milestone 1–3）

| 实测项目 | Jetson AGX Orin 64G (`CPUS=10`, `2..11`, `32 GiB`, `2560x1600`) | Jetson AGX Thor 128G (`CPUS=12`, `2..13`, `64 GiB`, `2560x1600`) |
|---|---|---|
| **磁盘 `O_DIRECT` 完整性 (`128 MiB` SHA-256)** | `DIO_SHA256_OK`（零错误） | `DIO_SHA256_OK`（零错误） |
| **APFS `F_NOCACHE` 顺序读 / 写 (`darwin-bench`)** | `1054.3 MB/s` / `510.2 MB/s` | `1800.6 MB/s` / `2034.3 MB/s` |
| **APFS `F_NOCACHE` 4K 随机读 / 写 IOPS** | `5,818` (`171.9 us`) / `2,995` (`333.9 us`) | `9,828` (`101.7 us`) / `7,236` (`138.2 us`) |
| **APFS Cached 读 / 写 & 4K IOPS** | `6413.3 / 3946.6 MB/s` · `298.9k / 133.4k IOPS` | `10676.5 / 9125.9 MB/s` · `425.7k / 331.9k IOPS` |
| **CPU `int` / `fp64` 多线程 (`darwin-bench`)** | `15.76 GOPS` / `34.54 GFLOP/s` | `97.57 GOPS` / `111.52 GFLOP/s` |
| **内存 `memcpy` / `read` / `write`** | `29.66` / `38.04` / `65.11 GB/s` | `58.98` / `167.74` / `228.20 GB/s` |
| **`mt` (`tri.metallib` 100 帧单帧耗时)** | `0.512 ms`（8+ 应用并发下 `1.818 ms`） | `0.101 ms`（8+ 应用并发下 `0.893 ms`） |
| **8+ GUI 应用并发 + Safari WebGL 稳定性** | **`WINDOWSERVER_STABILITY=PASS`** (`PID 170==170`, 0 `SIGSEGV`) | **`WINDOWSERVER_STABILITY=PASS`** (`PID 168==168`, 0 `SIGSEGV`) |
| **客体内 `Qwen2.5-1.5B-Q4_K_M` (`Vulkan0`)** | `pp512 2972.89` / `tg128 64.76 tok/s` | `pp512 4350.96` / `tg128 101.05 tok/s` |
| **客体调用宿主 CUDA `Qwen2.5-7B-Q4_K_M` (`xnu0`)** | `pp 400.69–415.12` / `tg 23.84–24.84 tok/s` | `pp 571.48` / `tg 37.25 tok/s` |
| **4K `3840x2160` NVDEC 硬件解码 (`nvv4l2decoder`)** | `96.64–99.62 FPS` | `183.23 FPS` |
| **DMA-BUF + `EGL_EXT_image_dma_buf_import` 探测** | `DMABUF_PROBE=PASS` (`gbm_dmabuf_fd=13`) | `DMABUF_PROBE=PASS` (`gbm_dmabuf_fd=18`) |
| **最大可靠启动 UMA 内存** | `32 GiB`（桌面态 `40 GiB` CMA 受限） | `64–96 GiB` |

![Orin HiDPI Desktop](images/orin-macos-hidpi.jpg)

![Thor HiDPI Desktop](images/thor-macos-hidpi.jpg)

![Orin Milestone 2 Multi-App Desktop](images/orin-macos-m2-apps.jpg)

![Thor Milestone 2 Multi-App Desktop](images/thor-macos-m2-apps.jpg)

---

## 14. 本地显示器直出、Selkies 远程桌面与体验调优（2026-11-28）

为实现物理显示器直接全屏体验 macOS 桌面并完善浏览器端低延迟远程访问，在不中断双机现网环境的前提下完成本地显示接管、机型身份持久化、Orin 拖动卡顿治理及 Selkies（方案 A）HTTPS 清晰度调优：

### 14.1 物理显示器全屏接管（[xnu-display.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-display.sh)、[xnu-sdl-viewer.c](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-sdl-viewer.c)）
- **独立裸 Xorg 全屏服务（提交 `5020e53`）**：[xnu-display.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-display.sh) 提供 `start|stop|restart|status|stop-all`，停止 `gdm3` 与 `xnu-stream` 后通过 `systemd-run` 在 `Xorg :0 vt1` 全屏无边框运行 `xnu-sdl-viewer`（自动识别 `user.slice` `AllowedCPUs` 绑核、每 2 秒巡检 DRM 连接状态实现热插拔 `xrandr --auto` 重排）；`stop` 可立即恢复 Ubuntu `gdm3` 而不中止后台 `xnu.ko`。
- **WM-less 几何与原生 `1920x1080` 修复（提交 `e11c93a`）**：修复裸 Xorg 无窗口管理器下按帧缓冲尺寸创建 `2560x1600+-320+-260` 窗口导致的裁切黑边——全屏前通过 `SDL_GetDesktopDisplayMode` 读取显示器分辨率并强制 `SDL_SetWindowPosition(0, 0)` + `SDL_SetWindowSize`；同时针对当前 `mac-work.img` 下 `2560x1600` 仅绘制左上角 `1280x800` 区域的问题，双机切换至原生 **`1920x1080`**，Orin 实测 `xwininfo` 为 `1920x1080+0+0` 且 100% 铺满画面。
- **鼠标指针可见性修复（提交 `e440e58`）**：因 [XnuDisplay.cpp](file:///home/xxnuo/projects/xnulinux/kexts/XnuDisplay/XnuDisplay.cpp) 的 Layer 1 硬件光标未合成进 `/dev/xnu-fb`，移除 `-nocursor` 与 `SDL_ShowCursor(0)` 并以 `xsetroot -cursor_name left_ptr` 保持与 `EV_ABS` 1:1 对齐的宿主箭头光标。

### 14.2 机型身份持久化
- 在两机 `/var/tmp/xnu-identity.conf` 持久化写入 `XNU_PRODUCT_NAME`，并在模块参数 `/sys/module/xnu/parameters/product_name` 实测生效：
  - **Jetson AGX Orin 64G (`gpu`)**：`LazyCat AI Pod X3`
  - **Jetson AGX Thor 128G (`thor1-2`)**：`LazyCat AI Pod X5 T5000`

### 14.3 Orin 拖动卡顿根因排查与优化（提交 `0640144`）
- **定位到的三项宿主机瓶颈**：
  1. 重启后未锁定频率，Orin GPU 降至 **`306 MHz`**（峰值 `1300.5 MHz` 的 23.5%）、`cpu1`/`cpu2` 降至 **`729.6 MHz`**；
  2. 旧版 `xnu-sdl-viewer` 每秒 60 次无条件整帧上传 `8.3 MB` 纹理并高频透传未合并的 `SDL_MOUSEMOTION`，单核占用达 **`76.7%`**；
  3. `CPUS=10` 仅留 2 个宿主核给 `virgl`/`Xorg`/`viewer`/`selkies` 争抢。
- **优化措施与前后对比**：
  - 执行 `sudo jetson_clocks` 锁定 Orin **GPU `1300.5 MHz`、CPU `2201.6 MHz`**；
  - [xnu-sdl-viewer.c](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-sdl-viewer.c) 引入影子缓冲脏行 `memcmp` 扫描与局部 `SDL_UpdateTexture`、静止跳过重绘及 2 ms 事件轮询合并：`xnu-sdl-viewer` CPU 占用从 **`76.7%` 降至 `10.4%`**（Thor `6.7%`）；
  - Orin 改用 **`CPUS=9`**（宿主保留 `0-2` 三核）；`XnuDisplay` 平均等帧像素耗时由 **`17.9 ms` 降至 `7.0 ms`**（瞬时峰值由 `12–20 FPS` 提升至 **`32 FPS`**）。
- **剩余动效瓶颈记录**：Orin 上 macOS 27 复杂透明动效受限于“Metal → `metal2vulkan` → Hostcall → 4 线程 `virglrenderer` Venus”单核命令翻译开销、Stage 1 每帧 8.3 MB CPU 拷贝，以及 [XnuDisplay.cpp](file:///home/xxnuo/projects/xnulinux/kexts/XnuDisplay/XnuDisplay.cpp) 桌面/光标层交替时持续刷 `XnuDisplay: swap layers ...` 日志的小 Bug（开启 macOS“降低透明度”可显著缓解）。

### 14.4 Selkies 方案 A 远程桌面与 HTTPS/画质调优（提交 `1de9840`、`595e0aa`）
- **部署与架构（[xnu-selkies.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-selkies.sh)）**：在双机 `~/venvs/selkies` 安装 `selkies==2.2.1` + `pixelflux==2.2.3` + `pcmflux==2.2.1`，直接附着 `DISPLAY=:0` 并桥接 `xnu-audio-recv.py`（UDP `47130` → PipeWire）；无头 Thor 自动 `xrandr --fb 1920x1080` + `XMoveResizeWindow` 至 `1920x1080+0+0`。
- **双机编码器与开销实测（均绑定 `HOSTCPUS`）**：
  - **Orin (`https://192.168.1.107:8080/`)**：`pixelflux` 启用 **Tegra V4L2 硬件 H.264**（`USE_CPU=false`），推流期间 `selkies` CPU **`8.4%`**（空闲 `4.9%`），4.01s 实测 `4.78 Mbps`。
  - **Thor (`https://192.168.1.198:8080/`)**：因 `pixelflux 2.2.3` 在 T264 上 Tegra V4L2 探测失败（`os error 22`），脚本探测后自动回退单线程 `x264`（`USE_CPU=true`），推流 CPU **`13.1%`**（空闲 `3.4%`），4.02s 实测 `2.90 Mbps`。
- **HTTPS 与清晰度修正**：自动生成含本机 IP SAN 的自签名证书并开启 `--enable-https=true` 解决浏览器 WebCodecs 安全上下文报错（双端 `curl -skI` 返回 `HTTP/1.1 200 OK`）；千兆内网调优为 `BITRATE=25000,2000-100000`、`VIDEO_MAX_QP=24`、`VIDEO_MIN_QP=10`、`VIDEO_CRF=16,5-40`、`VIDEO_FULLCOLOR=true`、`CONGESTION_CONTROL=false`。
- **方案 A vs 方案 B 评估结论**：Orin 在 1080p60 下方案 A 已走 Tegra V4L2 硬编，CPU 与延迟开销（~1 帧、`8.4%` CPU）很小；若后续需在 Thor 消除软编瓶颈或推送 `2560x1600@60` HiDPI，再实施直读 `/dev/xnu-fb` → GStreamer `nvv4l2h264enc` 的方案 B。

---

## 15. `upstream/main`（`b180a6a`）合并审视、兼容性修复与双机零回退实机验证（2026-11-28）

跟进合并上游 `e083534..b180a6a`（21 个提交）后，对全部重叠/冲突模块与测试进行逐文件审计，发现并修复以下 5 项兼容性与测试回归，随后完成本地全量单测与 Jetson Orin / Thor 双机实机重载回归验证：

### 15.1 合并审计与关键修复（提交 `5b77687`）
- **关键阻断修复 — Tegra 原厂内核 VHE EL2 加载拒绝（[fki_arm64.c](file:///home/xxnuo/projects/xnulinux/fki-ko/fki_arm64.c)）**：
  - 上游 `172c62e` 在 `fki_arch_init()` 对 `is_kernel_in_hyp_mode()` 无条件返回 `-ENODEV`；而 Orin 与 Thor 原厂 `6.8.12-1021-tegra` 均运行在 VHE EL2（`*_EL1` 自动别名为 `*_EL2`），会导致 `insmod fki.ko` 直接失败。
  - 新增 `allow_vhe` 模块参数（默认 `1`）：VHE 模式下输出 `fki: Linux runs at EL2 (VHE); allowing VHE EL1-alias execution (set allow_vhe=0 to refuse)` 并允许加载；`allow_vhe=0` 保留上游严格拒绝行为。FEAT_PAuth 检查在两机均满足，予以保留。
- **128.5 GiB 大内存上限恢复与用户态单测编译修复（[xnu_main.c](file:///home/xxnuo/projects/xnulinux/xnu-ko/xnu_main.c)、[test.c](file:///home/xxnuo/projects/xnulinux/xnu-ko/test/test.c)、[module.h](file:///home/xxnuo/projects/xnulinux/xnu-ko/test/linux/module.h)）**：
  - 在 `run_m2b()` 与 `run_m2b_el0()` 分配内存前恢复 `want >= XNU_MEM_MAX`（128.5 GiB）预检，避免超出 `0023` physmap 上限时先触发大块连续分配才失败；
  - 用 `#ifdef __KERNEL__` 隔离 `/dev/xnu-fb` 内核字符设备与 waitqueue 代码，补全直接 I/O 与 `fki_window_release`/`fki_net_pending` 用户态桩，并将内存上限测试用例对齐到 64–128.5 GiB。
- **控制台与启动脚本测试兼容性修正（[xnu-console.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnu-console.sh)、[xnulinux-boot.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnulinux-boot.sh)、[xnulinux-boot.test.sh](file:///home/xxnuo/projects/xnulinux/tests/scripts/xnulinux-boot.test.sh)）**：
  - [xnu-console.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnu-console.sh) 在未加载 `/sys/module/xnu` 且存在 `../vm.ip` 时自动选用 `MODE=vm`，Jetson 宿主机仍走 `MODE=local`；
  - [xnulinux-boot.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnulinux-boot.sh) 仅在启用 GPU 或设置 `CPUIDLE_DISABLE_ALL=1` 时关闭全核深睡眠（保留 Orin 3.5x GPU 围栏加速），无 GPU 时仅关 XNU 独占核深睡眠；错误退出路径先恢复宿主 CPU 亲和性再停 `xnudrmd`；并对齐无 `mem=` 内核参数时默认 `carve_base=0 carve_mb=0` 的脚本单测断言。

### 15.2 全量验证结果
- **本地单测（100% 通过）**：
  - `xnu-ko/test/run.sh`（GCC ASAN+UBSAN）：**62/62** 全部通过（`xnu.ko loader: pass`）；
  - `tests/scripts/run.sh`：**10/10** 脚本套件全通过（`gpu-build-scripts` 13/13、`host-services-remove` 16/16、`krun-agent` 10/10、`mk-macvm-disk` 2/2、`relative-paths` 8/8、`vm-host-helpers` 16/16、`vm-net-up` 11/11、`vm-xnu-rebuild` 11/11、`xnu-console` 6/6、`xnulinux-boot` 29/29）；
  - Python 单测：`tests/apple-kc`（11 项，缺 `lzfse` 跳过 1 项，10 项通过）、`tests/free-kc` **5/5**、`tests/kclink` **145/145**、`tests/tools` **15/15**。
- **双机实机重载与零回退验证（`5b77687`）**：
  - `tests/xnu-patches/hostcall-fp.sh`（`-O1`/`-O2`/`-Os`）：Orin 与 Thor 均 **0/3 失败**，全数通过；
  - **Jetson AGX Orin 64G (`gpu`, `LazyCat AI Pod X3`, `CPUS=9`, `RAM_MB=32768`, `1920x1080`)**：
    - VHE EL2 正常加载 `fki.ko`，日志确认 `O_DIRECT zero-copy I/O active`、`/dev/xnu-fb registered`、`xnudrmd`/`xnu-display`/`xnu-selkies` 均 `active`；
    - 宿主性能与一致性：`xnu-sdl-viewer` CPU **`10.4%–10.8%`**，`XnuDisplay` 平均等帧像素耗时 **`3.0–3.6 ms`**（0 丢帧），`memcheck 2 10` 通过（**`2 GB, 42 rounds, 0 words changed`**），Selkies `https://192.168.1.107:8080/` 返回 `HTTP/1.1 200 OK`；
    - 客体内实测：`Model Name: LazyCat AI Pod X3`、`32.09 GB`、`hw.ncpu: 9`、`Virtio-GPU Venus (NVIDIA Tegra...)` + `Metal: Supported`、`Xnu*` 驱动全数挂接，`ping 192.168.77.1` 耗时 `7.729 ms`（0% 丢包）。
  - **Jetson AGX Thor 128G (`thor1-2`, `LazyCat AI Pod X5 T5000`, `CPUS=12`, `RAM_MB=65536`, `1920x1080`)**：
    - VHE EL2 正常加载 `fki.ko`，日志确认 `O_DIRECT zero-copy I/O active`、`/dev/xnu-fb registered`、`xnudrmd`/`xnu-display`/`xnu-selkies` 均 `active`；
    - 宿主性能与一致性：`xnu-sdl-viewer` CPU **`6.1%–7.0%`**，`XnuDisplay` 平均等帧像素耗时 **`1.86–1.98 ms`**（0 丢帧），`memcheck 2 10` 通过（**`2 GB, 64 rounds, 0 words changed`**），Selkies `https://192.168.1.198:8080/` 返回 `HTTP/1.1 200 OK`；
    - 客体内实测：`64.09 GB`、`hw.ncpu: 12`、`Virtio-GPU Venus (NVIDIA Thor)` + `Metal 2`、`Xnu*` 驱动全数挂接，`ping 192.168.77.1` 耗时 `7.715 ms`（0% 丢包）。

---

## 16. 全栈性能优化、Thor NVENC 4:4:4 与双机实测前后对比（2026-11-29）

在 `orin` 分支 `0644425` 基线上按内核 I/O、GPU/DRM、显示/Selkies 与运维体验四个方向并行实施 11 个提交（`252509f`..`e248d70`），并在 Orin（`gpu`，`LazyCat AI Pod X3`）与 Thor（`thor1-2`，`LazyCat AI Pod X5 T5000`）双机上完成统一 `kc.bin`、宿主机模块/守护进程及通用 `arm64`/`arm64e` Metal/Venus 客体组件重编与实机前后对比验证：

### 16.1 四大方向核心改动
- **内核 / 网络 / 磁盘 / Hostcall（提交 `252509f`、`bcc6bee`）**：
  - 宿主机 [fki_common.c](file:///home/xxnuo/projects/xnulinux/fki-ko/fki_common.c)、[fki_hostcall.c](file:///home/xxnuo/projects/xnulinux/fki-ko/fki_hostcall.c)、[xnu_main.c](file:///home/xxnuo/projects/xnulinux/xnu-ko/xnu_main.c)、[linux64_abi.h](file:///home/xxnuo/projects/xnulinux/xnu-patches/include/linux64_abi.h)：网络 RX/TX 批量与事件驱动收发、零拷贝磁盘 scatter-gather（`DISK_RW_SG`）与 `UNMAP/DISCARD`（`DISK_DISCARD`）、hostcall 热路径精简，以及 `quiet_line` 过滤 APFS/AMFI/AppleKeyStore 刷屏日志。
  - 客体侧 [0024-linux64-net-disk-opt.patch](file:///home/xxnuo/projects/xnulinux/xnu-patches/0024-linux64-net-disk-opt.patch)、[XnuEthernet.cpp](file:///home/xxnuo/projects/xnulinux/kexts/XnuEthernet/XnuEthernet.cpp)、[XnuDisk.cpp](file:///home/xxnuo/projects/xnulinux/kexts/XnuDisk/XnuDisk.cpp)、[XnuInput.cpp](file:///home/xxnuo/projects/xnulinux/kexts/XnuInput/XnuInput.cpp)：事件驱动 `XnuEthernet` RX/批量 TX、零拷贝 `XnuDisk` SG/UNMAP 及 `XnuInput` 缓冲复用。
- **GPU / DRM / Venus / Metal（提交 `6cb0ad9`、`8189f8b`）**：
  - 宿主机 [xnudrmd.c](file:///home/xxnuo/projects/xnulinux/gpu/xnu-drm/xnudrmd.c)、[xnudrmd_virgl.c](file:///home/xxnuo/projects/xnulinux/gpu/xnu-drm/xnudrmd_virgl.c)：事件驱动围栏 `ppoll`（替代轮询）、O(1) 句柄表、零拷贝 map/submit 热路径（`shm, 8 slots, 8 workers`）。
  - 客体侧 [XnuDrm.cpp](file:///home/xxnuo/projects/xnulinux/kexts/XnuDrm/XnuDrm.cpp)、[xnudrm.c](file:///home/xxnuo/projects/xnulinux/gpu/xnu-drm/darwin/xnudrm.c)、[XnuCpuMetalPlugin.mm](file:///home/xxnuo/projects/xnulinux/gpu/xnu-cpu-metal/src/xnu-cpu-metal-bundle/XnuCpuMetalPlugin.mm)：多槽位并发 `XnuDrm`、`libxnudrm` O(1) 映射表及 Metal IOSurface/NoCopy 快速路径；在 `tm` 上重编通用 `arm64`+`arm64e` `XnuCpuMetal.bundle` 与 `libvulkan_virtio.dylib` 并原子部署至双机 `/Library/GPUBundles/XnuCpuMetal.bundle/`（原文件备份于 `/var/tmp/metal-pre-opt/`）。
- **显示与 Selkies 远程桌面（提交 `a154526`、`d03b2d2`、`a5ec162`、`d1a1200`、`e248d70`）**：
  - [XnuDisplay.cpp](file:///home/xxnuo/projects/xnulinux/kexts/XnuDisplay/XnuDisplay.cpp)：消除 `swap layers` 日志刷屏与冗余整帧刷新；采用 8.6 KiB L1D 常驻每行 4 路整数哈希（`fRowHash`）实现脏行 BGRA 写入，彻底避免写合并（WC）`fScanout` 回读退化。
  - [xnu-sdl-viewer.c](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-sdl-viewer.c)、[xnu-display.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-display.sh)：事件驱动唤醒、多段脏矩形局部上传、修复 SDL 屏保抑制导致的 30 秒 `gjs` 报错及 macOS 键鼠优化。
  - [xnu-selkies.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-selkies.sh)、[xnu-thor-nvenc-shim.c](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-thor-nvenc-shim.c)、[dmabuf-scanout-probe.c](file:///home/xxnuo/projects/xnulinux/tools/hosted/dmabuf-scanout-probe.c)：解锁 Thor Blackwell 硬件 NVENC 4:4:4 + 零拷贝 DRI3（`renderD129`），并将 Orin Tegra V4L2 清晰度调优至 35 Mbps / QP 8–20。
- **运维、网络入口与客体空闲 CPU 治理（提交 `0406426`、`330aac0`）**：
  - [vm-net-up.sh](file:///home/xxnuo/projects/xnulinux/scripts/vm-net-up.sh)、[xnulinux-boot.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnulinux-boot.sh)、[xnu-stack.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnu-stack.sh)、[xnu-tune-host.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnu-tune-host.sh)、[install-service.sh](file:///home/xxnuo/projects/xnulinux/scripts/install-service.sh)：固定客体静态 IP `192.168.77.2`、宿主机 SSH `:2222` 端口转发、锁频与启动路径加固及统一运维入口。
  - [macos-dev-tune.sh](file:///home/xxnuo/projects/xnulinux/scripts/macos-dev-tune.sh)、[enable-audio.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-audio/enable-audio.sh)、[xnu-audio-recv.py](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-audio/xnu-audio-recv.py)、[xnu-clip-sync.py](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-clip-sync.py)、[xnu-share.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-share.sh)：保留 `bluetoothd` 并设置 `bt-transport-override=10`，根治 Orin 客体 `launchd`+`coreaudiod` 空闲自旋，并提升音频、剪贴板同步与共享目录容错性。

### 16.2 全量单测与双机实测对比（BEFORE `0644425` vs AFTER `e248d70`）
- **本地全量单测（100% 通过）**：`xnu-ko/test/run.sh` **63/63**、`tests/scripts/run.sh` **11/11** 套件（141 项）、`gpu/xnu-drm/test/run.sh` **24/24**、`tests/apple-kc` **11/11**、`tests/free-kc` **5/5**、`tests/kclink` **145/145**、`tests/tools` **15/15**。
- **双机专项校验（全部通过）**：`tests/xnu-patches/hostcall-fp.sh` **9/9**、`make -C gpu/xnu-drm test-virgl` **16/16**（100 次事件驱动围栏 RTT：Orin **9.7 us**、Thor **4.6 us**，基线 ~62 us）；128 MiB `DIO_SHA256_OK` 一致性校验双机通过（`disk_sg_hits` 135k–142k Orin / 108k Thor，零拷贝 SG 命中率 **99.99%**）；统一 `kc.bin` 原始镜像已备份为 `/lib/firmware/xnu/kc.bin.pre-opt`，全程仅操作 `mac-work.img`（`mac.img` 与 `/boot/extlinux/extlinux.conf` 未改动）。

| 指标 | Orin BEFORE (`0644425`) | Orin AFTER (`e248d70`) | Thor BEFORE (`0644425`) | Thor AFTER (`e248d70`) |
|---|---|---|---|---|
| 客体 IP / 宿主机 SSH `:2222` | `192.168.77.26` (DHCP) / 关闭 | **`192.168.77.2`** (静态) / **开放** | `192.168.77.6` (DHCP) / 关闭 | **`192.168.77.2`** (静态) / **开放** |
| 网络 客体→宿主 `ping -c 10` (avg / p99) | 1.150 / 1.521 ms | **0.301 / 0.314 ms (-74% / -79%)** | 0.828 / 1.348 ms | **0.171 / 0.194 ms (-79% / -86%)** |
| 网络 宿主→客体 `ping` (avg / max) | 1.208 / 4.236 ms | **0.164 / 0.396 ms (-86% / -91%)** | 1.928 / 11.539 ms | **0.093 / 0.108 ms (-95% / -99%)** |
| 网络 TCP 64 MiB DL / UL (`curl`) | 318.5 / 160.1 MB/s | **588.5–643.3 (+102%)** / 111.7–163.4 MB/s | 386.7 / 200.8 MB/s | **905.9–909.5 (+135%)** / 194.3–218.0 MB/s |
| CPU int 全核 (`darwin-bench`) | 49.28 GOPS (7.19x) | **61.30 GOPS (8.95x, +24%)** | 109.63 GOPS (11.75x) | 100.53–108.85 GOPS (11.6x) |
| CPU fp64 全核 (`darwin-bench`) | 63.88 GFLOP/s (7.28x) | **75.95–78.48 GFLOP/s (+23%)** | 115.66 GFLOP/s (11.14x) | **118.46–123.38 GFLOP/s (+7%)** |
| RAM memcpy 全核 (`darwin-bench`) | 28.73 GB/s | **31.56 GB/s (+9.8%)** | 55.63 GB/s | **55.94–67.12 GB/s** |
| 磁盘 `F_NOCACHE` seqW / seqR | 1162.3 / 1239.3 MB/s | **1867.3 (+61%)** / **1702.0 (+37%)** MB/s | 2211.5 / 1812.2 MB/s | **2946.9 (+33%)** / **3405.6 (+88%)** MB/s |
| 磁盘 `F_NOCACHE` 4K randR / randW | 8,317 / 4,883 IOPS | **8,521–8,743** / **5,099–5,283 IOPS (+8%)** | 9,875 / 7,574 IOPS | **10,979–15,802 (+11–60%)** / **10,840 (+43%)** IOPS |
| 磁盘小文件 500x4K 总耗时 | 291.1 ms | **274.2–290.3 ms** | 123.1 ms | 125.1–131.9 ms |
| 磁盘 `fsync` / `F_FULLFSYNC` p50 | 0.106 / 1.170 ms | **0.104 / 1.136 ms** | 0.038 / 0.443 ms | **0.035 / 0.428 ms** |
| 开发 `fork+exec` 200x mean | 10.646 ms | **9.911 ms (-6.9%)** | 5.491 ms | **5.301 ms (-3.5%)** |
| 开发 `pipe` RTT 5000x mean | 25.88 us | **19.90 us (-23%)** | 11.93 us | 11.67–12.55 us |
| 显示 `XnuDisplay` copy mean/max | 868 / 1026 us (~588/min) | **731 / 835 us (-16%, 79/min = -87%, 8.9% 脏行)** | 393 / 450 us (~588/min) | **376 / 475 us (-4.3%, 80/min = -86%, 6.8% 脏行)** |
| 显示 `XnuDisplay` pixel wait mean | 3084–3265 us | 3411 us (0 迟帧) | 1831–1942 us | 2097 us (0 迟帧) |
| 宿主机空闲 CPU (`xnu-cpu` 合计 / 系统 id) | ~305% / 71.7% id | **~7% (-98%) / 97.8% id** | ~8% / 98.7% id | **~5% / 98.9% id** |
| 显示进程 CPU (`viewer` / `Xorg` / `gjs`) | 8.9% / 7.9% / 每 30s 报错 | **6.9% / 0–8.9% / 0 次** | 3.0% / 0% / 每 30s 报错 | **3.0% / 0% / 0 次** |
| Selkies 编码后端与 HTTPS `:8080` | Tegra V4L2 25M / 200 OK | **Tegra V4L2 35M QP8–20 / 200 OK** | 单线程 CPU x264 / 200 OK | **Blackwell NVENC 4:4:4 DRI3 (`renderD129`) / 200 OK** |
| 启动 `dmesg` 刷屏 (`swap`/`AKS`/`AMFI`/`keybag`) | 5916 / 1110 / 911 / 109 | **0 / 2 / 99 / 0 (-98.7%)** | 2296 / 2531 / 2833 / 325 | **0 / 2 / 97 / 0 (-98.8%)** |
| GPU `xnudrmd` `test-virgl` 围栏 RTT | ~62 us (轮询) | **9.7 us (事件驱动 ppoll)** | ~62 us (轮询) | **4.6 us (事件驱动 ppoll)** |
| GPU Metal `mt` (100f) / `getBytes` | 0.221 ms/f / 1.9 ms | 0.220–0.355 ms/f / 2.6 ms | 0.088 ms/f / 1.1 ms | 0.098–0.167 ms/f / 1.8–1.9 ms |
| GPU Metal `t2` (500f x 100 draws) | 0.192 ms/f | **0.191 ms/f** | 0.133 ms/f | **0.134–0.137 ms/f** |
| 硬件身份 (`SPHardwareDataType`) | `LazyCat AI Pod X3` | `LazyCat AI Pod X3` (32.09 GB) | `LazyCat AI Pod X5 T5000` | `LazyCat AI Pod X5 T5000` (64.09 GB) |

- **运维说明**：原厂 `6.8.12-1021-tegra` 未开启 `CONFIG_MODULE_SRCVERSION_ALL`，原地替换 `fki.ko` 前需先 `rmmod fki` 再执行 `xnulinux-boot.sh`。

---

## 17. 上游 PR 精选集成（#111 / #98 / #95 / #100 / #78 / #94 / #89 / #102）与双机实测验证（2026-11-29）

在 `orin` 基线 `eedcac6` 上精选移植并集成 8 项上游 PR（`9e4dfc7`..`e346368`），保留现有 `orin` 全部 ABI v7 与零拷贝 SG/O_DIRECT 优化，完成本地全量单测、ARM64 实机重编部署及 Orin（`gpu`，`LazyCat AI Pod X3`）与 Thor（`thor1-2`，`LazyCat AI Pod X5 T5000`）双机 A/B 回归验证（`kc.bin.pre-pr` 与客体 `/var/tmp/metal-pre-pr` 已备份，仅操作 `mac-work.img`）：

### 17.1 集成 PR 清单与架构裁决
- **PR #111（提交 `9e4dfc7`）— 显示器 ColorSync sRGB 配置与运维集成**：新增 [display-srgb.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/display-srgb.sh) 并接入 [macos-dev-tune.sh](file:///home/xxnuo/projects/xnulinux/scripts/macos-dev-tune.sh) `--srgb` 与 [ux-ops.test.sh](file:///home/xxnuo/projects/xnulinux/tests/scripts/ux-ops.test.sh)；在 root 串口自动定位用户 `xnu`（`uid=501`）写入 `Device.mntr.44726F69-6456-4D00-0000-000000000001 -> /System/Library/ColorSync/Profiles/sRGB Profile.icc`，重启后持久化生效，双机 `WindowServer` 空闲 CPU 稳定在 `1.1–1.7%`（Orin）/ `0.9–1.0%`（Thor）。
- **PR #98（提交 `f9a1343`）— `xnu_fault_tramp` FP/SIMD 状态完整保存/恢复**：在 [world.S](file:///home/xxnuo/projects/xnulinux/xnu-ko/world.S) 保存/恢复 `q0–q31`、`fpsr`、`fpcr`（784 字节栈帧，保留 BTI `hint #38`），新增 ARM64 实机验证套件 [run.sh](file:///home/xxnuo/projects/xnulinux/xnu-ko/test/tramp/run.sh)。
- **PR #95（提交 `78c310c`）— XNU 补丁集 hunk 计数与 k27 顺序应用校验**：新增 [hunks.py](file:///home/xxnuo/projects/xnulinux/tests/xnu-patches/hunks.py) 与 [apply.sh](file:///home/xxnuo/projects/xnulinux/tests/xnu-patches/apply.sh)，验证全部 24 个补丁（`0001..0024`）hunk 计数正确并干净应用于 k27。
- **PR #100（提交 `f79b596`）— `XnuDisk::doSynchronize` 对接宿主机 `vfs_fsync` 与运行时 `disk_sync` 开关**：
  - 分配 `LINUX64_CALL_DISK_SYNC = 826`（[linux64_abi.h](file:///home/xxnuo/projects/xnulinux/xnu-patches/include/linux64_abi.h)，不与 823–825 冲突，ABI 保持 v7），贯通 [fki_common.c](file:///home/xxnuo/projects/xnulinux/fki-ko/fki_common.c)、[xnu_main.c](file:///home/xxnuo/projects/xnulinux/xnu-ko/xnu_main.c)、[XnuDisk.cpp](file:///home/xxnuo/projects/xnulinux/kexts/XnuDisk/XnuDisk.cpp)、[0002-linux64-host-devices.patch](file:///home/xxnuo/projects/xnulinux/xnu-patches/0002-linux64-host-devices.patch)、[0024-linux64-net-disk-opt.patch](file:///home/xxnuo/projects/xnulinux/xnu-patches/0024-linux64-net-disk-opt.patch) 与 [disk-flush.c](file:///home/xxnuo/projects/xnulinux/tests/hosted/disk-flush.c)。
  - **默认值裁决：保留 `disk_sync=1`**。A/B 实测显示开启真实 NVMe `vfs_fsync` 对 `500x4K` 小文件、`fsync`、`4K` 随机读写及顺序读写零回退，仅在显式 `F_FULLFSYNC` 引入预期的物理落盘耗时（Orin `+0.40 ms` / Thor `+1.97 ms`）；运行时写入 `disk_sync=0` 可即时关闭（`disk_sync_hits` 增量归零）。
- **PR #78 / #94 / #89（提交 `8eeb89b`、`909232b`、`455c3b8`）— CPU Metal 诊断日志、API 补全与参数透传**：在 [XnuCpuMetalPlugin.mm](file:///home/xxnuo/projects/xnulinux/gpu/xnu-cpu-metal/src/xnu-cpu-metal-bundle/XnuCpuMetalPlugin.mm)、[xnu_m2v.h](file:///home/xxnuo/projects/xnulinux/gpu/xnu-cpu-metal/src/xnu-m2v-bridge/include/xnu_m2v.h) 与 [lib.rs](file:///home/xxnuo/projects/xnulinux/gpu/xnu-cpu-metal/src/xnu-m2v-bridge/src/lib.rs) 中加入 `XNU_CPU_METAL_STDERR` 文件重定向、NoCopy 释放保活及完整 Metal 描述符/Blit 参数转发与校验单测。
- **PR #102（提交 `e346368`）— 同队列 CommandBuffer 回调按提交顺序串行化（实机裁决：`[pass-pr102]` 通过并合入）**：在 [XnuCpuMetalPlugin.mm](file:///home/xxnuo/projects/xnulinux/gpu/xnu-cpu-metal/src/xnu-cpu-metal-bundle/XnuCpuMetalPlugin.mm) 与 [test_command_buffer.mm](file:///home/xxnuo/projects/xnulinux/gpu/xnu-cpu-metal/test/test_command_buffer.mm) 中串行化回调派发。双机带桌面 `WindowServer`（Finder/Calculator/TextEdit/Activity Monitor/System Settings 多开 + `test_command_buffer` 3/3 + `test_stress_mt` 4/4 `640/640`）零崩溃、零死锁、`WindowServer` PID 不变，双机均激活含 #102 的通用 `XnuCpuMetal.bundle`。

### 17.2 单测与 PR #100 A/B 实测结果
- **本地全量单测（100% 通过）**：`xnu-ko/test/run.sh` **63/63**、`tests/scripts/run.sh` **11/11** 套件（149 项）、`gpu/xnu-drm/test/run.sh` **24/24**、`tests/xnu-patches/hunks.py` **24/24**、Python 单测（`apple-kc` 11 项含 1 项跳过、`free-kc` 5/5、`kclink` 145/145、`tools` 15/15）。
- **双机 ARM64 实机测试（全部通过）**：`tests/xnu-patches/hostcall-fp.sh` **9/9**、`xnu-ko/test/tramp/run.sh` **`tramptest: ok`**（`0/32` 向量寄存器损坏、`FPSR 0x1f`、`FPCR 0xc00000`）；Venus 实机 Metal 测试（`test_command_buffer` 3/3、`test_api_forms` 5/5、`test_refused_arguments` 4/4、`test_descriptor_fields` 5/5、`test_blit_copies` 4/4、`test_stress_mt` 4/4、`XNU_CPU_METAL_STDERR` 日志写入）双机全过。

| PR #100 A/B 指标 | Orin `disk_sync=1` | Orin `disk_sync=0` | Thor `disk_sync=1` | Thor `disk_sync=0` |
|---|---|---|---|---|
| `disk_sync_hits` 增量 | **+232** (`586->818`) | 0 (`818->818`) | **+120** (`628->748`) | 0 (`748->748`) |
| `500x4K` 小文件总耗时 | **273.6 ms** | 283.5 ms | **127.5 ms** | 128.2 ms |
| `fsync` 50x p50 | **0.106 ms** | 0.104 ms | **0.037 ms** | 0.037 ms |
| `F_FULLFSYNC` 50x p50 | **1.535 ms**（真实落盘） | 1.140 ms（无落盘） | **2.395 ms**（真实落盘） | 0.429 ms（无落盘） |
| `F_NOCACHE` 4K randR / randW | **8,681 / 5,145 IOPS** | 8,385 / 5,012 IOPS | **12,776 / 10,509 IOPS** | 11,305 / 10,540 IOPS |
| `F_NOCACHE` seqW / seqR | **1590.5 / 1704.3 MB/s** | 1198.0 / 1766.1 MB/s | 809.2–2905.3 / 3283.2 MB/s | 1470.5 / 3446.9 MB/s |

### 17.3 双机整机前后对比（BEFORE `eedcac6` vs AFTER `e346368`，`disk_sync=1` + sRGB + PR #102）

| 指标 | Orin BEFORE (`eedcac6`) | Orin AFTER (`e346368`) | Thor BEFORE (`eedcac6`) | Thor AFTER (`e346368`) |
|---|---|---|---|---|
| 硬件身份 / 静态 IP / SSH `:2222` | `LazyCat AI Pod X3` / `.77.2` / 开放 | **`LazyCat AI Pod X3` (32.09 GB) / `.77.2` / 开放** | `LazyCat AI Pod X5 T5000` / `.77.2` / 开放 | **`LazyCat AI Pod X5 T5000` (64.09 GB) / `.77.2` / 开放** |
| 网络 客体→宿主 `ping` (avg / p99) | 0.301 / 0.314 ms | **0.296 / 0.312 ms** | 0.171 / 0.194 ms | **0.180 / 0.193 ms** |
| 网络 TCP 64 MiB DL / UL | 588.5–643.3 / 111.7–163.4 MB/s | **619.69 / 148.65 MB/s** | 905.9–909.5 / 194.3–218.0 MB/s | **950.15 / 194.89 MB/s** |
| CPU int / fp64 全核 (`darwin-bench`) | 61.30 GOPS / 75.95–78.48 GF | **59.98 GOPS / 76.98 GF** | 100.5–108.9 GOPS / 118.5–123.4 GF | **107.36 GOPS / 123.52 GF** |
| RAM memcpy 全核 | 31.56 GB/s | **32.55 GB/s** | 55.94–67.12 GB/s | **112.63 GB/s** |
| 磁盘 `F_NOCACHE` seqW / seqR | 1867.3 / 1702.0 MB/s | **1816.9 / 1633.2 MB/s** | 2946.9 / 3405.6 MB/s | **2905.3 / 3385.5 MB/s** |
| 磁盘 `F_NOCACHE` 4K randR / randW | 8,521–8,743 / 5,099–5,283 | **8,195–8,681 / 4,641–5,145 IOPS** | 10,979–15,802 / 10,840 | **11,624–12,776 / 10,740 IOPS** |
| 磁盘 `500x4K` / `fsync` / `F_FULLFSYNC` | 274.2ms / 0.104ms / 1.136ms* | **274.8ms / 0.102ms / 1.514ms（落盘）** | 125.1ms / 0.035ms / 0.428ms* | **136.5ms / 0.039ms / 2.442ms（落盘）** |
| 磁盘零拷贝 SG（`hits` / `fallbacks`） | 135k–142k / 11 | **154,990 / 11 (99.99%)** | 108k / 11 | **108,872 / 11 (99.99%)** |
| 开发 `fork+exec` / `pipe` RTT | 9.911 ms / 19.90 us | **10.260 ms / 18.63 us** | 5.301 ms / 11.67–12.55 us | **5.382 ms / 12.12 us** |
| 显示 `XnuDisplay` copy mean / late | 731 us / 0 迟帧 | **713–753 us / 0 drop / 0 stall / 0 late** | 376 us / 0 迟帧 | **365–383 us / 0 drop / 0 stall / 0 late** |
| 宿主机空闲 CPU（`xnu-cpu` 合计 / 系统 id） | ~7% / 97.8% id | **~5% / 97.8% id** | ~5% / 98.9% id | **~3% / 98.5% id** |
| Selkies 编码后端与 HTTPS `:8080` | Tegra V4L2 / 200 OK | **Tegra V4L2 / 200 OK** | NVENC 4:4:4 `renderD129` / 200 OK | **NVENC 4:4:4 `renderD129` / 200 OK** |
| GPU Metal `mt` (100f) / `getBytes` | 0.220–0.355 ms/f / 2.6 ms | **0.223 ms/f / 2.6 ms** | 0.098–0.167 ms/f / 1.8–1.9 ms | **0.082–0.154 ms/f / 1.8 ms** |
| GPU Vulkan (`vk-ai-probe`) | Venus 26.3.1 / coop-mat YES | **Venus 26.3.1 / coop-mat YES (61.4 GiB)** | Venus 26.3.1 / coop-mat YES | **Venus 26.3.1 / coop-mat YES (92.15 GiB)** |

（注：`*` BEFORE 基线中 `XnuDisk::doSynchronize` 为空实现，AFTER 已接通真实宿主机 `vfs_fsync`。）

---

## 18. 方案 B：2 MiB 稀疏按需共享内存（`XPA<->HPA`）与 `XnuBalloon` 双向回收（2026-11-29）

在 `orin` 基线 `b0c4f8c` 上集成方案 B（提交 `9db2c8b`..`07457de`），以 2 MiB 稀疏按需共享内存替代静态连续大内存预留，使 Orin 64G / Thor 128G 上的 macOS 客体可用内存上限分别由 `32 GiB` / `64 GiB` 提升至 `56 GiB` / `112 GiB`，同时空闲态释放大量宿主机 `MemAvailable` 并实现 Linux 与 macOS 间的双向动态回收（`kc.bin` 统一构建 SHA256 `4e01c77a16b3ef5423ca81e6844907707e8842ce2037baf21bbffb43a7639efc`，双机原版已备份于 `/lib/firmware/xnu/kc.bin.pre-scheme-b`）。

### 18.1 架构与核心实现
- **2 MiB 稀疏 `XPA<->HPA` 与按需 physmap**（`9db2c8b`、`f615da5`、`c32233c`）：
  - 在 [linux64_abi.h](file:///home/xxnuo/projects/xnulinux/xnu-patches/include/linux64_abi.h) 与 [linux64.h](file:///home/xxnuo/projects/xnulinux/xnu-patches/include/linux64.h) 定义 4 KiB 共享头 `struct linux64_sparse_hdr`（魔数 `XSPM`）及新宿主机调用 `LINUX64_CALL_MEM_POPULATE = 827`、`LINUX64_CALL_MEM_RELEASE = 828`；[xnu_main.c](file:///home/xxnuo/projects/xnulinux/xnu-ko/xnu_main.c) 仅固定引导头与帧缓冲，其余 RAM 空间通过 `xpa_to_hpa` / `hpa_to_xpa` 映射表按 2 MiB 粒度按需映射。
  - [0025-linux64-sparse-mem.patch](file:///home/xxnuo/projects/xnulinux/xnu-patches/0025-linux64-sparse-mem.patch) 在 XNU `pmap` / `arm_vm_init` 中实现 `XPA<->HPA` 转换（含 `pmap_data.h:tte_get_ptd()` 通过 `tte_to_pa()` 转换 TTE）与 physmap L2 按需缺页填充；[xnulinux-boot.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnulinux-boot.sh) 新增 `SPARSE_MEM`、`MEM_RESERVE_MB`、`BALLOON_TARGET_MB`、`BALLOON_AUTO_SCAVENGE`、`SPARSE_POOL_CHUNKS` 参数。当 `SPARSE_MEM=0` 时，所有热路径仅单次预测未命中分支，100% 向后兼容静态连续模式。
- **三级无锁安全分配器与非 XNU CPU `xnu-memd` 守护线程**（`9db2c8b`、`130b199`、`94f1262`）：
  - 在 [xnu_main.c](file:///home/xxnuo/projects/xnulinux/xnu-ko/xnu_main.c) 与 [fki_arm64.c](file:///home/xxnuo/projects/xnulinux/fki-ko/fki_arm64.c) / [fki_common.c](file:///home/xxnuo/projects/xnulinux/fki-ko/fki_common.c) / [fki_l4h.c](file:///home/xxnuo/projects/xnulinux/fki-ko/fki_l4h.c) 实现三级分配链路：（1）O(1) 预填充 2 MiB 块池热路径，（2）不可睡眠原子分配回退，（3）固定运行在非 XNU 宿主机 CPU（CPU 0）上的 `xnu-memd` 线程异步执行阻塞式 buddy 分配/释放、非 compound 2 MiB 块拆分及闭环内存水位调控，并采用边沿触发唤醒避免无效自旋。
- **VBAR FP/SIMD 与 `no_stack_protector` 稳定性加固**（`130b199`、`aa1074d`、`94f1262`）：
  - [world.S](file:///home/xxnuo/projects/xnulinux/xnu-ko/world.S) 仅在 `CPACR_EL1.FPEN` 使能时保存/恢复 FP/SIMD 状态并正确处理 PAN；`fki_thread_wake` 与 `fki_mem_info` 切至 Linux 栈执行；所有 5 个延迟缺页/VBAR 处理函数禁用栈保护（`objdump -d xnu.o` 验证 0 处 `__stack_chk_fail` 引用）。
- **`XnuBalloon` 三阶段双向回收与只读 sysctl**（`07457de`）：
  - [0026-linux64-balloon.patch](file:///home/xxnuo/projects/xnulinux/xnu-patches/0026-linux64-balloon.patch) 在 `osfmk/vm/vm_resident.c` 实现内核态 `XnuBalloon`（仅 `sparse_mem=1` 时由 `bsd_init` 启动）：**Phase A** 自动清扫空闲 >= 4 s 的 2 MiB 块归还 Linux 并在气球未达目标时优先吸纳空闲块；**Phase B** 在宿主机内存承压时按最低占用率优先迁移已填充块内的活跃页、必要时限频触发 `consider_buffer_cache_collect(1)` + `zone_gc(ZONE_GC_TRIM)` 且异常路径零泄漏中止；**Phase C** 无触页干净泄气并通过 `guest_want_deflate` 反馈客体需求。同时在 `bsd/dev/arm64/sysctl.c` 暴露 7 项 `machdep.linux64.*` 只读 sysctl，与 `/sys/module/xnu/parameters/mem_*` 实时一致。

### 18.2 单测与双机内存/双向回收矩阵（Orin 56 GiB / Thor 112 GiB）
- **本地全量单测（100% 通过）**：`xnu-ko/test/run.sh` **66/66**（含 ASAN+UBSAN 64–66 三项稀疏内存单测，见 [test.c](file:///home/xxnuo/projects/xnulinux/xnu-ko/test/test.c)）、`tests/scripts/run.sh` **11/11** 套件（152 项，含 [xnulinux-boot.test.sh](file:///home/xxnuo/projects/xnulinux/tests/scripts/xnulinux-boot.test.sh) 32/32）、`gpu/xnu-drm/test/run.sh` **24/24**、`tests/xnu-patches/hunks.py` **26/26**、Python 单测（`apple-kc` 11 项含 1 项跳过、`free-kc` 5/5、`kclink` 145/145、`tools` 15/15）；双机 ARM64 `tests/xnu-patches/hostcall-fp.sh` **9/9** 通过。

| 验证项 | Orin 64G（`CPUS=9`，`56 GiB`） | Thor 128G（`CPUS=12`，`112 GiB`） |
|---|---|---|
| 启动 `SPARSE_MEM=1` | PASS（`NET UP 2s`，`moved=1`，0 panic） | PASS（`NET UP 2s`，`moved=7`，0 panic） |
| 客体 `hw.memsize` | `32.09 -> 56.09 GiB`（**+24 GiB**） | `64.09 -> 112.09 GiB`（**+48 GiB**） |
| Linux `MemAvailable`（刚启动 / 稳态空闲） | `48.3 GiB` / `32.9 GiB`（BEFORE `18.4 GiB`，**+14.5 至 +29.9 GiB**） | `109.1 GiB` / `93.5 GiB`（BEFORE `45.4 GiB`，**+48.1 至 +63.7 GiB**） |
| `machdep.linux64.*`（7 项 sysctl） | 全部在线，与 `/sys/module/xnu/parameters/mem_*` 同步 | 全部在线，与 `/sys/module/xnu/parameters/mem_*` 同步 |
| `xnu-memd` 绑定 CPU / `xnu-selkies` | CPU 0 / HTTPS 200 OK（`xnu-display`+`xnudrmd` 正常） | CPU 0 / HTTPS 200 OK（`xnu-display`+`xnudrmd` 正常） |
| **Test A**（客体按需增长 + Phase A 自动清扫） | 客体 +8 GiB 分配：`pop 24.4->33.7 GiB`（0 新增 miss）；释放 15s 后自动清扫 `+743 chunks`（`+1.49 GiB`） | 客体 +16 GiB 分配：`pop 23.1->40.5 GiB`（0 新增 miss）；释放 15s 后自动清扫 `+771 chunks`（`+1.54 GiB`） |
| **Test B**（手动 `balloon_target_mb` 膨泄） | `4096 MiB` `<3s` 达标（`pop -4.34 GiB`，`avail +4.36 GiB`）；重置 `-1` 后 12s 干净泄气至 `0 MiB` | `8192 MiB` `6s` 达标（`pop -10.13 GiB`，`avail +10.19 GiB`）；重置 `-1` 后干净泄气至 `0 MiB` |
| **Test C**（宿主机压力闭环回收） | 宿主机分配 14 GiB（`resv=18000`）：`bal 0->17890 MiB`，`pop -9.09 GiB`，`avail` 自 `11.7->17.0 GiB` 回弹，0 OOM/earlyoom；释放后回落 `bal=0` | 宿主机分配 48 GiB（`resv=50000`）：`bal 3200->21196 MiB`，`pop -9.67 GiB`，`avail` 自 `37.5->45.2 GiB` 回弹，0 OOM/earlyoom；释放后回落 `bal=0` |
| **Test D**（`rmmod xnu` 零泄漏卸载） | PASS（`used 29763->10060`，完整归还 `+19703 MiB`） | PASS（`used 33609->11951`，完整归还 `+21659 MiB`） |
| **Test E**（`SPARSE_MEM=0` 向后兼容） | PASS（`CPUS=4 RAM_MB=8192`，`NET UP 2s`，`ping 0.368 ms`） | PASS（`CPUS=4 RAM_MB=16384`，`NET UP 2s`，`ping 0.534 ms`） |

### 18.3 双机性能前后对比（BEFORE `b0c4f8c` 静态 32G/64G vs AFTER `SPARSE_MEM=1` 56G/112G）

| 指标 | Orin BEFORE (`32G`) | Orin AFTER (`56G`) | Thor BEFORE (`64G`) | Thor AFTER (`112G`) |
|---|---:|---:|---:|---:|
| CPU int 1T / NT (GOPS) | 6.84 / 59.93 | **6.86 / 60.77** | 9.34 / 104.29 | **9.33 / 110.63** |
| CPU fp64 1T / NT (GFLOP/s) | 8.78 / 71.76 | **8.78 / 75.68** | 10.38 / 116.18 | **10.38 / 119.26** |
| RAM memcpy 1T / NT / R+W (GB/s) | 9.65 / 27.29 / 54.57 | **9.79 / 32.53 / 65.06** | 19.82 / 61.99 / 123.99 | **19.61 / 69.05 / 138.09** |
| `F_NOCACHE` seqR / seqW (MB/s) | 1429.3 / 1783.5 | **1563.7 / 1862.1** | 3446.0 / 3269.6 | **3589.2 / 2696.7** |
| `F_NOCACHE` 4K randR / randW (IOPS) | 8383 / 5150 | 8185 / 4830 | 10824 / 10675 | **15241 / 10549** |
| `500x4K` 小文件总耗时 (ms) | 281.7 | **271.1** | 134.1 | **133.8** |
| `fsync` / `F_FULLFSYNC` p50 (ms) | 0.109 / 1.560 | **0.103 / 1.629** | 0.034 / 2.429 | **0.038 / 2.404** |
| `fork+exec` 200x (ms) | 2073.3 | 2102.2 | 1112.3 | 1194.0 |
| `pipe` RTT 5000x (ms / us) | 96.5 / 19.30 | **94.3 / 18.85** | 61.1 / 12.21 | 62.6 / 12.52 |
| `ping` avg (ms) / TCP DL / UL (MB/s) | 0.292 / 649.7 / 115.6 | **0.285 / 677.7 / 194.9** | 0.182 / 964.8 / 199.7 | **0.187 / 965.3 / 220.5** |
| `XnuDisplay` copy / wait / fence (us) | 722 / 3239 / 30 | **361 / 2551 / 31**（0 drop/stall） | 368 / 1964 / 21 | **198 / 1640 / 22**（0 drop/stall） |
| Metal `mt` 100f (ms/f) / `getBytes` (ms) | 0.409 / 3.3 | **0.194 / 3.3** | 0.180 / 2.5 | **0.206 / 2.5** |
| 宿主机空闲 CPU busy / idle (%) | 2.76% / 97.24% | **2.84% / 97.16%** | 0.97% / 99.03% | **1.34% / 98.66%** |

---

## 19. 上游 Draft PR 拆分提交、复审修整与本仓 `main` / `dev` 重组验证

### 19.1 上游 Draft PR 拆分与总览议题

- **仓库与 fork 对齐**：将本仓 `origin` 修正指向 `https://github.com/xxnuo/xnulinux-jetson.git`，将上游 fork `https://github.com/xxnuo/xnulinux.git` 克隆至 `.tmp/xnulinux-fork`，以最新 `upstream/main`（`449d055`，包含 `#113` `remote-render`、`#111` `display-srgb`、`#109` seqlock、`#78` `XNU_CPU_METAL_STDERR`、`0019-linux64-cheaper-system-calls-and-wakeups.patch`）为共同基线，将全部可上游化改动拆分为 21 个独立 `pr/*` 分支并提交为 Draft PR `#114`–`#134`（详见 [upstream-pr-prep.md](file:///home/xxnuo/projects/xnulinux/docs/upstream-pr-prep.md)）。
- **总览与测试数据议题**：在上游仓库发起 Issue [#135](https://github.com/AFK-surf/xnulinux/issues/135)，完整说明 Jetson AGX Orin 64GB 与 Jetson AGX Thor 128GB 开发测试环境、各 PR 拆分动机与依存关系、实测对比数据（含显式标注性能回退项：Orin `venus-compute` `2.13 -> 3.23 ms`、Orin APFS 4K randW `36.3k -> 18.1k`、`CPUS=11` 下 Linux I/O 饿死及 1 次 `Tegra186 WDT` 复位、Thor `SPARSE_MEM=1` 下 `F_NOCACHE seqW` `-17.5%` / `fork+exec +7.3%` / Metal `mt +14.4%` 及 `xnu-memd` 宿主空闲开销等）、排错记录与已知边界。

### 19.2 重复审查与修整（`1226685` / 4 个 PR 同步更新）

- **全量交叉核对**：比对原 `jetson`（`1226685`）与 21 个 `pr/*` 分支的全部文件及 hunk，确认本地文档/截图（`docs/jetson-orin-64g-xnulinux-worklog.md`、`docs/images/{orin,thor}-*`）、Jetson 专有脚本与调试代码（`xnu-selkies.sh`、`xnu-stream-server.c`、`xnu-thor-nvenc-shim.c`、`xnu-ai-bridge/*`、`XNUDRMD_PROBE_DMABUF`、身份伪造参数与噪音过滤表）、以及上游已合入/已有 Open PR（`#78/#89/#94/#95/#98/#100/#102/#111/#113`）均未误提交到 PR 中。
- **修正 4 处上游纯洁度问题**（同步提交至 `jetson` `1226685`、`origin`、`.tmp/xnulinux-fork`、`xxnuo/xnulinux` 与 Draft PR）：
  1. **`#132`（`7ecdbc5`）**：将 [`XnuAudioPlugIn.c`](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-audio/XnuAudioPlugIn.c) 设备名由 `"Orin HDA Audio"` 通用化为 `"XNU Hosted Audio"`，并将 [`scripts/mk-macvm-disk.sh`](file:///home/xxnuo/projects/xnulinux/scripts/mk-macvm-disk.sh) 保留 `com.apple.bluetoothd` 修复一并纳入（配对 `bt-transport-override=10` 防止 `BTAudioHALPlugin` ~305% CPU 空转）。
  2. **`#133`（`f2dc0be`）**：去除 [`xnu-sdl-viewer.c`](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-sdl-viewer.c) `--fullscreen` 帮助文本中的 `(for Orin HDMI)`，并在 PR 说明中标注 `/dev/xnu-fb` 零拷贝模式运行时依赖 `#131`。
  3. **`#129`（`8f2c788`）**：将 [`0005-safe-copied-pages-and-nvidia-uma.patch`](file:///home/xxnuo/projects/xnulinux/gpu/xnu-cpu-metal/patches/metal2vulkan/0005-safe-copied-pages-and-nvidia-uma.patch) 的 NVIDIA UMA 检测扩展为 `Orin`/`Thor`/`GB10`/`Tegra`，并通过 `hunks.py` 校验。
  4. **`#117`（`ad5ed85`）**：移除 [`scripts/vm-net-up.sh`](file:///home/xxnuo/projects/xnulinux/scripts/vm-net-up.sh) 对未上游化 `IDENTITY_FILE`（`/var/tmp/xnu-identity.conf`）的默认耦合（保留 `XNU_MAC` 环境变量），并将 PR 标题与说明对齐 `XNU_MTU` 与端口转发。
- **跨 PR 合入说明**：在 `#128`（与 `#124` 并行合并时需保留 `HC_MAX = 24 MiB`）与 `#130`（与 `#127` 合并后需在 `disk_rw_direct`/`disk_rw_sg` 补充 `sparse_x2h` XPA->HPA 转换）补充合并注意事项。

### 19.3 本仓 `main` / `dev` 分支重组与 `upstream/main` 增量审查验证

- **分支重构与默认分支调整**：
  - 将原 `jetson` 分支在本地和远程更名为 `dev`（完整保留原 80 个开发提交至 `1226685`），删除远程 `origin/jetson`，并将 GitHub 默认分支设为 `main`。
  - `main` 从 `upstream/main`（`449d055`）起按功能模块重新整理为 **29 个线性提交**（含采用上游开放 PR `#95/#98/#100/#89/#94/#102`、平台 bring-up 与 ISA 模拟、大内存与稀疏内存、I/O/网络/DRM/Metal 性能、桌面与流媒体工具、运维脚本、文档工作日志与新版 `README.md`），跟踪分支指向 `origin/main`。
- **`upstream/main`（`b180a6a..449d055`）新增改动复查与修复**：
  - **`#113` `remote-render` 合并审查与修复（`9c7ccdb`）**：沿用上游 [`gpu/xnu-m2v-remote/client.c`](file:///home/xxnuo/projects/xnulinux/gpu/xnu-m2v-remote/client.c) 时发现遗漏了原 `dev` 的 3 项环回优化（`xr_connect` `unix:` `AF_UNIX` 路径、`8 MiB` 套接字缓冲区、`xr_wait`/`xr_die` 对 `xr_read_wake` 条件变量唤醒）。已在保留上游全部修复（`serial`/`fmt`/部分行与差异页回读/断连退出）的前提下完整恢复并更新 [`gpu/xnu-m2v-remote/README.md`](file:///home/xxnuo/projects/xnulinux/gpu/xnu-m2v-remote/README.md)。
  - **构建与冒烟测试**：在 x86_64 开发宿主上通过 `bash gpu/xnu-m2v-remote/build.sh client`（`libxnu_m2v_remote.so`、`t2-remote`、`t3-remote`）、`bash gpu/xnu-m2v-remote/build.sh relay`（`xm2v-relay`）与 `server.c` `-O2 -Wall -Wextra -fsyntax-only`；`AF_UNIX` 冒烟测试验证不存在路径报错返回 `NULL`，服务端立即断开时 `xm2v_device_open` 于 `0.0001 s` 内清洁退出不卡死。
  - **`#109` seqlock 与补丁重编号核验**：验证 [`xnu-ko/xnu_main.c`](file:///home/xxnuo/projects/xnulinux/xnu-ko/xnu_main.c) `fb_fn` 末尾 8 字节 seqlock 与 [`fb2png.py`](file:///home/xxnuo/projects/xnulinux/tools/hosted/fb2png.py)（72B `4x4` 测试帧输出合法 73B PNG）、[`xnu-sdl-viewer.c`](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-sdl-viewer.c)、[`xnu-stream-server.c`](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-stream-server.c) 兼容；核对 `0019`（上游 `cheaper-system-calls`）/`0020`（`mpidr-aff2`）/`0021`（`emulate-sha3`）与原 `dev` 内容字节级一致。
  - **全量回归套件通过**：`xnu-ko/test/run.sh` **66/66**、`gpu/xnu-drm/test/run.sh` **24/24**、`tests/scripts/run.sh` 全套件（含 `ux-ops.test.sh` 27/27、`xnulinux-boot.test.sh` 32/32、`vm-xnu-rebuild.test.sh` 11/11 等）、`tests/xnu-patches/hunks.py` 与 `make -C tools/hosted all` 全部通过。
- **`dev` 与 `main` 树一致性**：`dev` 在保留 `1226685` 原 80 笔历史之上通过 `Merge upstream/main (449d055) into dev and sync with main`（`ef5e95b`）对齐，经 `git diff dev..main` 确认与 `main` 文件树 100% 一致（后续仅随本工作日志更新再同步 cherry-pick）。

---

## 20. Thor 4K 窗口拖拽卡顿、120Hz 失配与 NVDEC 关闭阻塞修复（2026-12-04）

### 20.1 根因定位

1. **Thor OpenRM `dmabuf` 无缓存页读回退化（31x）**：在 Jetson AGX Thor（`nvidia,tegra264`，OpenRM 595.78）上，`vkMapMemory` 对 Vulkan `memoryTypes[1]`（`0x7`）和 `memoryTypes[2]`（`0xf`）均映射为一致性 `MT_NORMAL`（`18.54–19.64 GB/s`，单帧 33.18 MiB 4K 读回 `1.69–1.79 ms`，20x16 MiB GPU->CPU 一致性校验 0 错误）；但 OpenRM `dma_buf_mmap` 无条件将导出的 dmabuf VMA 设为 `MT_NORMAL_NC`（实测 `0.62 GB/s`，单线程 `53.22 ms` / 4 线程 `~13.3 ms`，导致 4K 桌面空闲 `XnuDisplay: waits: pixels mean` 达 `15300–16336 us`）。
2. **`FB_HZ` 120 Hz 失配与 `awaitFrame()` 活锁**：`XnuDisplay` 默认 `120 Hz`（`8.33 ms` 预算），而 Thor HDMI 与 Selkies 均以 `60 Hz` 输出；高负载拖拽期间连续收到 `fCopyNext` 会触发 `awaitFrame()` 连续丢帧中止，进一步扩大拖拽延迟（`pixels mean` `26237 us`，`421` 次超时丢帧）。
3. **NVDEC `nvv4l2decoder` 部分流关闭死锁**：客体 Safari 打开网页触发视频解码探测并在收到 `V4L2_EVENT_SOURCE_CHANGE` 前销毁会话时，`libgstnvvideo4linux2.so` 在持有 `GST_PAD_STREAM_LOCK` 的状态下以 `usleep(10000)` 轮询 `VIDIOC_DQEVENT`，同时 `gpu/xnu-drm/xnudrmd_nvdec.c` 持 `g_sess[i].mu` 执行 `GST_STATE_NULL`、`xnudrmd_nvdec_drop_client()` 在每次 `XNUDRM_CLOSE` 遍历加锁全部槽位，最终将 `xnudrmd` 8 个 `shm_worker` 全部卡死并引发客体 `XnuDrm: host call failed (-110)` 与连接失联。
4. **宿主桌面服务 QoS 失衡**：初版 QoS 过度压低渲染 worker 优先级导致拖拽时 `WindowServer` 饥饿；随后均衡调整为关键显示/流媒体链路适度优先、render server 保持标准调度、后台调优任务让出 CPU。

### 20.2 修复改动

- **dmabuf 映射与 Venus capset 缓存（`gpu/xnu-drm/xnudrmd_virgl.c`、`gpu/xnu-drm/test/virgl.c`）**：通过 `detect_coherent_uma_dmabuf()` 识别 `nvidia,tegra264`（支持 `XNUDRMD_COHERENT_UMA=1/0` 覆盖）并结合 `virgl_renderer_resource_get_map_info()`，在 coherent UMA 下将 `PA_WC` 提升为 `WB`（严格保留 `PA_DEV`）；新增 Venus capset v0 缓存及 `XNUDRMD_SLOW_MS`（默认 `500 ms`）慢操作日志。
- **自动 `FB_HZ` 与 `awaitFrame()` 防活锁（`scripts/xnulinux-boot.sh`、`kexts/XnuDisplay/XnuDisplay.cpp`）**：`parse_xrandr_active_hz()` / `resolve_fb_hz()` 自动读取 `xrandr` 当前 `*` 刷新率，并在 `>1440p`（`>3686400` 像素）且未显式指定 `FB_HZ` 时默认设为 `60 Hz`；`XnuDisplay::awaitFrame()` 引入 `fAwaitAborts` 与 `fLastCopyDone`，禁止连续被 `newer` 打断造成扫描输出活锁（`XnuDisplay.cpp` 改动将在下次 `kc.bin` 重建后生效）。
- **NVDEC 脱离锁有界异步关闭与无锁隔离（`gpu/xnu-drm/xnudrmd_nvdec.c`、`gpu/xnu-drm/test/nvdec_unit.c`）**：引入引用计数的 `struct nvdec_cb_ctx`（`in_flight` / `drain_cv`），关闭时先在锁外发送 `FLUSH_START` + `EOS` 并交由有界异步线程执行释放（`XNUDRM_NVDEC_TEARDOWN_TIMEOUT_MS`，默认 `2000 ms`）；通过原子 `owner_client` 与 `g_active_sessions` 使 `xnudrmd_nvdec_drop_client()` 对非 NVDEC 客户端零锁跳过。
- **宿主 QoS 均衡（`scripts/xnulinux-boot.sh`、`scripts/xnu-stack.sh`、`tools/hosted/xnu-display.sh`、`tools/hosted/xnu-selkies.sh`）**：`xnudrmd`、`xnu-display`、`xnu-selkies` 设为 `CPUWeight=150` / `Nice=-2`，`virgl_render_server` 设为 `Nice=0`（`XNUDRMD_RENDERER_NICE=0`），`xnu-tune-host` 设为 `CPUWeight=20` / `Nice=10`。

### 20.3 Thor 实测与回归验证

| 验证项 | 修复前 | 修复后 |
|---|---:|---:|
| Thor 4K 空闲 `XnuDisplay: waits: pixels mean` | `15300–16336 us` | **`2890–3272 us`**（`0 skipped`） |
| Thor 4K 拖拽 `XnuDisplay: waits: pixels mean` | `26237 us`（`421` late） | **`4509 us`**（峰值 `51–55 fps`，`0 sched wake>20ms`） |
| Thor NVDEC H.264/HEVC 部分流销毁 / `drop_client` | 阻塞 `shm_worker`，`-110` 超时 | **`0.55–0.65 ms`**；非相关 `drop_client` **`0.00 ms`** |
| 单元测试与脚本套件 | — | `tests/scripts/run.sh` 全通过（`xnulinux-boot` 67/67、`ux-ops` 39/39）；`gpu/xnu-drm/test/run.sh` 24/24；`test-virgl` 17/17；Thor `test-nvdec` 全通过 |
