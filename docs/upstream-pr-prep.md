<!-- SPDX-License-Identifier: GPL-2.0-only -->
# 上游 PR 准备与提交记录（`AFK-surf/xnulinux`）

本记录追踪 Jetson AGX Orin（64GB）与 Jetson AGX Thor（128GB）适配过程中反哺上游 `AFK-surf/xnulinux` 的拆分与提交状态。

- **提交这批 PR 时的分支结构**：`main` 基于 `upstream/main`（`449d055`）按功能整理为线性提交；`dev` 保留原 `jetson` 80 笔完整开发历史并合入 `upstream/main`（`449d055`）与 `main` 保持文件树一致。
- **上游提交状态**：已将全部 21 个可上游化特性分别整理为基于 `upstream/main`（`449d055`）的独立分支，推送至 fork [`xxnuo/xnulinux`](https://github.com/xxnuo/xnulinux)，并创建 Draft PR `#114`–`#134` 及总览讨论 Issue [#135](https://github.com/AFK-surf/xnulinux/issues/135)（含真机实测与性能回退/边界说明）。

当前分支差异与上游同步基线见 [Jetson 改动清单](jetson-upstream-delta.md)。

## 1. 已提交上游 Draft PR 一览（`#114`–`#135`）

| PR | 分支 | 主题 | 备注 / 复审更新 |
| :--- | :--- | :--- | :--- |
| [#114](https://github.com/AFK-surf/xnulinux/pull/114) | `pr/fki-window-l1-and-contig-alloc` | Linux 6.8+ TTBR1 L1 窗口、2M 对齐与范围扫描兜底 | — |
| [#115](https://github.com/AFK-surf/xnulinux/pull/115) | `pr/fki-allow-vhe` | `allow_vhe` 模块参数支持 VHE EL2 宿主 | — |
| [#116](https://github.com/AFK-surf/xnulinux/pull/116) | `pr/armv82-default-march` | `kcc.py` 与 Venus 默认目标架构 `armv8.2-a+aes+sha2+pauth` | — |
| [#117](https://github.com/AFK-surf/xnulinux/pull/117) | `pr/vm-net-up-nm-and-static-lease` | `vm-net-up.sh` NM 托管豁免、`xt_TCPMSS` 兼容、静态租约与端口转发 | 复审移除未上游化 `IDENTITY_FILE` 默认耦合，标题对齐 `XNU_MTU` 与转发 |
| [#118](https://github.com/AFK-surf/xnulinux/pull/118) | `pr/mpidr-aff2-cpu-slots` | 多 cluster ARM64 `MPIDR Aff2` CPU 槽位编码 | 基于 `main` 占 `0020` 编号 |
| [#119](https://github.com/AFK-surf/xnulinux/pull/119) | `pr/emulate-armv82-sha3-fjcvtzs-frintts` | EL0 ARMv8.2-SHA3 / `FJCVTZS` / `FRINTTS` 标量模拟 | 基于 `main` 占 `0020` 编号 |
| [#120](https://github.com/AFK-surf/xnulinux/pull/120) | `pr/xnu-display-dirty-row-hash` | `XnuDisplay` 静默日志与 L1-hot 行哈希脏行 BGRA 拷贝 | — |
| [#121](https://github.com/AFK-surf/xnulinux/pull/121) | `pr/xnu-ethernet-persistent-mac` | `XnuEthernet` `mac_addr` / `/chosen/en0-mac-address` 持久 MAC | — |
| [#122](https://github.com/AFK-surf/xnulinux/pull/122) | `pr/input-1000hz-reusable-desc` | `XnuInput` 可复用描述符与活跃 1000 Hz 轮询 | — |
| [#123](https://github.com/AFK-surf/xnulinux/pull/123) | `pr/nokprobes-vbar-fallback` | 无 `CONFIG_KPROBES` 内核支持（`kallsyms_addr` + `VBAR_EL1`） | 含 `CPACR_EL1.FPEN`/PAN 与 `xnu-ko/test/linux/module.h` `noinline` |
| [#124](https://github.com/AFK-surf/xnulinux/pull/124) | `pr/vm16k-drm-4k-map-and-large-pin` | `vm16k=1` 4K DRM 映射与 4 GiB pin/消息上限 | 基于 `main` 占 `0020` 编号 |
| [#125](https://github.com/AFK-surf/xnulinux/pull/125) | `pr/large-memory-physmap` | >55 GiB UMA physmap（`VM_MIN_KERNEL_ADDRESS` 下方） | 基于 `main` 占 `0020` 编号 |
| [#126](https://github.com/AFK-surf/xnulinux/pull/126) | `pr/net-event-rx-batch-jumbo` | `XnuEthernet` 事件唤醒、64 帧批收与 MTU 9000 | 基于 `main` 占 `0020` 编号 |
| [#127](https://github.com/AFK-surf/xnulinux/pull/127) | `pr/disk-zero-copy-sg-direct-trim` | `XnuDisk` 零拷贝 `O_DIRECT` SG 与 `TRIM/UNMAP` | 基于 `main` 占 `0020` 编号 |
| [#128](https://github.com/AFK-surf/xnulinux/pull/128) | `pr/drm-shm-hostcall-ppoll-perf` | 8 槽 mmap SHM hostcall、多 worker `xnudrmd`、`ppoll` fence 与并发槽 | 已标注与 `#124` 合并时保留 `HC_MAX=24M` |
| [#129](https://github.com/AFK-surf/xnulinux/pull/129) | `pr/metal-iosurface-sync-and-nvidia-uma` | Metal `IOSurface` 延迟同步、`NoCopy` 保护与 NVIDIA UMA 支持 | 复审扩展 UMA 检测覆盖 `Orin`/`Thor`/`GB10`/`Tegra` |
| [#130](https://github.com/AFK-surf/xnulinux/pull/130) | `pr/sparse-shared-mem-and-balloon` | 2 MiB 按需共享内存（`sparse_mem=1`）与闭环 VM balloon（3 commits） | 已标注与 `#127` 合并时需补 `sparse_x2h` 胶水；占 `0020`+`0021` |
| [#131](https://github.com/AFK-surf/xnulinux/pull/131) | `pr/zero-copy-fb-and-hidpi` | `/dev/xnu-fb` 零拷贝 mmap/poll 设备与动态 HiDPI 分辨率 | — |
| [#132](https://github.com/AFK-surf/xnulinux/pull/132) | `pr/hosted-audio-driver` | `tools/hosted/xnu-audio/` CoreAudio UDP 音频桥与 `bluetoothd` 保留修复 | 复审通用化设备名 `"XNU Hosted Audio"` 并合入 `mk-macvm-disk.sh` |
| [#133](https://github.com/AFK-surf/xnulinux/pull/133) | `pr/hosted-sdl-viewer-and-evdev` | 零拷贝 SDL2 桌面查看器与 `evdev` 输入转发 | 复审移除帮助文案 `(for Orin HDMI)`，注明 `/dev/xnu-fb` 依赖 `#131` |
| [#134](https://github.com/AFK-surf/xnulinux/pull/134) | `pr/hosted-clip-share-and-bench` | 宿/客剪贴板同步、WebDAV 共享与 Darwin 微基准测试 | — |
| [#135](https://github.com/AFK-surf/xnulinux/issues/135) | —（Issue） | 开发环境、全系列 PR 动机、实测与回退数据、故障排查总览 | 已补充全量对比、性能回退与已知边界 |

## 2. 按主题拆分的背景与技术要点（原始设计备忘）

> 注：下节保留最初按主题整理时的原始提交索引与设计要点，供与上方实际已提 PR `#114`–`#134` 对照参考。

### PR 1：Linux 6.8 API 与 TTBR1 `L0[511]` 空窗口页表适配、`alloc_contig_pages` 2 MiB 对齐

- **目标问题**：
  1. Linux 6.8 下 `alloc_contig_pages` / `kernel_neon_begin` API 兼容，以及 `alloc_contig_pages` 兜底路径按 2 的幂次向上取整导致在 64G/128G 宿主上多浪费数 GB 连续内存的问题。
  2. Linux 6.8（48 位 VA、4 级页表）将 fixmap/vmemmap/PCI I/O 放在 `0xffffff8000000000` 下方，`TTBR1 L0[511]` 默认为空，导致 `fki_window_l1()` 返回 `-ENOENT`。
  3. `fki_net_xmit()` 唤醒 `fki_idle_task[fki_cpu_map(0)]` 而非硬编码 CPU 0。
- **涉及提交**：`94b7649`、`0d8f6d8`
- **涉及文件**：`fki-ko/fki_arm64.c`、`fki-ko/fki.h`、`fki-ko/fki_common.c`、`fki-ko/fki_l4h.c`、`linux/include/linux/fki.h`、`xnu-ko/xnu_main.c`
- **已验证**：Jetson AGX Orin（`6.8.12-1021-tegra-xnulinux`）与 Jetson AGX Thor（`6.8.12-1021-tegra`）现网 48-bit VA / 4 级页表，在线分配最高 16 GiB 连续 DRAM 并干净卸载。
- **提 PR 前待补**：
  - 在 Ubuntu 24.04 generic / HWE（Linux 6.8 / 7.0）核对无回归。
  - 确认 `linux/` 树内驱动头文件与 `fki-ko/fki.h` 保持同步。

### PR 2：多 cluster ARM64 `MPIDR Aff2` CPU 槽位支持（ABI v5 -> v6）

- **目标问题**：Orin（3x4 cluster，MPIDR `0x00000..0x20300`）等通过 `Aff2` 区分 cluster 的 ARM64 SoC 在 `LINUX64_CPU_SLOT` 与 XNU `ml_get_cpu_number()` 中因忽略 `Aff2` 导致槽位冲突，最多只能启用 4 核。
- **涉及提交**：`d5821ac` + `1e96161`（提 PR 时压缩为 1 个干净提交）
- **涉及文件**：`xnu-patches/include/linux64_abi.h`、`xnu-patches/0016-linux64-mpidr-aff2.patch`、`xnu-ko/world.S`、`xnu-ko/xnu_main.c`
- **已验证**：Orin 10 核跨 3 cluster 满载、Thor 12 核满载（PureDarwin 与完整 macOS 27.2.1 桌面及多核 `llama.cpp`/`darwin-bench`），`moved=0`。
- **提 PR 前待补**：
  - 明确说明 `LINUX64_ABI_VERSION` 从 `5` 升至 `6`（如合并 `0020` 则为 `7`），需同步重编 XNU 内核与内核集合（注意 `LINUX64_CPU_SLOTS=4096` 会使 `__DATA` 增长约 368 KiB，若遇到链接段冲突需同步调整 `k27/segaddrs.sh`）。
  - 在完整 macOS 27 客体上验证多 cluster SMP 运行。

### PR 3：无 `CONFIG_KPROBES` 原厂内核支持（`kallsyms_addr` 回退 + `VBAR_EL1` 向量回退 + BTI）

- **目标问题**：部分发行版与嵌入式原厂内核（如 Jetson L4T `6.8.12-1021-tegra`）未开启 `CONFIG_KPROBES=y` 与 `CONFIG_FUNCTION_TRACER=y`，原实现无法查找 `kallsyms_lookup_name` 也无法通过 `__do_kernel_fault`/`die` kprobe 拦截 XNU EL1 缺页，被迫重编宿主内核。
- **涉及提交**：`86e51ec`
- **涉及文件**：`fki-ko/fki_arm64.c`、`xnu-ko/world.h`、`xnu-ko/world.S`、`xnu-ko/xnu_main.c`、`scripts/xnulinux-boot.sh`
- **核心设计**：保留原 kprobes 路径不变，仅在 `register_kprobe()` 失败时启用回退——`fki.ko` 通过 `kallsyms_addr` 模块参数获取 `kallsyms_lookup_name`，`xnu.ko` 通过 `xnu_vbar_mode` 在世界切换时将 `VBAR_EL1` 切换至 2048 字节对齐的 `xnu_el1_vectors`（同时补齐 `bti` 着陆点以兼容开启 `CONFIG_ARM64_PTR_AUTH_KERNEL` / `CONFIG_ARM64_BTI` 的宿主内核）。
- **已验证**：Orin 与 Thor 原厂 `6.8.12-1021-tegra`（免重启、免重编内核）1/8/10/12 核 PureDarwin（~230 ms 到 `zsh`）及完整 macOS 27.2.1 桌面 / GPU / 网络 / LLM 全流程实测通过、1 GHz `arch_timer` 换算正常、干净卸载。
- **提 PR 前待补**：
  1. 对 `kallsyms_addr` 模块参数增加内核高地址范围与 4 字节对齐基本校验。
  2. 核查 `.Lxnu_vbar_forward` 在 XNU PAC 密钥仍生效时切回 Linux `VBAR_EL1` 的边缘场景，确保不会产生 PAC 冲突或非预期异常（必要时直接走 `xnu_world_fault_abort` 或先恢复安全状态）。
  3. 确认上游对 `xnu.ko` 在无 kprobes 时直接切换 `VBAR_EL1` 的模块边界态度（是否需要把向量切换进一步抽象到 `fki.ko` 或保持当前在 `xnu.ko` 内完成）。
  4. 在完整 macOS 27 客体（含 Apple kext）上实测 `VBAR_EL1` 缺页与异常处理路径。

### PR 4：`scripts/free-kc/kcc.py` 默认 `-march` 兼容 ARMv8.2（无 `FEAT_SHA3`）

- **目标问题**：`scripts/free-kc/kcc.py` 从 XNU 编译配方继承 `-march=armv8.5a+crypto`，导致 `com.apple.kec.corecrypto` 在不支持 `FEAT_SHA3` 的 ARMv8.2 核心（如 Orin Cortex-A78AE）上生成 `eor3.16b` 并触发 `esr=0x02000000` 非法指令异常。
- **涉及提交**：`fbdb843` 中的 `scripts/free-kc/kcc.py`
- **改动**：默认改为 `armv8.2-a+aes+sha2+pauth`，保留 `KCC_MARCH` 环境变量覆盖。
- **已验证**：`gpu/venus/build-darwin.sh`（`e92b800`）已在 M4 编译 `arm64 + arm64e` 通用 `libvulkan_virtio.dylib`（含 `0` 条 `eor3`）并在 Orin 上驱动 macOS 27.2.1 实测通过；`scripts/free-kc/kcc.py` 在 Orin 与 Thor 重建 `kc-free.bin` `eor3` 为 0。

### PR 5：裸机 Linux 宿主启动与本地控制台脚本适配

- **目标问题**：`scripts/xnulinux-boot.sh` 与 `scripts/xnu-console.sh` 原先偏重 Mac + VM 场景（硬编码 VM `carve_base`、强制 `vm-net-up.sh`、`xnu-console.sh` 仅支持 `serial-cap.log` + `vm.sh`、未自动签名、依赖 `/lib/modules/$(uname -r)/build` 软链）。
- **涉及提交**：`fbdb843` 中的 `scripts/xnulinux-boot.sh`、`scripts/xnu-console.sh`，以及 `86e51ec`/`5b80941` 中 `scripts/xnulinux-boot.sh` 的 `KDIR` / `kallsyms_addr` 自动探测。
- **提 PR 前待补**：在 Mac VM（`krunkit`）和裸机 Ubuntu 宿主机上回归验证原有默认参数与 `CONSOLE_MODE=vm` 行为零变化；确认 `xnu-console.sh` 的 `sed -un` 在 macOS BSD `sed` 与 GNU `sed` 下均兼容。

### PR 6：`fki_contig_alloc_scan()` 大内存连续分配兜底

- **目标问题**：`alloc_contig_pages()` 在 64G/128G 原厂无 `mem=` 内核上按 `+nr_pages` 步进跳过有效范围，导致 >8 GiB 分配返回 `-ENOMEM`。
- **涉及提交**：`851fb53`
- **涉及文件**：`fki-ko/fki_arm64.c`
- **已验证**：Orin 动态分配 `32–40 GiB`、Thor 动态分配 `55–96 GiB` 均一次成功且卸载后完整归还。

### PR 7：EL0 ARMv8.2-SHA3 / ARMv8.3 `FJCVTZS` / ARMv8.5 `FRINTTS` 标量模拟（`0017`）

- **目标问题**：无 `FEAT_SHA3`/`FJCVTZS`/`FRINTTS` 的 ARMv8.2 CPU（Orin Cortex-A78AE）运行 macOS 27.2.1 系统二进制与 WebKit 时在 `handle_uncategorized()` 触发 `SIGILL`。
- **涉及提交**：`c5716db`、`4fcfc9d`、`31e7d29`
- **涉及文件**：`xnu-patches/0017-linux64-emulate-sha3.patch`
- **已验证**：纯 GPR 标量内联屏障保证 `kernel-k27.macho` 含 0 条相关指令；Orin macOS 27.2.1 全桌面与应用全程 0 `SIGILL` 崩溃。

### PR 8：`vm16k=1` 4 KiB DRM 页表直映（`0019`）与 `HC_PIN_MAX=4G` / 大缓冲消息提升

- **目标问题**：`virglrenderer` 4 KiB 零散页原先迫使 `GPU=auto` 退回 `vm16k=0`（4 倍缺页），且 `HC_PIN_MAX=1G` 限制多 GB Vulkan 模型加载。
- **涉及提交**：`1334ea5`、`3b736a7`、`f1f010c`
- **涉及文件**：`xnu-patches/0019-linux64-vm16k-drm-4k-map.patch`、`kexts/XnuDrm/XnuDrm.cpp`、`scripts/xnulinux-boot.sh`、`fki-ko/fki_hostcall.c`、`gpu/xnu-drm/xnudrm_proto.h`
- **已验证**：Orin 与 Thor 在 `vm16k=1`（16 KB 页）下同时运行 Venus 硬件 GPU，`Qwen2.5-7B`（4.36G）与 `14B`（8.4G）零拷贝推理通过。

### PR 9：`TTBR1 L0[511]` >55 GiB 大内存物理 Aperture（`0020`, ABI v7）

- **目标问题**：非 `ARM_LARGE_MEMORY` 下 XNU 限制 `< 56 GiB` 且 `physmap` 受 `LOW_GLOBAL_BASE_ADDRESS` 截断。
- **涉及提交**：`9a363f5`
- **涉及文件**：`xnu-patches/0020-linux64-large-memory-physmap.patch`、`xnu-patches/include/linux64_abi.h`、`xnu-ko/xnu_main.c`、`fki-ko/fki_l4h.c`
- **已验证**：Thor 成功以 `RAM_MB=81920`（80 GiB）与 `RAM_MB=98304`（96 GiB）启动 macOS 27.2.1（3.91 s）并稳定完成桌面与 `llama.cpp` 实测。

### PR 10：Hostcall / 磁盘 / Jumbo 网络 / 显示与本地外设工具优化

- **涉及提交**：`da527ed`、`4845f6e`、`75aa660`、`4aeac09`、`a6d316d`、`69c880c`、`5a1174b`、`3d43947`、`832a2c6`、`12e2536`、`39c2ceb`、`5428701`、`8ad146e`、`7c1f19c`
- **涉及文件**：`fki-ko/{fki_hostcall.c,fki_common.c}`、`gpu/xnu-drm/xnudrmd_virgl.c`、`gpu/xnu-m2v-remote/`、`kexts/{XnuDisk,XnuDisplay,XnuEthernet}/`、`scripts/{vm-net-up.sh,xnulinux-boot.sh}`、`tools/hosted/{darwin-bench.c,vk-ai-probe.c,xnu-sdl-viewer.c,xnu-evdev-forward.py,xnu-audio/}`
- **拆分建议**：拆分为“FKI 忙等与缓冲池”、“Jumbo MTU 与 NetworkManager”、“XnuDisplay/XnuEthernet/XnuDisk”、“`tools/hosted/` 外设与基准工具”独立提交。

### PR 11：Milestone 1–3 与本地/远程桌面生态工具（可按主题继续拆分）

- **涉及提交**：`cfeee5d`、`bc26932`、`a93ef4f`、`b224b3d`、`5020e53`、`e11c93a`、`e440e58`、`0640144`、`1de9840`、`595e0aa`
- **涉及文件**：`fki-ko/{fki.h,fki_common.c,fki_hostcall.c}`、`xnu-ko/xnu_main.c`、`gpu/xnu-drm/{Makefile,xnudrmd.c,xnudrmd_virgl.c}`、`gpu/xnu-cpu-metal/`、`kexts/{XnuDisplay,XnuDisk,XnuEthernet,XnuInput}/`、`scripts/{xnulinux-boot.sh,xnu-tune-host.sh}`、`tools/hosted/{Makefile,xnu-sdl-viewer.c,xnu-stream-server.c,xnu-display.sh,xnu-selkies.sh,xnu-clip-sync.py,xnu-share.sh,xnu-nvdec-bridge.sh,dmabuf-scanout-probe.c,xnu-ai-bridge/,xnu-audio/}`
- **核心改进**：零拷贝 `/dev/xnu-fb`、2560x1600 HiDPI 与 1000 Hz HID 输入、持久 `en0` MAC、8 槽 SHM Hostcall 池、4 线程 `xnudrmd`、`O_DIRECT` 零拷贝 `XnuDisk`、`metal2vulkan` `copy_in_untagged` 修复、cpuset/workqueue 强隔离防 Tegra WDT、裸 Xorg 全屏显示接管 `xnu-display.sh`、脏行增量更新 `xnu-sdl-viewer` 及 HTTPS Selkies 远程桌面脚本 `xnu-selkies.sh`。

## 3. 提 PR 前统一检查清单

1. **分支隔离**：从最新 `upstream/main` 为每个 PR 创建独立分支，仅 `cherry-pick` 对应文件改动，不包含 `docs/jetson-orin-64g-xnulinux-worklog.md`、`docs/images/{orin,thor}-*.jpg`、`docs/upstream-pr-prep.md` 与 `.gitignore`。
2. **CI 对齐检查**（对应 `.github/workflows/modules.yml`）：
   - 在 Ubuntu 24.04 arm64 最新 generic 内核头文件下编译通过 `fki-ko` 与 `xnu-ko`（`modinfo -F license` 分别为 `GPL` 与 `Proprietary`）。
   - 全仓源码 SPDX 检查通过（所有 `.c` `.h` `.cpp` `.S` `.sh` `.py` 等前 3 行含 `SPDX-License-Identifier`）。
3. **跨平台兼容性复核**：
   - `scripts/xnu-console.sh` 的 `sed -un` 在 macOS（BSD `sed`）上需核对是否会报错（BSD `sed` 不支持 `-u`，可用 `-l` 或按 `$(uname -s)` 分支处理）。
   - 多集群 MPIDR、无 kprobes `VBAR_EL1`、无 SHA3 的完整 macOS 27 桌面验证记录补齐后再提交对应 PR。
