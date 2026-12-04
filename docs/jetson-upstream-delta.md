# Jetson 相对上游的改动清单

上游基线为 `AFK-surf/xnulinux` 的 `36c781a`。Jetson `main` 在 `e992a7e` 合入 `dev` 的双向剪贴板，在 `41e9303` 合入 `65da99b` 的 Orin HEVC 修复和 Metal 日志调整。`c4f7d00` 同步了 PureDarwin 制盘的错误输出。

## 当前实机部署基线（2026-12-04）

Orin 和 Thor 继续运行各自已恢复的 ABI 7 KC、配套 `xnu.ko` 和 virglrenderer `1.3.0`。后续评估候选版本时，以这套实机配置为对照。先在同一设备交替复测 Orin 的 16 MiB HTTP 下载吞吐和 Thor 的 4K 桌面呈现间隔 P95，再决定是否替换对应设备的默认部署。比较时一次只切换一项，KC 与其配套模块作为一组。具体测量值及 Thor 的 FKI 版本见[双机实测记录](jetson-upstream-hardware-2026-12-04.md)。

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
| DRM 与 GPU 通信 | mmap 共享池、并发槽、多 worker 及 ppoll fence 等待；Thor（`nvidia,tegra264`）coherent UMA dmabuf `PA_WC -> WB` 映射提升、Venus capset v0 缓存及 `XNUDRMD_SLOW_MS` 日志。远程渲染支持同机 Unix socket，fork 协议 `0x4a000006`，MSAA 读回校验 staging 容量。 | `fki-ko/fki_hostcall.c`、`kexts/XnuDrm/`、`gpu/xnu-drm/`、`gpu/xnu-m2v-remote/` |
| Metal 与 OpenGL | 保留 NVIDIA UMA 零拷贝、NoCopy 和 IOSurface 同步，以及 AppleMetalOpenGLRenderer 所用 SPI、drawable 与写回路径。 | `gpu/xnu-cpu-metal/`、`kexts/XnuDrm/` |
| 视频 | guest VideoToolbox 插件经 xnudrmd 使用 NVIDIA NVDEC 硬解，衔接 IOSurface 呈现。`65da99b` 保留 Orin HEVC 修复；`xnudrmd_nvdec` 采用 `FLUSH_START` + 脱离锁有界异步关闭（`XNUDRM_NVDEC_TEARDOWN_TIMEOUT_MS`）与无锁 `owner_client` `drop_client` 隔离，避免 `nvv4l2decoder` 阻塞 `shm_worker`。 | `gpu/xnu-video-decoder/`、`gpu/xnu-drm/`、`tools/hosted/xnu-nvdec-bridge.sh` |
| 显示与输入 | XFB2 双缓冲、脏行检测和 mmap/poll 驱动 SDL viewer。支持原生 4K、动态 HiDPI、显示热插拔、evdev 转发及活跃时 1000 Hz HID 轮询；`xnulinux-boot.sh` 按 `xrandr` 自动识别刷新率并在 >1440p 默认 60 Hz，`XnuDisplay::awaitFrame()` 防止连续重帧中断活锁。 | `kexts/XnuDisplay/`、`kexts/XnuInput/`、`tools/hosted/xnu-sdl-viewer.c`、`scripts/xnulinux-boot.sh` |
| 桌面服务 | Selkies/NVENC 按 Orin、Thor 调优；CoreAudio 走 UDP，保留蓝牙服务；宿主 QoS 均衡（`xnudrmd` / `xnu-display` / `xnu-selkies` `CPUWeight=150` `Nice=-2`、`virgl_render_server` `Nice=0`、`xnu-tune-host` `CPUWeight=20` `Nice=10`）。 | `tools/hosted/`、`scripts/xnu-stack.sh`、`scripts/xnu-tune-host.sh` |
| 双向剪贴板 | `CLIP_SYNC=1` 默认启用。host 先启动同步服务，guest Aqua LaunchAgent 同步 UTF-8 文本与 PNG。新镜像在制盘时安装，已有镜像可用安装脚本。 | `tools/hosted/xnu-clip-sync.py`、`tools/hosted/xnu-clip-guest.pl`、`tools/hosted/install-clip-guest.sh`、`tests/scripts/ux-ops.test.sh` |
| 制盘、启动与发布 | 保留本地镜像内容和蓝牙配置，同时采用上游的输出目录原子发布、挂载清理、内建 FKI 识别和 `--disk`。发布归档校验使用本项目的 kext 清单。 | `scripts/mk-macvm-disk.sh`、`scripts/xnulinux-boot.sh`、`scripts/check-release-archive.py` |

## 已移植和暂缓的上游功能

- 上游的 time trap 与指针认证已移植为本地 `0029`、`0030`。同步时按补丁主题对照，`0020–0028` 已用于上述 Jetson 功能。
- EL0 中断轮询、corecrypto 最终摘要、KC 链接器的 vtable/PAC 修复、Metal 异步打开和 ANGLE/Dawn/Skia 支持已集成。再次合入相邻代码时重点复查本地网络 IRQ、DRM client 和 OpenGL/IOSurface 路径。

### 未采纳部分的复审（上游 `36c781a`，Jetson `4736753`）

| 顺序 | 上游改动 | 建议与依据 |
|---|---|---|
| 1 | 离线制盘及清理 `806a32d`、`db20899`、`5699502`、`4a9ff2d` | `c4f7d00` 已同步两个 PureDarwin 脚本的 `hdiutil` stderr 修正，两文件与上游逐字节一致。macOS 制盘保留蓝牙策略和剪贴板 LaunchAgent。离线工厂的历史接口无需重引。 |
| 2 | FKI 边界整理 `e2d99dd` | 单独评估移除 `CONFIG_L4H` 后端，Jetson 使用 `fki_arm64`。保留 VHE、VBAR、稀疏内存及 Jetson 自己的仓库约定。上游 CI 禁止全仓出现 L4H 名称，会连历史文档一起检查，可与运行时代码分开处理。 |
| 3 | 字节通道 `7efcad2`、`43a7b5a`、`150fb6c` | 优先采用上游通道、断线重连、EOF 和测试，同时移植 CPU 0 事件与控制台消费者。公共 CHAN=824 已预留。上游最终 `FKI_VERSION=5`，本地为 3；`xnu.ko` 要求精确匹配。对照实际接口选择 fork 兼容版本，配套验证 built-in FKI 和模块。保留宿主 hostcall 共享池、网络 IRQ 及 Linux 上下文刷盘。 |
| 4 | 开源网络和 NFS `de1e95e`、`8286d34` | Apple KC 可用 `WITH_NFS=1 scripts/vm-xnu-rebuild.sh` 加入上游固定版本的 triggers 和 NFS，保留 Jetson `kcc.py` 的指令集设置。两机均已完成 NFSv3 挂载和双向读写。Orin 的 16 MiB HTTP 下载吞吐中位数在候选 KC 下为 79.2 MiB/s，恢复原部署后为 210.5 MiB/s。网络性能验收未通过，原因待交替复测，暂缓默认部署候选 KC。free-KC 的 IONetworkingFamily、corecrypto KPI 和打包仍需配套审查。free-KC 清单还引用 XnuChan、XnuEthernet，故排在通道之后。保留 Jetson 编译目标、持久 MAC 和批量 RX。分别验证 free-KC 和 Apple KC 的链接、启动及 NFS 读写。上游末态已移除配套 `mount_nfs` 工具。 |
| 5 | 发布工作流 `ecdf8e5` | 归档校验已移植。同步 `KERNELCACHE_SHA256`、构建产物及复用工作流，按实际 native kext 清单校验。先在手动构建中检查归档，之后再启用 `v*` tag 自动发布。 |
| 6 | virglrenderer `7c846a3` | 暂缓切换默认值。仓库构建版本是 `1.2.0`，双机部署为 `1.3.0`。上游 `7b0f9d6a` 配 Venus protocol `1.1.3` 可暴露 `VK_KHR_maintenance8`。Thor 同一 KC 下的桌面呈现间隔 P95 由 23.6–24.0 ms 变为 24.3 ms；Orin 首轮宿主 CPU 开销波动较大。保留 process worker。 |
| 7 | IOSurface 原页导入 `dc59f5a` | 采用上游 guest blob、页面持有期和纹理导入测试。能力、对齐、格式或 plane 不满足时回到本地路径。保留 `XNUDRM_MAX_MSG=20 MiB`（上游 8 MiB）、16K/4K 映射、GPU 写回和远程 staging。验证 OpenGL、NVDEC 多平面、MSAA、释放后重用和 4K 显示。 |
| — | `8356360`、`157c7e6`、`39a75ea` 与后续清理 `4a9ff2d` | `--disk` 已移植。上游末态不再提供 `--bundle`、broker/agent 和会话启动链；跳过这些中间实现。保留本地桌面、音频和运维工具。 |

性能比较以 Orin、Thor 各自当前 `main` 为基线，在同一设备、镜像、驱动、时钟和分辨率下交替运行基线与候选。通道测空闲 CPU、唤醒延迟和网络吞吐；NFS 同时复测已有批收网络；GPU 分冷、热缓存，记录帧时间 P95、吞吐、CPU 和内存占用。用重复基线估计波动；任一机型出现可重复退化时保留现有默认路径。双机测试条件、候选 renderer 的对照数据及待验收项见 [2026-12-04 实机记录](jetson-upstream-hardware-2026-12-04.md)。

## 更新本清单

1. `git fetch upstream main`，用 `git log --oneline 36c781a..upstream/main` 查看本基线之后的上游提交。按主题找本地实现，尤其核对 ABI、补丁序号与配套组件。
2. 用 `git diff --name-status upstream/main HEAD` 比较两端最终文件树，用 `git diff upstream/main HEAD -- <路径>` 复查具体实现。选择性移植会保留不同提交号，单看提交祖先关系容易重复合入。
3. 每轮同步后更新基线、Jetson 快照和受影响的条目。上游已完全覆盖的功能移出差异表，有本地行为的继续写明保留部分。

上游投稿按 PR 查阅[拆分记录](upstream-pr-prep.md)，Orin、Thor 历史实测见[设备工作日志](jetson-orin-64g-xnulinux-worklog.md)。
