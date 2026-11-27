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
