# Jetson 相对上游的改动清单

比较基线为 `AFK-surf/xnulinux` 的 `36c781a`。本次 Jetson 代码快照为 `e992a7e`，含上游选择性集成 `1a9c387` 和 `dev` 的 `b9279ed`。`dev` 的前一提交 `4e515f9` 与原 `main` 的 `19cfdab` 文件树相同，所以此次从 `dev` 新带入的是双向剪贴板及其安装、启动和测试。

## 同步时需要保留的差异

| 范围 | Jetson 行为 | 复查入口 |
|---|---|---|
| Tegra 宿主启动 | 支持 VHE、Linux 6.8+ 的 TTBR1 窗口、2 MiB 对齐连续分配，以及无 kprobes 时的 VBAR 回退。 | `fki-ko/fki_arm64.c`、`xnu-ko/world.S`、`scripts/xnulinux-boot.sh` |
| CPU 与构建目标 | 按 MPIDR Aff2 区分多 cluster CPU。默认面向 ARMv8.2-A 构建，为 Orin 模拟缺失的 SHA3、FJCVTZS、FRINT 指令。 | `xnu-patches/0020*`、`0021*`、`scripts/free-kc/kcc.py`、`gpu/venus/build-darwin.sh` |
| 页表与缓存一致性 | 16 KiB guest 页映射 4 KiB DRM 页，大内存 physmap 支持超过 55 GiB 的 UMA。MAIR、shareability 和 GPU 写屏障与多 cluster 宿主对齐。 | `xnu-patches/0022*`、`0023*`、`0028*`，`gpu/venus/` |
| 稀疏内存与回收 | `SPARSE_MEM=1` 时按需分配 2 MiB 块，通过 balloon 回收。宿主处理 order-9 碎片及空闲块复用。 | `xnu-patches/0025*`、`0026*`、`xnu-ko/xnu_main.c` |
| Host call ABI | 版本 `0x4a000001`。私有调用按网络批收、系统盘、稀疏内存和热插盘分配在 `0x4000–0x400a`。公共 `DISK_SYNC=823`，保留上游 CHAN 编号 824。KC 和 `xnu.ko` 成对更新。 | `xnu-patches/include/linux64_abi.h`、`xnu-ko/test/test.c` |
| 存储 | 系统盘支持 O_DIRECT 分散聚集 I/O、4 KiB TRIM 和稀疏扩容。附加盘支持热插拔、独立刷盘、弹出及重新连接。 | `xnu-patches/0024*`、`0027*`、`kexts/XnuDisk/`、`tools/hosted/xnu-disk.sh` |
| 网络与身份 | 保留持久 MAC、序列号和 SoC 配置。事件驱动收包支持 64 帧批收与 MTU 9000。宿主支持固定租约、端口转发与 NetworkManager 配合。 | `kexts/XnuEthernet/`、`scripts/vm-net-up.sh`、`scripts/xnulinux-boot.sh` |
| DRM 与 GPU 通信 | mmap 共享池、并发槽、多 worker 及 ppoll fence 等待。远程渲染支持同机 Unix socket，fork 协议 `0x4a000006`，MSAA 读回校验 staging 容量。 | `fki-ko/fki_hostcall.c`、`kexts/XnuDrm/`、`gpu/xnu-drm/`、`gpu/xnu-m2v-remote/` |
| Metal 与 OpenGL | 保留 NVIDIA UMA 零拷贝、NoCopy 和 IOSurface 同步，以及 AppleMetalOpenGLRenderer 所用 SPI、drawable 与写回路径。 | `gpu/xnu-cpu-metal/`、`kexts/XnuDrm/` |
| 视频 | guest VideoToolbox 插件经 xnudrmd 使用 NVIDIA NVDEC 硬解，衔接 IOSurface 呈现。 | `gpu/xnu-video-decoder/`、`gpu/xnu-drm/`、`tools/hosted/xnu-nvdec-bridge.sh` |
| 显示与输入 | XFB2 双缓冲、脏行检测和 mmap/poll 驱动 SDL viewer。支持原生 4K、动态 HiDPI、显示热插拔、evdev 转发及活跃时 1000 Hz HID 轮询。 | `kexts/XnuDisplay/`、`kexts/XnuInput/`、`tools/hosted/xnu-sdl-viewer.c` |
| 桌面服务 | Selkies/NVENC 按 Orin、Thor 调优；CoreAudio 走 UDP，保留蓝牙服务。提供 WebDAV、sRGB 和宿主 CPU/时钟调优工具。 | `tools/hosted/`、`scripts/xnu-stack.sh`、`scripts/xnu-tune-host.sh` |
| 双向剪贴板 | `CLIP_SYNC=1` 默认启用。host 先启动同步服务，guest Aqua LaunchAgent 同步 UTF-8 文本与 PNG。新镜像在制盘时安装，已有镜像可用安装脚本。 | `tools/hosted/xnu-clip-sync.py`、`tools/hosted/xnu-clip-guest.pl`、`tools/hosted/install-clip-guest.sh`、`tests/scripts/ux-ops.test.sh` |
| 制盘、启动与发布 | 保留本地镜像内容和蓝牙配置，同时采用上游的输出目录原子发布、挂载清理、内建 FKI 识别和 `--disk`。发布归档校验使用本项目的 kext 清单。 | `scripts/mk-macvm-disk.sh`、`scripts/xnulinux-boot.sh`、`scripts/check-release-archive.py` |

## 已移植和暂缓的上游功能

- 上游的 time trap 与指针认证已移植为本地 `0029`、`0030`。同步时按补丁主题对照，`0020–0028` 已用于上述 Jetson 功能。
- EL0 中断轮询、corecrypto 最终摘要、KC 链接器的 vtable/PAC 修复、Metal 异步打开和 ANGLE/Dawn/Skia 支持已集成。再次合入相邻代码时重点复查本地网络 IRQ、DRM client 和 OpenGL/IOSurface 路径。
- FKI v4 / XnuChan、开源 NFS 客户端、直接使用 IOSurface 页、virglrenderer 升级及上游 tag 自动发布仍待单独评估。上游曾引入后又清理的 broker/agent 与 `--bundle` 按目标提交的最终文件树判断。

## 更新本清单

1. `git fetch upstream main`，用 `git log --oneline 36c781a..upstream/main` 查看本基线之后的上游提交。按主题找本地实现，尤其核对 ABI、补丁序号与配套组件。
2. 用 `git diff --name-status upstream/main HEAD` 比较两端最终文件树，用 `git diff upstream/main HEAD -- <路径>` 复查具体实现。选择性移植会保留不同提交号，单看提交祖先关系容易重复合入。
3. 每轮同步后更新基线、Jetson 快照和受影响的条目。上游已完全覆盖的功能移出差异表，有本地行为的继续写明保留部分。

上游投稿按 PR 查阅[拆分记录](upstream-pr-prep.md)，Orin、Thor 历史实测见[设备工作日志](jetson-orin-64g-xnulinux-worklog.md)。
