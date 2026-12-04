<!-- SPDX-License-Identifier: GPL-2.0-only -->
# macOS 客体磁盘镜像裁剪与极限压缩研究记录

本文记录针对 LazyCat AI Pod X3（Jetson AGX Orin 64GB，主机 `gpu`）与 X5（Jetson AGX Thor 128GB）固定硬件整合分发场景，对 macOS 27.2.1（26B131）客体系统镜像 `mac.img` 进行无损可用前提下的签名安全裁剪、多档压缩矩阵对比、X3 Orin 实机冷缓存稀疏解压测试、带 GPU 桌面启动验证及最终换装上线全过程。

## 1. 目标、约束与基线参数

- **核心约束**：压缩率尽可能高以缩小分发包体积，同时**解压侧的资源消耗必须保证 X3 Orin（12 核 Cortex-A78AE，61 GiB 系统内存）轻松承受**（高内存消耗的压缩侧在构建机或空闲 Orin 上离线完成即可，解压侧内存与 CPU 开销必须受控）。
- **原始基线镜像参数**（`gpu:/home/nvidia/projects/xnulinux-orin-r39.2.1/guest-inputs/`）：
  - `MACOS=27.2.1`（Build `26B131`）
  - `ROOT_UUID=64E13137-B8FA-45D7-98B7-A5CBE5F88651`
  - `BOOT_UUID=FC50F94F-5F12-455A-B393-74F5964C22F7`
  - 逻辑长度：`50,000,000,000` 字节（`46.57 GiB`，97,656,250 个 512B 扇区）
  - 原始宿主稀疏占用：`28 GiB`（`mac.orig.img` 审计实测 `29G` 归档前含日常写入 `38G`）
  - 原始 `mac.img` SHA-256：`bb505fae45a20f33580d73af774c4058f1c6ff017930d0c8cb66829f56c5d062`
  - 原始直接压缩基线（`tm` 上 `hosted-disk/mac.img | zstd -19 -T0`）：**`22,344,637,295 B`（`20.81 GiB`）**，耗时 `959.65s`。

## 2. 体积瓶颈诊断（为什么原始 `mac.img` 压不到位）

1. **并非磁盘加密所致**：经客体内外实测，`FileVault: No`（磁盘未启用 APFS 加密）。
2. **GPT 三分区结构与非零分布**：
   - `p1_ISC`（sectors `40..1024039`，`500.0 MiB`）：非零 **`8.0 MiB`**，仅含 `iSCPreboot` / `xART` / `Hardware`，极小。
   - `p2_APFS`（sectors `1024040..87170527`，`42,063.7 MiB`）：原始非零 **`27,536.0 MiB`**，含：
     - `Preboot` 中的离线安装包/镜像副本：`rosetta.dmg`（`6.0G`）、`os.dmg`（`2.7G`）、`os.clone.dmg`（`2.7G`）、`app.dmg`（`52M`），共约 **`11.5 GiB`**。由于 `mk-macvm-disk.sh` 已将 OS Cryptex 解包至 `Preboot/Cryptexes/OS` 并将运行期必要文件合并进 `Macintosh HD`，这些 `.dmg` 镜像副本在运行时不被挂载使用。其中 **Rosetta 2（`rosetta.dmg`）在当前 Linux `fki`/`xnu` 宿主方案中本来就不受支持**：XNU 运行于 ARM64 EL1/EL0 硬件指令执行路径，Apple 未授权且宿主机内核不提供 Rosetta TSO/JIT（`x86_64` 二进制翻译所需的苹果专属硬件内存模型/GTE/JIT 权限与启动注入链）支持，属于纯死重。
     - APFS 容器内 `Recovery` 卷（原 `1.48 GB`）与根卷系统内部大量非代码资产（模板、多语种 `LinguisticData`、高码率壁纸视频、内核 KDK/扩展、Siri/TTS 资产等）。
   - `p3_Recovery`（sectors `87170528..97656215`，`5,120.0 MiB`）：原始非零 **`1,420.0 MiB`**（Apple Silicon Recovery 分区），`xnulinux` 引导链路直接加载宿主机 `/lib/firmware/xnu/kc.bin`，从不使用 `p3_Recovery`。
3. **APFS 根卷快照锁块（关键发现）**：
   - 删除 `/System/...` 下数 GB 文件后，`df -h /` 的 `iused` 从 `487k` 降至 `367k`，但 `Used` 仍停留在 `13 GiB`。
   - 排查发现根 APFS 卷存在系统更新快照 `CED03C64-45D4-4D12-B080-AB3729131DC1`（`com.apple.os.update-5EAEB3CC027918533FF72C50AB959F1FB19B7F17D4D1B9C09329E5C04E193F54`，`Purgeable: No`），锁定了所有已删除文件的数据块。删掉该快照并释放空间后，`Used` 从 **`13 GiB` 直接降至 `8.1 GiB`**（注：清空 `p3_Recovery` 后 guest 内卷号由 `/dev/disk3s1` 变为 `/dev/disk2s1`，因此须使用 `df /` 动态解析设备节点）。
4. **APFS 透明压缩（`UF_COMPRESSED` / LZFSE）阻塞二次压缩**：
   - 在 `tm` 挂载克隆的只读统计显示：`Macintosh HD` 内 162,345 个文件带 `UF_COMPRESSED` 标志（逻辑 `17.03 GB` -> 盘上 LZFSE `8.02 GB`）；`Preboot/Cryptexes` 内 6,225 个文件带 `UF_COMPRESSED`（逻辑 `7.71 GB` -> 盘上 `2.72 GB`）。
   - 合计 **`10.74 GB` 按 64 KiB 独立分块压缩的高熵 LZFSE 块**无法在 `zstd`/`xz` 阶段进行跨文件与大窗口去重，这是 Tier 1 清理后镜像仍停留在 `12.82 GiB` 的根本原因。

## 3. Option A 分层裁剪方案与实测结果

在 `gpu` 上基于原只读 `mac.img` 克隆出工作镜像（全程保持原 `mac.img` 与 `mac-work.img` 隔离，使用独立 `test-*` 状态文件、headless `GPU=off`、`CPUS=4`、`RAM_MB=12288` 安全上限及 `STOP_GRACEFUL_HALT=0` 安全停机），按以下分级完成裁剪并审计：

### 3.1 分层清理明细

- **Tier 1（无风险冗余删除与空白清零）**：
  - 删除 `/System/Volumes/Preboot/**/*.dmg`（`rosetta.dmg`、`os.dmg`、`os.clone.dmg`、`app.dmg`）。
  - 动态定位并挂载容器内 APFS `Recovery` 卷，清空内容后卸载。
  - 清空 `/System/Volumes/Data/private/var/{vm,log,folders}/*` 与 `/System/Volumes/Data/Library/Caches/*`。
- **Tier 2（签名安全的大体积系统非运行核心资产裁剪，经 `df` / `firmlinks` 校验）**：
  - 核查 `/usr/share/firmlinks` 确认 `/System/Library/Templates/Data`（`829M`）不在 firmlink 列表中，予以移除。
  - `/System/Library/LinguisticData`（`812M` -> 约 `330M`）：保留 `en`、`zh`、`Latn`、`Info.plist`、`_CodeSignature`、`RequiredAssets_{en,zh,zh-Hans,zh-Hant,yue-Hant,root}.bundle`，删除其余语种包及 `/usr/share/tokenizer/ja/matrix.bin`（`68M`）。
  - `/System/Library/Desktop Pictures`（`521M` -> 约 `20M`）与 `/System/Library/Wallpapers`（`108M` -> 约 `16M`）：仅保留 `Sonoma.heic`、`Solid Colors`、`.orderedPictures.plist`、`Monterey Graphic.madesktop`，删除其余壁纸与 `Golden Gate.mov`（`92M`）。
  - 宿主机直启下客体不使用的内核/Kext/固件目录：`/System/Library/Kernels`（`118M`）、`/usr/standalone`（`154M`）、`/System/Library/Extensions`（`337M`）、`/System/Library/Isp`（`49M`）、`/System/Volumes/Data/private/var/db/KernelExtensionManagement`（`78M`）、`/System/Volumes/Data/private/var/db/uuidtext`（`225M`）。
  - 语音助理与冗余 TTS：`/System/Library/Assistant`（`261M`）、`/System/Library/SpeechBase`（`42M`）、`/System/Library/Speech/*`。
  - 未使用 `/System/Applications`（`637M` -> `184M`）：保留 `Utilities/`（含 `Terminal.app`）、`App Store.app`、`Apps.app`、`Automator.app`、`Calculator.app`、`Calendar.app`、`Clock.app`、`Contacts.app`、`Dictionary.app`、`Font Book.app`、`Image Capture.app`、`Mail.app`、`Messages.app`、`Mission Control.app`、`Notes.app`、`Passwords.app`、`Photos.app`、`Preview.app`、`QuickTime Player.app`、`Reminders.app`、`Shortcuts.app`、`System Settings.app`、`TextEdit.app`、`Time Machine.app`（及 Preboot Cryptex 内的 `Safari.app`）；移除 `Music.app`、`TV.app`、`Podcasts.app`、`Books.app`、`News.app`、`Stocks.app`、`Home.app`、`Freeform.app`、`Maps.app`、`Chess.app`、`FaceTime.app`、`Photo Booth.app`、`VoiceMemos.app`、`Tips.app`、`Stickies.app`、`Weather.app`、`Journal.app`、`Games.app`、`Image Playground.app`、`FindMy.app`、`Siri.app`、`Siri AI.app`、`iPhone Mirroring.app`、`Phone.app`。
  - 大体积框架中的**纯非代码资产**（`MediaAnalysis`、`CoreRE`、`VisualLookUp`、`EmbeddingCore`、`CVNLP`、`CoreSceneUnderstanding`、`TextToSpeechMauiSupport`、`VisionCore`、`CoreHandwriting`、`TextRecognition`、`VoiceServices`、`AvatarKitContent`、`CoreUSDEdit`、`VideoProcessing`、`Slideshows`、`SiriSetup`、`ToneLibrary`、`AppleDepth`、`SiriUI`、`SpotlightResources`、`Vision`、`CreateML`、`CreateMLComponents`、`SoundAnalysis`）：仅清理 `*.mlmodelc`、`*.mlmodelc.bundle`、`TTSResources`、`Models`、`Ringtones`、`AlertTones`、`*.espresso.*`、`*.weights*`、`*.bnns*`、`*.usdz`、`*.mov`、`*.caf`、`*.aiff`、`*.m4a`、`*.exr`、`*.mil`、`*.cmlcp` 等数据权重/媒体文件，**严禁删除任何 Mach-O 二进制、`.dylib`、`.metallib` 或 `Info.plist`**（`XnuCpuMetal.bundle` 已验证带 `adhoc` 签名，保持不 strip）。
  - `/System/Library/AssetsV2` 中未用预下载 Siri/TTS/ASR/Search 资产（`UAF_Siri_TextToSpeech` `457M`、`UAF_LinguisticData` `339M`、`TTSAXResourceModelAssets` `96M`、`UAF_SearchQueryUnderstanding` `88M`、`UAF_Siri_UnderstandingASRHammer` `38M`、`UAF_Siri_Understanding` `1.2M`）以及 `/System/Volumes/Data/Users/xnu/Library/Caches/*`、`Containers/*/Data/Library/Caches/*`。
- **删除 APFS 根快照与分块清零**：
  - 使用 `diskutil apfs deleteSnapshot "$(df / | awk 'NR==2{print $1}')" -uuid CED03C64-45D4-4D12-B080-AB3729131DC1` 删除快照，等待 15s 后台块回收。
  - 以 `2 GiB` 分块 + 块间 `sync` 在 `/System/Volumes/Data/.zf.*` 执行全盘空闲区写零，防止单次大写入触发客体缓存/自旋锁超时。
  - 宿主机侧归零 `p3_Recovery`（`dd ... bs=512 seek=87170528 count=10485688 conv=notrunc`）并执行 `fallocate --dig-holes`。

### 3.2 镜像内部及宿主机体积对比

| 阶段 | `/` 已用 | `Preboot` 已用 | `Data` 已用 | 宿主稀疏体积 (`du -sh`) | `p2_APFS` 非零字节（4 MiB 扫描） | `p3_Recovery` 非零 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 原始基线 `mac.img` | `13 GiB` | `11 GiB` | `1.1 GiB` | `28 GiB` | `27,536.0 MiB` | `1,420.0 MiB` |
| Tier 1 后（`tm` + `gpu` 对齐） | `13 GiB` | `2.6 GiB` | `1.7~3.3 GiB` | `18~22 GiB` | `17,476.0~18,280.0 MiB` | `0.0 MiB` |
| **Option A（含删快照+填零+打洞）** | **`8.1 GiB`** | **`2.6 GiB`** | **`2.8 GiB`** | **`14 GiB`** | **`17,119.7 MiB`** | **`0.0 MiB`** |

- 最终 `mac-slim.img` 审计结果：`p1_ISC = 8.0 MiB`，`p2_APFS = 17,119.7 MiB`，`p3_Recovery = 0.0 MiB`，SHA-256 = `2a3b4874ccb1cc26f2603170c59563d9e4af8f154921e9c5c0177cbdd23c35b0`。

## 4. 压缩矩阵与 X3 Orin 冷缓存稀疏解压实测

在 `gpu`（卸载 `xnu`/`fki`，12 核 Cortex-A78AE，61 GiB RAM 可用）上顺序测试 4 组高压缩参数（均限制线程与内存防 OOM）：

### 4.1 压缩产物对比（`zstd v1.5.5` / `xz 5.4.5`）

| 压缩方案 | 归档精确字节 | 体积 (`GiB`) | 较基线 (`20.81 GiB`) 缩减 | 压缩耗时 | CPU 利用率 | 压缩峰值内存 (`maxrss`) |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 基线未裁剪 `zstd -19 -T0`（`tm`） | `22,344,637,295 B` | `20.810 GiB` | — | `959.65s` | — | — |
| Tier 1 `zstd -19 -T0`（`tm`） | `13,768,610,249 B` | `12.823 GiB` | `-38.4%` | `744.59s` | — | — |
| Option A + `zstd -19 -T8` | `10,220,596,528 B` | `9.519 GiB` | `-54.3%` | `1310.71s` | `642%` | `1,357,168 KiB`（`1.29 GiB`） |
| Option A + `zstd -19 --long=27 -T8` | `9,871,869,562 B` | `9.194 GiB` | `-55.8%` | `1678.03s` | `616%` | `2,013,876 KiB`（`1.92 GiB`） |
| **Option A + `zstd --ultra -22 --long=27 -T4`** | **`9,803,193,407 B`** | **`9.130 GiB`** | **`-56.1%`** | `3300.79s` | `337%` | `8,619,416 KiB`（`8.22 GiB`） |
| Option A + `xz -6 -T8 --memlimit-compress=8GiB` | `10,059,184,752 B` | `9.368 GiB` | `-55.0%` | `1184.05s` | `756%` | `1,349,816 KiB`（`1.29 GiB`） |

### 4.2 X3 Orin 端冷缓存稀疏解压实测

每次解压前均执行 `sync && echo 3 > /proc/sys/vm/drop_caches`，通过管道流式稀疏还原 `...| dd of=... bs=4M conv=sparse status=none`，还原后逐字节计算全盘 SHA-256：

| 解压命令 | 解压耗时 | CPU 占用 | 峰值内存 (`maxrss`) | 还原稀疏体积 (`du -sh`) | SHA-256 精确一致 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`zstd -d -c`（`--long=27` 窗口 128 MiB）** | **`314.13s`** | **`34%`**（单核约 1/3） | **`135,544 KiB`（`132.4 MiB`）** | `15G` | `True` |
| `xz -d -T0 -c`（`--memlimit` 默认） | `177.95s` | `382%`（约 4 核） | `1,004,948 KiB`（`981.4 MiB`） | `15G` | `True` |

**选型结论**：
- 最终采用 **`zstd --ultra -22 --long=27`** 归档产物（`9,803,193,407 B` / `9.130 GiB`；日常离线重建镜像包若追求构建速度也可选 `zstd -19 --long=27`，仅大 `65 MiB` 而压缩时间减半）。
- 两者共享 `128 MiB` 解压窗口，X3 Orin 解压仅占 **`132.4 MiB` 内存和 `34%` 单核 CPU**，不会对宿主机带来内存压力；同时 `--long=27` 的压缩率已经反超 `xz -6` 约 `244 MiB`。

## 5. Tier 3（解除 APFS `UF_COMPRESSED`）A/B 收益与工程限制

### 5.1 样本 A/B 实测潜力

在 `gpu` 客体内抽取两组典型 `UF_COMPRESSED` 目录通过 `tar` 流式传回宿主机对比（未修改原文件）：

| 样本 | APFS 盘上 (`UF_COMPRESSED`) | 逻辑未压缩 tar | `zstd -19 --long=27` | 相对 APFS 盘上收益 | `xz -6` | 相对 APFS 盘上收益 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 样本 A：`dyld_shared_cache_arm64e.0[13579]` | `272,428 KiB`（`266.0 MiB`） | `655,114,240 B`（`624.8 MiB`） | `196,694,632 B`（`187.6 MiB`） | **`-29.5%`** | `170,793,700 B`（`162.9 MiB`） | **`-38.8%`** |
| 样本 B：`/System/Library/Frameworks`（Tier 2 后） | `745,372 KiB`（`727.9 MiB`） | `1,598,679,040 B`（`1,524.6 MiB`） | `322,454,848 B`（`307.5 MiB`） | **`-57.8%`** | `328,014,164 B`（`312.8 MiB`） | **`-57.0%`** |

注：对 `/bin/ls` 验证原地解压缩（保持 `chown` 先于 `chmod` 以保留特殊权限位，写入无 `UF_COMPRESSED` 副本后原子替换），`codesign -vv` 通过（`valid on disk / satisfies its Designated Requirement`）。`/System`（135,481 个压缩文件，盘上 `5.80 GiB` -> 逻辑 `12.80 GiB`）与 `Cryptexes/OS`（4,418 个压缩文件，盘上 `2.52 GiB` -> 逻辑 `7.16 GiB`）合计额外占用 `11.64 GiB`，当时 APFS 空闲 `27 GiB` 空间充足。

### 5.2 为什么本次不直接在活体 XNU 虚拟机内启用 Tier 3（工程踩坑总结）

1. **`linux64_sparse` `-ENOMEM` 崩溃**：以 `RAM_MB=57344` 在跑着 XNU 客体内执行 ~14 万文件重写时，macOS 文件缓存与 Linux 页缓存叠加触发 `fki: linux64_sparse: MEM_POPULATE failed ... err=-12 @arm_init.c:258` panic，且未刷盘导致重启时报 `CS_KILLED fsck[2]` / `cs_invalid_page`（`dyld_shared_cache_arm64e.01`）。后续维护引导统一限定 `RAM_MB=12288` 解决。
2. **活体替换 `Cryptexes/OS` 引发内核自旋锁超时**：在 `RAM_MB=12288` 重新克隆干净镜像后仅先尝试原地重写 `Cryptexes/OS`（系统全局 mmap 的 `dyld_shared_cache`），触发 `wait_while_equals32 ... @locks.c:959` XNU 内核 panic（`CPU did not leave XNU in 5 s`）。
3. **停机与控制台传输坑**：
   - `STOP_GRACEFUL_HALT=1` 发送 `halt` 后在 `rmmod xnu` 曾引发 `Module xnu is in use` 锁死并触发宿主机看门狗重启；改用默认 `STOP_GRACEFUL_HALT=0`（guest 内先 `sync`，宿主机直接写 `stop_run=1`）可数秒干净卸载 `xnu`。
   - 长脚本通过 `console-in` 串口按行灌入 `base64` 时（超过几十行）容易丢字符导致解码损坏；改用宿主起临时 HTTP 服务 + guest 内执行短命令 `curl -sf http://192.168.77.1:<port>/...` 可实现零丢包无损传输。
4. **后续优化路径**：若需将最终安装包进一步压缩至 **`~4–5 GiB` 级别**，应在**构建母盘阶段离线处理**（例如在 macOS 宿主或 `mk-macvm-disk.sh` 安装复制文件树时避免启用 APFS LZFSE 压缩，直接以普通非压缩文件写入新 APFS 镜像，而非在运行中的 `xnu.ko` 虚拟机内活体替换）。

## 6. 实机桌面验证与新包应用上线（`gpu`）

### 6.1 解压还原实机验证与换装落地

1. **带 GPU 桌面启动验证**（`mac-restored.img`，`GPU=auto NET=auto CPUS=9 RAM_MB=57344 SPARSE_MEM=1`）：
   - 4 秒内网络连通（`192.168.77.2`），`xnudrmd: active`，`/dev/xnu-fb` 创建正常，`dmesg` 记录 `XnuDisplay: AppleParavirtGPU ... 1280x800 at 120 Hz` 与 `XnuDisplay: display on`。
   - Guest 进程 `loginwindow`、`WindowServer` 正常运行，`Terminal.app`、`System Settings.app`、`Preview.app`、`Safari.app`、`XnuCpuMetal.bundle` 均完整存在，无 `CS_KILLED` 或 panic。
2. **统一制品存放与精简现场部署**（遵循仅保留单一本地归档源 + 按需下发原则）：
   - **唯一本地研发机归档目录**（`/home/xxnuo/projects/xnulinux-resources/`）：

| 文件 | 大小 | SHA-256 | 说明 |
| :--- | :--- | :--- | :--- |
| `mac-slim.img.zst` | `9,803,193,407 B`（`9.2G`） | `f1b47c5dd4ad58a81d544a5010c2d71868b7af80aa3c5feeffb68781336bf32b` | 新版裁剪分发包（`zstd --ultra -22 --long=27`；解压后 `mac.img` SHA-256 为 `2a3b4874ccb1cc26f2603170c59563d9e4af8f154921e9c5c0177cbdd23c35b0`） |
| `mac.conf` | `107 B` | `bcb4c08ab6349407f49da52fd7fb81be844ffc1895091a36a072df3f033b2c8e` | 引导 UUID 配置 |
| `trustcache-mac.bin` | `434K` | `4541afe40d0dfce3aefd77517e9f37d90d431a8040a6d98db7ab5c5655c71f8b` | Preboot 静态 TrustCache |
| `SHA256SUMS` | `335 B` | — | 以上三项校验清单（另附解压后 `mac.img` 预期校验值注释） |
| `manual-transfer/` | — | `bb505fae...`（原版 `mac.img`） | 原始未裁剪母盘完整备份（未改动） |

   - **X3 Orin 目标机运行目录**（`gpu:/home/nvidia/projects/xnulinux-orin-r39.2.1/guest-inputs/`，总占用 **`15G`**）：已清理所有冗余备份与中间归档，仅保留运行中的精简版 `mac-work.img`（`14G` 稀疏）、`mac.conf`、`trustcache-mac.bin`、`kernelcache.release.vma2` 与 `SHA256SUMS`。

3. **标准下发与稀疏解压命令（部署到 `gpu` / `thor1-2` 时直接复用）**：

```bash
scp /home/xxnuo/projects/xnulinux-resources/{mac-slim.img.zst,mac.conf,trustcache-mac.bin} <target>:~/.../guest-inputs/
zstd -d -c mac-slim.img.zst | dd of=mac-work.img bs=4M conv=sparse status=none
# 可选校验解压结果：sha256sum mac-work.img -> 2a3b4874ccb1cc26f2603170c59563d9e4af8f154921e9c5c0177cbdd23c35b0
rm -f mac-slim.img.zst
```

4. **线上桌面栈切换复测**：已使用新版 `mac-work.img` 重新拉起 `xnu-stack.sh start`，实测 `fki: loaded`、`xnu: loaded`、`xnudrmd: active`、`xnu-display: active`（DP-1 `1920x1080`）、`xnu-selkies: active`（`https://192.168.1.107:8080/`），客体 `df -h /` 为 `8.1Gi` 已用 / `27Gi` 可用（`Preboot 2.6Gi`，`Data 2.9Gi`），`WindowServer` / `loginwindow` 与 `192.168.77.2` 网络通信正常。

---

## 7. v1 审计缺陷修正、串口内核栈溢出定位与 v2 全量无损重建

### 7.1 v1 归档复用审计出的问题

1. **误用裸母盘导致 Venus GPU / 音频 / sRGB 缺失**：v1 基于未预装加速插件的 `mac.img`（仅含 Mesa CPU 软渲染 `libvulkan_lvp.dylib`）裁剪归档，未包含后续装在 `mac-work.img` 上的 Venus GPU 套件、`XnuAudio.driver`、`display-srgb.sh` 与 `macos-dev-tune.sh`。
2. **整目录误删 `/System/Library/Extensions`**：该目录虽有 `~180 MiB` 苹果实体 GPU `AGXMetalG*.bundle` 与 `AGXFirmwareKext*.kext`，但也包含 `AppleMetalOpenGLRenderer.bundle`、`AppleParavirtGPUMetalIOGPUFamily.bundle`、`IOAccelerator2D.plugin`、`AppleVADriver.bundle`、`IOHIDLib.plugin`、`IOHIDNXEventRouter.plugin`、`IOUSBLib.bundle`、`AppleMIDI*.plugin` 等用户态插件，v2 改为**仅精准删除 `AGXMetalG*.bundle`、`AGXMetal13_3.bundle` 与 `AGXFirmwareKext*.kext`**。
3. **删 `/System/Library/AssetsV2` 触发开机回拉**：v1 删除 UAF/TTS 预置资产后，客体联网 74 秒内由 `STExtractionService.privileged` / `nsurlsessiond_privileged` 自动重拉 **`2147.98 MB`**（`AssetsV2` 反向膨胀至 `1.7G`）；v2 完整保留 `AssetsV2` 不再触发回拉风暴。
4. **活体删 `/private/var/folders/*` 导致 `lsd` 报错**：触发 `ExcUserFault_lsd`（LaunchServices DB 保存失败），v2 禁删运行态 `var/folders`。
5. **媒体/视频解码与常规应用误伤**：v2 完整保留 `/System/Library/Video`、`VideoToolbox.framework`、`MediaToolbox.framework`、`AVFoundation.framework`、`AVFAudio.framework`、`CoreMedia*`、`CoreVideo*`、`AppleGVA*`、`AppleVPA*`、`AppleAVD*`、`VideoProcessing.framework`、`MediaAnalysis.framework`、`Vision.framework`、`TextRecognition.framework`、`SpotlightResources.framework`、`QuickTime Player.app`、`TV.app`、`Music.app`、`Photos.app`、`Preview.app`、`Maps.app` 等，仅清理 `iPhone Mirroring.app`、`FindMy.app`、`Siri.app`、`Siri AI.app`、`Phone.app`、`Image Playground.app` 及明确与物理传感/演示绑定的非视频资产。
6. **只读根卷拦截修正**：v2 裁剪前显式执行 `mount -uw /` 并断言 `/` 可写；调优时避开 `mdutil -a -i off` 对只读 `/` 卷返回退出码 1 的问题（显式对 `/System/Volumes/Data` 禁用索引）。

### 7.2 `gpu` 维护模式复现串口捕获的内核 `stack-protector` Panic

- 在 `gpu` 上启动维护模式调试时，宿主机反复在 8–70 秒内硬卡死并在约 2 分钟后由 `NVIDIA Tegra186 WDT` 复位；连接本机串口（`/dev/ttyUSB0`）并将内核日志等级提升至 `CONLEVEL=7` 后，捕获到真实死因：
  ```text
  Kernel panic - not syncing: stack-protector: Kernel stack is corrupted in: xnu_resolve_deferred_fault+0x2d8/0x2d8 [xnu]
  ```
- **根因**：`gpu` 现场编译源码停留在旧版本，缺少本地仓库已合入的 `xnu_main.c` / `world.S` / `fki_arm64.c` / `fki_common.c` 修复（`XNU_NO_FAULT_SANITIZE` + 将 `&err` 移出 `xnu_resolve_deferred_fault()` 放到 `noinline` `xnu_sparse_physmap_fault()`）。当 `xnu_kfault()` 阻塞并跨 Linux CPU 迁移时，新 CPU 的 `sp_el0->stack_canary` 与入栈时不匹配触发 `__stack_chk_fail` panic。
- 将 `xnu-ko/{xnu_main.c,world.S}` 与 `fki-ko/{fki_arm64.c,fki_common.c}` 同步到 `gpu` 重编后，`objdump -dr xnu.ko` 确认 `xnu_resolve_deferred_fault`、`xnu_fault_deferred`、`xnu_vbar_sync_handler`、`xnu_vbar_unexpected_handler` 均无 `stack_chk` / `sp_el0` 校验，后续全部启动与压测零 panic。

### 7.3 v2 全栈集成重建产物与冷缓存实测

从 `/home/xxnuo/projects/xnulinux-resources/manual-transfer/mac.img`（SHA-256 `bb505fae...`）从零重建并预装完整运行时：
- **Venus GPU 加速套件**：`metal-opt/{XnuCpuMetal,libvulkan_virtio.dylib}` + NVIDIA UMA 补丁版 `libxnu_m2v_local.dylib` + `bundle-v2`（保留 `libvulkan_lvp.dylib` 与 `libvulkan.1.dylib` 作为无 GPU 兜底）。
- **音频、色彩与系统调优**：`XnuAudio.driver`、`display-srgb.sh`（为 `xnu` 用户绑定 `sRGB Profile.icc`）、`macos-dev-tune.sh`（UI 减动效、关闭 Spotlight `/System/Volumes/Data` 索引、保留 `bluetoothd` 防 `coreaudiod` 自旋、开启 `sshd`、`~/.zprofile` 开发辅助）。
- **盘内占用对比（删快照 `CED03C64-...` + 2 GiB 分块清零 + `p3_Recovery` 归零 + `fallocate --dig-holes`）**：
  - 客体 `/` 已用：`10Gi`（`390k` iused，较未裁剪 `13.8 GB` / `487k` 缩减，同时完整保留视频/OpenGL/OCR/标准 App）
  - `Preboot` 已用：`2.6Gi`；`Data` 已用：`4.0Gi`（含已稳定落盘的 `1.9G` `AssetsV2` 与金属着色器/运行期插件）
  - 宿主机 `4 MiB` 非零扫描：`p1_ISC = 8.0 MiB`，`p2_APFS = 19,195.7 MiB`，`p3_Recovery = 0.0 MiB`；稀疏大小 **`17G`**
  - 解压后标准 `mac-v2.img` SHA-256：**`95067d6a8bc5145600ed8c7673d291ef632e04795b32f99e5b74a2c35b5e0e07`**

| 指标 | 实测结果（`zstd --ultra -22 --long=27 -T4`） |
| :--- | :--- |
| **v2 归档精确大小** | **`11,855,200,696 B`**（`11.04 GiB`，较未裁剪基线 `20.810 GiB` 缩减 **`-46.9%`**） |
| **v2 `mac-slim.img.zst` SHA-256** | `d4b8867f1885444c21afb87a5e19992d918fccaaed2db5452426105570106510` |
| **压缩耗时 / 峰值内存** | `3787.80s`，`MAXRSS = 8,766,748 KiB`（`8.36 GiB`） |
| **Orin 冷缓存稀疏解压** | `320.56s`，`MAXRSS = 135,672 KiB`（`132.5 MiB`），还原稀疏 `18G`，SHA-256 精确一致 |

### 7.4 `gpu` 全链路端到端验收结果

将冷缓存还原产物 `mac-restored.img` 直接部署为 `guest-inputs/mac-work.img` 并以生产参数（`CPUS=9 RAM_MB=57344 GPU=auto NET=auto SPARSE_MEM=1`）拉起 `xnu-stack.sh start`，联网保持 >90 秒后实机通过全部门禁：

- **Venus GPU 与显示**：`xnudrmd` 活跃（`1,103,036 KiB` RSS），AMFI 加载 `libvulkan_virtio.dylib`、`libxnu_m2v_local.dylib` 与 `XnuCpuMetal`；客体 `/var/tmp/mt /var/tmp/tri.metallib` 返回 `MT=0`（识别 `Virtio-GPU Venus (NVIDIA Tegra Orin (nvgpu))`，`1 frames, 5.027 ms`，`centre bgra 0 51 255 255`）；`XnuDisplay` 显示 `170 swaps (152 shown 0 drop 0 stall)`，`1920x1080` 无黑边、无撕裂。
- **扩展与视频解码保留 + 实播转码**：`AppleMetalOpenGLRenderer.bundle`、`AppleParavirtGPUMetalIOGPUFamily.bundle`、`IOAccelerator2D.plugin`、`AppleVADriver.bundle`、`IOHIDLib.plugin`、`IOUSBLib.bundle`、`/System/Library/Video`、`VideoToolbox.framework`、`MediaToolbox.framework`、`AVFoundation.framework`、`VideoProcessing.framework`、`MediaAnalysis.framework`、`Vision.framework`、`TextRecognition.framework`、`QuickTime Player.app`、`TV.app`、`Music.app`、`Photos.app` 全部完整；`/usr/bin/avconvert --preset Preset640x480` 实测解码转码 H.264+AAC `test-video.mp4` 退出码 `0`（输出 `35,870 B`）。
- **音频、sRGB、SSH 与零异常**：`system_profiler SPAudioDataType` 默认输出 `Orin HDA Audio`（48 kHz 2ch），闲时 `coreaudiod` / `bluetoothd` / `WindowServer` 均占 `0.0% CPU`；`display-srgb.sh status` 为 `srgb`，`1920x1080` 全屏桌面对齐、`1920x1080` 分辨率与 `1920x1080` DP-1 无黑边一致，`1920x1080` 下 `192.168.77.2:22` 可连，`mdutil -s /System/Volumes/Data` 为 `Indexing disabled.`；`/System/Library/AssetsV2` 稳定在 `1.9G`（`downloadDir 0B`，无回拉风暴），`DiagnosticReports` 与本机串口全程零异常、零 kernel panic。
