# Orin 与 Thor 上游同步实测 · 2026-12-04

本次比较上游 `36c781a` 与 Jetson `c71b64a`。两台机器的在用 KC 相同，SHA-256 为 `6eca7c2de9b89c39362e445672eb9000e22df846c7c81ff7a9028c8c6aae58f1`。从 KC 文件内的 `_linux64_abi_version` 读到 `7`。以下区分在用 macOS 客体内的测试，以及在同一块 GPU 上独立切换 renderer 的测试。

| 实机条件 | Orin | Thor |
|---|---:|---:|
| L4T、Linux、NVIDIA 驱动 | R39.2.1、6.8.12-1021-tegra、595.78 | R39.2.0、6.8.12-1021-tegra、595.78 |
| macOS 客体 CPU / 可见内存 | 9 核 / 56.10 GiB | 12 核 / 112.15 GiB |
| 在用 framebuffer | 1920×1080 | 3840×2160 |
| Linux 测试客户端可用 CPU | 0–2 | 0–1 |

## virglrenderer

三组均使用 process worker。仓库构建脚本指定 `1.2.0`，两台机器实际安装 `1.3.0`。候选是上游固定的 `7b0f9d6a`、Venus protocol `1.1.3` 和上游两份 virglrenderer 补丁。每次实例只加载该组的库和 render server，使用独立 Unix socket。客户端使用 Mesa Venus `26.3.1`，Vulkan 枚举出的设备分别为 NVIDIA Tegra Orin 和 NVIDIA Thor。

计算负载每次写入 1 MiB，检查全部 262144 个结果；10 次预热后，每客户端记录 1000 次提交至 fence 完成的延迟。四客户端先同步，再按首个开始至最后一个结束计算总吞吐。三种版本的六种先后次序各跑一次。表内 P95 是六轮各自 P95 的中位数，单位为微秒，吞吐单位为提交/秒。

| 机型 | renderer | 单客户端 P95 | 单客户端吞吐 | 四客户端 P95 | 四客户端总吞吐 |
|---|---|---:|---:|---:|---:|
| Orin | 1.2.0 | 643 | 3235 | 2109 | 3784 |
| Orin | 1.3.0 | 635 | 3173 | 2086 | 3940 |
| Orin | 上游候选 | 569 | 3335 | 2090 | 3867 |
| Thor | 1.2.0 | 284 | 7779 | 1235 | 6240 |
| Thor | 1.3.0 | 251 | 7657 | 1257 | 6173 |
| Thor | 上游候选 | 225 | 8590 | 1291 | 6180 |

六轮中，Orin 四客户端 P95 的范围为现用版 1915–2259 µs、候选版 1941–2149 µs。Thor 分别为 1122–1366 µs 和 1113–1453 µs。两台原生驱动都支持 `VK_KHR_maintenance8`；通过 Mesa 26.3.1，只有候选 renderer 向客户端暴露该扩展。Ubuntu 自带的 Mesa 25.2.8 搭配候选仍看不到它。

渲染对照使用 `main` 的 release 版 metal2vulkan bridge 及 `gpu/xnu-m2v-remote/t2.c`，在 Linux Venus 进程内传入同一个 `t2.metallib`。每轮先校验 GPU 输出，再渲染 4000 帧，每帧 100 次 draw。每个版本先使用独立的空缓存目录，再以相同目录启动新进程。下表为各轮平均帧耗时的中位数，单位 ms/帧；首轮帧耗时不含创建设备和管线。相同工作量下的客户端 CPU 时间、峰值 RSS 和每轮明细见[原始分轮指标](jetson-upstream-hardware-2026-12-04.csv)。

| 机型 | 1.2.0 首轮 / 热缓存 | 实机 1.3.0 首轮 / 热缓存 | 上游候选首轮 / 热缓存 |
|---|---:|---:|---:|
| Orin | 0.416 / 0.416 | 0.407 / 0.427 | 0.405 / 0.431 |
| Thor | 0.273 / 0.283 | 0.277 / 0.263 | 0.255 / 0.271 |

**建议保留候选继续整机验收，暂缓切换默认版本。** 候选在两机单客户端计算中的中位 P95 均有改善。Orin 的四客户端总吞吐较现用版低 1.9%，Thor 的热缓存渲染帧耗时高约 3%；这些差异在六轮波动范围内，尚不足以保证端到端性能持平。此次离屏渲染不经过 WindowServer 合成、XFB2 扫描输出或 Selkies 编码。

## macOS 客体、模块和 KC

| 项目 | 双机实测结果 | 验收边界 |
|---|---|---|
| Metal 插件 | 在各自 macOS 客体以独立进程加载 `main` 的 arm64 插件和 bridge，沿用在用 Venus 驱动。两台均通过 render pass、browser passes、Core Image Gaussian blur。禁止文件写入时，均切换内存 shader cache 并通过 render 和 browser passes。 | 常规 Core Image 对照会同时加载系统插件并产生 Objective-C 同名类提示；禁写用例跳过该对照。系统 WindowServer 仍使用已部署插件。 |
| 4× MSAA | `main` bridge 在两台原生 NVIDIA GPU 以及三组 renderer 上均通过读回。每组均覆盖本地调用与 Unix socket，检查样本值、行距为零、padding 和哨兵。 | 验证像素与缓冲区边界。 |
| IOSurface 所需页导入 | 两机原生 Vulkan 的上游 `hostptr.c` 均通过。CPU 连续三次改写，GPU 对 buffer 和 linear image 均读回预期值。两机在用 macOS Venus 驱动均报告缺少 `VK_EXT_external_memory_host`。 | 完整 guest blob 还需配套升级 XnuDrm、xnudrmd 和 macOS Venus；保留 Jetson 的 IOSurface 回退。 |
| 4K60 HEVC Main10 | `vt-probe` 强制使用硬解。相同 3840×2160、60 fps、120 帧样片，每台跑三遍，均解出 120 帧、零失败、亮度非零。解码吞吐中位数为 Orin **49.31 fps**、Thor **130.86 fps**。 | 测的是在用解码栈，包含逐帧回读；Orin 的这条路径未达 60 fps。`dev` 的 `65da99b` 涉及 Orin 硬解与回退，后续同步应保留并单独对照。 |
| 已部署 Metal 基线 | `mt` 每轮 100 帧，三轮中位数为 Orin 0.227、Thor 0.260 ms/帧。用匹配桥接头文件重编的 `t2` 校验通过。 | 设备上原有旧 `t2` 遇到无效 sampler 枚举，丢弃其结果。 |
| FKI 与 loader | 两台均按当前 Tegra 内核头文件构建 `main` 的 `fki.ko` 和 `xnu.ko`；ARM64 hostcall FP 检查 9/9、用户态 loader 70/70。上游 FKI v5 也在两机编出模块，核对了 `fki_events` 与 `fki_chan_open` 导出。上游通道的 ASan/UBSan 用户态用例 12/12，含双向并发传输。 | 实际加载 FKI、CPU 0 事件、断线重连和空闲功耗需配套启动验证。 |
| 新 ABI 的 KC | Orin 用独立的 k27 构建目录应用 30 个补丁，生成全部 9 个本地 kext 并链接 Apple KC。四项 vtable 检查均为 0 个问题槽。候选 KC 已在双机测试目录核对 SHA-256 `1cac63a21fed13243164b70318f1ea36b07a1256e406f8b8b76c3b24bcae216d`；文件内 ABI 为 `0x4a000001`。 | 此版须和相同 ABI 的 `xnu.ko` 同时启动。 |
| 上游 NFS | 两机均沿用 Jetson 的 `kcc.py`，编出 triggers 的 2 个和 NFS 的 15 个对象。Thor 与在用 ABI 7 的构建树链接；Orin 与新构建的 `main` 链接。后者 KC 含 84 个 fileset 条目，两项 NFS 组件都存在，ABI `0x4a000001`，SHA-256 `dfac9387037397176f6f4d18ea34336afc7ce907e8a7ecb2c91d85aa1f9cde80`。 | 尚待实际挂载、数据读写及网络回归。 |

测试期间两台在用 `xnudrmd` 服务继续运行。在用 KC、系统 Metal 插件及宿主 virglrenderer 均未替换。切换整套 KC/模块需要宿主机提权，实测 SSH 账号执行 `sudo -n true` 在两台均提示需要密码。因此本轮的客体功能结果使用在用内核，整套候选仍待冷启动、桌面帧时间和网络/NFS 对照。
