# Orin 与 Thor 上游同步实测 · 2026-12-04

本次比较上游 `36c781a` 与 Jetson `c71b64a`。两台机器的在用 KC 相同，SHA-256 为 `6eca7c2de9b89c39362e445672eb9000e22df846c7c81ff7a9028c8c6aae58f1`。从 KC 文件内的 `_linux64_abi_version` 读到 `7`。先在原部署上测客体功能和离屏 GPU 性能，随后在隔离盘副本上测试新 ABI、NFS 和完整桌面。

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

## 首轮客体测试与模块构建

| 项目 | 首轮双机实测结果 | 首轮覆盖范围 |
|---|---|---|
| Metal 插件 | 在各自 macOS 客体以独立进程加载 `main` 的 arm64 插件和 bridge，沿用在用 Venus 驱动。两台均通过 render pass、browser passes、Core Image Gaussian blur。禁止文件写入时，均切换内存 shader cache 并通过 render 和 browser passes。 | 常规 Core Image 对照会同时加载系统插件并产生 Objective-C 同名类提示；禁写用例跳过该对照。系统 WindowServer 仍使用已部署插件。 |
| 4× MSAA | `main` bridge 在两台原生 NVIDIA GPU 以及三组 renderer 上均通过读回。每组均覆盖本地调用与 Unix socket，检查样本值、行距为零、padding 和哨兵。 | 验证像素与缓冲区边界。 |
| IOSurface 所需页导入 | 两机原生 Vulkan 的上游 `hostptr.c` 均通过。CPU 连续三次改写，GPU 对 buffer 和 linear image 均读回预期值。两机在用 macOS Venus 驱动均报告缺少 `VK_EXT_external_memory_host`。 | 完整 guest blob 还需配套升级 XnuDrm、xnudrmd 和 macOS Venus；保留 Jetson 的 IOSurface 回退。 |
| 4K60 HEVC Main10 | `vt-probe` 强制使用硬解。相同 3840×2160、60 fps、120 帧样片，每台跑三遍，均解出 120 帧、零失败、亮度非零。解码吞吐中位数为 Orin **49.31 fps**、Thor **130.86 fps**。 | 测的是在用解码栈，包含逐帧回读；Orin 的这条路径未达 60 fps。`dev` 的 `65da99b` 涉及 Orin 硬解与回退，后续同步应保留并单独对照。 |
| 已部署 Metal 基线 | `mt` 每轮 100 帧，三轮中位数为 Orin 0.227、Thor 0.260 ms/帧。用匹配桥接头文件重编的 `t2` 校验通过。 | 设备上原有旧 `t2` 遇到无效 sampler 枚举，丢弃其结果。 |
| FKI 与 loader | 两台均按当前 Tegra 内核头文件构建 `main` 的 `fki.ko` 和 `xnu.ko`；ARM64 hostcall FP 检查 9/9、用户态 loader 70/70。上游 FKI v5 也在两机编出模块，核对了 `fki_events` 与 `fki_chan_open` 导出。上游通道的 ASan/UBSan 用户态用例 12/12，含双向并发传输。 | 实际加载 FKI、CPU 0 事件、断线重连和空闲功耗需配套启动验证。 |
| 新 ABI 的 KC | Orin 用独立的 k27 构建目录应用 30 个补丁，生成全部 9 个本地 kext 并链接 Apple KC。四项 vtable 检查均为 0 个问题槽。候选 KC 已在双机测试目录核对 SHA-256 `1cac63a21fed13243164b70318f1ea36b07a1256e406f8b8b76c3b24bcae216d`；文件内 ABI 为 `0x4a000001`。 | 此版须和相同 ABI 的 `xnu.ko` 同时启动。 |
| 上游 NFS | 两机均沿用 Jetson 的 `kcc.py`，编出 triggers 的 2 个和 NFS 的 15 个对象。Thor 与在用 ABI 7 的构建树链接；Orin 与新构建的 `main` 链接。后者 KC 含 84 个 fileset 条目，两项 NFS 组件都存在，ABI `0x4a000001`，SHA-256 `dfac9387037397176f6f4d18ea34336afc7ce907e8a7ecb2c91d85aa1f9cde80`。 | 尚待实际挂载、数据读写及网络回归。 |

以上离屏测试和首轮客体测试均使用测试开始时的部署。随后在两台宿主上获得提权、保存启动参数与模块，并用各自原工作盘的离线副本完成下列启动和桌面对照。

## 新 ABI、NFS 与回滚

- 两台均实际加载 Jetson `xnu.ko`，从 ABI `0x4a000001` 的 KC 启动到已登录的 macOS 桌面。WindowServer、XFB2、xnudrmd、宿主到客体的网络及系统盘读写均可用。FKI 保持 Jetson 接口，纯上游 FKI v5 的通道和 CPU 0 事件仍只有构建及用户态测试结果。
- 两台均使用客体自带的 `/sbin/mount_nfs` 挂载宿主的临时 NFSv3/TCP 导出。服务器绑定客体网络接口，导出限制到 `192.168.77.2`。客体读取宿主生成的 1 MiB 随机文件并核对 SHA-256，再写回副本，宿主逐字节比较通过。测试随后卸载并移除导出。锁、NFSv4 和断线重连尚待覆盖。
- 双机首轮实启动的 KC 在链接后按 Jetson 流程把 AMFI 平台版本从 27 调整到 26，SHA-256 为 `8a39a7900c0b9c892bccf3344cc3fd9e86b3461cd9c8d8894e0575594143c177`。每次启动使用对应 KC 最终字节的 corecrypto 摘要。
- `2d5f2bb` 把上游 triggers/NFS 构建加入 Apple KC 的可选配置 `WITH_NFS=1`，默认构建保持原清单。在 Orin 独立构建目录通过该入口重建，安装目标重定向到测试目录。产物含 84 个 fileset 条目和全部 9 个本地 kext，4 项 vtable 检查通过。实际打包的 kit 通过发布归档校验，从 kit 重链接得到逐字节相同的 KC，SHA-256 为 `2d64fda49aa71aa65027a7f4ec0587ab35acd3549ec7939a505a82c2acd1cdd3`。Orin 用这份重建产物再次进入桌面并通过 NFS 双向读写。
- 在 Thor 的原 ABI 7 客体执行 `sync; sync; /sbin/shutdown -h now` 时，宿主中断响应。旧启动最后一条日志为北京时间 13:04:23 的这条命令，新启动日志始于 13:07:22。pstore 为空，无法锁定复位原因。此时尚未加载候选。之后的候选均使用盘副本，切换前先收到客体刷盘回执，再使用项目的 `stop_run` 接口结束运行。
- Thor 重启前运行中的 FKI build ID 为 `f1f9543387534d7120e1192f8a23d5b7d27bac86`，现有磁盘上的 Jetson FKI 为 `727a07f7c2538e755c434b525c4a0aa6ca81a000`。重启后候选及恢复对照均使用后者。原 XNU 模块、工作盘、启动参数、KC 和 renderer 已核对。桌面、Selkies、调优和 DRM 服务使用快照中的单元定义在 `/run` 恢复，原 APFS 数据卷已挂载，客体网络与 4K 桌面通过复测。

## WindowServer 到浏览器的桌面对照

客体在图形登录会话中运行 AppKit，用 20 秒移动一个 720×520 点的实色窗口。浏览器在 Selkies 视频元素上用 `requestVideoFrameCallback` 记录连续 10 秒的 `presentationTime` 间隔，计算 P95 并读取浏览器丢帧增量。每轮均确认客体程序完整退出、SDL viewer 映射 `/dev/xnu-fb`。Orin 使用 1920×1080、H.264 软件 x264，Thor 使用 3840×2160、H.264 NVENC，二者都设置为 60 fps。浏览器的帧统计包含重复画面，CSV 另列客体窗口移动次数。宿主 CPU 按整机 `/proc/stat` 计算忙碌比例，内存为 `/proc/meminfo` 的 `MemAvailable`，包含宿主缓存和其他进程的影响。

| 设备与配置 | 浏览器呈现间隔 P95（ms） | 客体窗口移动次数（20 秒） | 宿主 CPU（%） |
|---|---:|---:|---:|
| Orin 候选 KC，现用 renderer | 30.9 / 30.8 | 359 / 360 | 22.5 / 22.4 |
| Orin 候选 KC，上游 renderer | 29.4 / 29.2 | 359 / 365 | 46.2 / 21.6 |
| Orin 恢复原部署 | 28.9 | 369 | 42.8 |
| Thor 候选 KC，现用 renderer | 23.6 / 24.0 | 306 / 310 | 13.7 / 13.9 |
| Thor 候选 KC，上游 renderer | 24.3 / 24.3 | 306 / 305 | 14.4 / 13.8 |
| Thor 恢复原部署 | 20.3 / 20.7 | 309 / 308 | 16.6 / 14.1 |

各轮浏览器报告的丢帧增量均为 0。Orin 最终恢复后只有一轮有效对照。Thor 在宿主重启前另测得 22.3 ms，当时加载的 FKI 与恢复组不同。采样时长、间隔数及可用内存见[逐轮桌面数据](jetson-upstream-desktop-2026-12-04.csv)。

## 网络、视频解码与采用决定

客体用 curl 从宿主通过 HTTP 连续下载同一份 16 MiB 文件三次，各组末次文件的 SHA-256 校验通过。Orin 候选 KC 的三轮吞吐为 79.2 / 121.4 / 75.1 MiB/s，恢复原部署后为 217.3 / 200.0 / 210.5 MiB/s。两组中位数分别为 79.2 和 210.5 MiB/s。测试按组顺序执行，尚未交替复现，也未隔离具体改动的影响。Thor 仅测了恢复组。

4K60 HEVC Main10 硬解沿用前述逐帧回读方法。候选与恢复组各跑三轮，每轮 120 帧全部成功且亮度非零。候选与恢复组的吞吐中位数分别为 Orin 43.97 / 39.76 fps、Thor 129.15 / 132.24 fps。

保留 `WITH_NFS=1` 供显式构建，保留 Jetson 的硬解修复和两机现用 renderer。NFSv3 双向读写已通过。Orin 网络吞吐未通过性能验收，Thor 桌面呈现间隔也高于恢复组，暂缓将候选 KC 或上游 renderer 设为默认部署。
