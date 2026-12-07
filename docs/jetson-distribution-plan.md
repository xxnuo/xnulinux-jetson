<!-- SPDX-License-Identifier: GPL-2.0-only -->
# Jetson Orin (X3) 与 Thor (X5) 分发方案与实现基线

本文档记录面向终端用户自行安装与升级的 `xnulinux` Jetson 分发架构、关键设计约束、日常使用与发版流水线，以及当前已验证基线与待执行实机验收清单。

## 1. 定位与两件套交付形态

面向固定硬件 **LazyCat AI Pod X3（Jetson AGX Orin 64GB，Device Tree `nvidia,tegra234`）** 与 **LazyCat AI Pod X5（Jetson AGX Thor 128GB，Device Tree `nvidia,tegra264`）** 的终端用户自助部署与升级场景，采用「运行时 `.deb` + 黄金系统盘压缩镜像」两件套架构。

### 1.1 双机同构基础

实机探查确认两款目标机共享同一套 Linux 运行底座，因此仅需维护**单一通用 `arm64` `.deb` 安装包**与**单一通用黄金镜像**，运行期通过 `/proc/device-tree/compatible` 自动切换硬件档位：

| 对比项 | X3（Orin / `gpu`） | X5（Thor / `thor1-2`） |
| :--- | :--- | :--- |
| 宿主机系统 | Ubuntu 24.04.4 LTS (`arm64`) | Ubuntu 24.04.5 LTS (`arm64`) |
| 宿主机内核 | `6.8.12-1021-tegra` | `6.8.12-1021-tegra` |
| 模块 `vermagic` | `6.8.12-1021-tegra SMP preempt mod_unload modversions aarch64` | `6.8.12-1021-tegra SMP preempt mod_unload modversions aarch64` |
| `kc.bin` 校验 | `6eca7c2de9b89c39362e445672eb9000e22df846c7c81ff7a9028c8c6aae58f1` | 同左（逐字节一致） |

### 1.2 两件套组成

1. **件 1：运行时软件栈 `xnulinux-jetson_<ver>_arm64.deb`**（约 `33.5 MiB`，随驱动、渲染、内核与客体补丁高频迭代）
   - 包含 `xnuctl` CLI、宿主机服务脚本、用户态守护进程（`xnudrmd`、`xnu-sdl-viewer`、`xnu-stream-server`、`xnu-disk-ctl`、音视频/剪贴板/共享/热更新服务）、私有 `libvirglrenderer.so.1` 与 `libxnu-thor-nvenc-shim.so`、预编译 `fki.ko`/`xnu.ko` 及兜底内核模块源码、配套 `kc.bin` 与 `trustcache-mac.bin`、以及版本化的客体热更新载荷 `guest-payload/`。
   - **成对锁定 ABI**：`xnu.ko` 与 `kc.bin` 打包在同一 `.deb` 中随版本同步升级，杜绝 host call ABI 不匹配。
2. **件 2：黄金系统盘镜像 `mac.img.zst` + `mac.conf` + `SHA256SUMS`**（约 `9.77 GiB`，低频变更）
   - 采用纯技术无损压缩方案（详见 [macos-image-slimming-and-compression.md](macos-image-slimming-and-compression.md) 及 2026-12-01 无裁剪重建基线），在 X3 Orin 上流式稀疏解压峰值内存约 `132 MiB`。
   - 当前版本 `xnuctl init --file <path>` 先仅支持指定本地压缩镜像文件路径导入（支持同目录 `SHA256SUMS` 或 `--sha256` 校验，并已预留后续扩展远端 `--url` 拉取的接口结构）。

---

## 2. `/opt/xnulinux/` 单目录架构与宿主机零残留设计

### 2.1 目录布局与生命周期边界

全部程序、配置、运行态文件、日志与用户数据集中收口在 `/opt/xnulinux/`，不再分散写入 `/var/tmp`、`/var/log/xnulinux`、`/etc/xnulinux.conf` 或 `/lib/firmware/xnu`：

```text
/opt/xnulinux/
├── bin/                              # xnuctl、xnudrmd (RUNPATH=$ORIGIN/../lib)、xnu-sdl-viewer、
│                                     # xnu-stream-server、xnu-disk-ctl、xnu-audio-recv.py、
│                                     # xnu-clip-sync.py、xnu-guest-update-srv.py、xnu-input.py、
│                                     # xnu-evdev-forward.py、fb2png.py
├── lib/                              # 私有 libvirglrenderer.so.1 -> libvirglrenderer.so.1.11.0、
│                                     # libxnu-thor-nvenc-shim.so
├── scripts/                          # xnulinux-boot.sh、xnu-stack.sh、vm-net-up.sh、
│                                     # xnu-tune-host.sh、xnu-display.sh、xnu-selkies.sh、
│                                     # xnu-share.sh、xnu-disk.sh、xnu-nvdec-bridge.sh 等
├── modules/<uname -r>/               # 预编译 fki.ko、xnu.ko（免头文件直接加载）
├── src/                              # fki-ko/、xnu-ko/、xnu-patches/include/（内核漂移兜底重编）
├── firmware/xnu/                     # kc.bin、trustcache-mac.bin
├── guest-payload/                    # manifest.json + files/（客体静默热更新载荷）
├── venvs/selkies/                    # postinst 联网安装的独立 Selkies/pixelflux 虚拟环境
├── etc/                              # config.env（用户覆写）、profiles/{orin,thor}.conf、
│                                     # selkies-requirements.txt、selkies-certs/、extlinux.orig/
├── data/                             # 用户持久化数据：mac.img、mac.conf、xnu-keystore.bin、
│                                     # xnu-identity.conf（apt remove 保留，仅 purge 删除）
├── run/                              # console-in、xnu-input、xnu-fb.raw、xnu-insmod.log、
│                                     # dnsmasq-xnu0.pid、guest-update-status.json、cache/
├── logs/                             # 运行内核与控制台日志（保留最近 20 次）
└── systemd/xnulinux.service          # 单一总控 systemd 单元
```

- **`apt remove xnulinux-jetson`**：停栈卸载模块并清理程序文件、`/usr/local/bin/xnuctl` 与 `/etc/systemd/system/xnulinux.service` 软链；**保留 `/opt/xnulinux/data/` 与 `/opt/xnulinux/etc/config.env`**。
- **`apt purge xnulinux-jetson`（或 `sudo xnuctl uninstall --purge`）**：先调用 `xnuctl boot-tune restore` 还原 Orin `extlinux.conf` 原始备份，再清理软链并执行 `rm -rf /opt/xnulinux`，宿主机恢复原状。

### 2.2 宿主机最小触点清单

| 系统触点 | 实现方式（默认 dev 模式向后兼容） | 停止/卸载还原策略 |
| :--- | :--- | :--- |
| 固件目录 | 加载 `xnu.ko` 前临时保存并改写 `/sys/module/firmware_class/parameters/path` 为 `/opt/xnulinux/firmware` | 加载完成或异常退出时由 `trap` 立即还原原路径（`0` 写入 `/lib/firmware`） |
| NetworkManager | `vm-net-up.sh` 运行时执行 `nmcli dev set xnu0 managed no` | 不写 `/etc/NetworkManager/conf.d/` |
| iptables / NAT | `XNU_IPTABLES_CHAINS=1` 时将规则隔离进 `XNULINUX_NAT`、`XNULINUX_PREROUTING`、`XNULINUX_FWD`、`XNULINUX_MANGLE` 专用链 | `xnuctl down` / `vm-net-up.sh down` 精确解除跳转并 flush/delete 专用链 |
| 内核模块 | 优先使用 `/opt/xnulinux/modules/$(uname -r)/{fki,xnu}.ko`（校验 `modinfo -F vermagic`）；不匹配时自动扫描 `/lib/modules/$(uname -r)/build` 或 `/usr/src/linux-headers-$(uname -r)*` 从 `src/` 兜底编译 | `xnuctl down` 与 `prerm` 自动执行 `rmmod xnu` 并恢复 IRQ / cpuidle / `jetson_clocks` / kthread affinity |
| 系统入口 | 仅建立 `/usr/local/bin/xnuctl` 与 `/etc/systemd/system/xnulinux.service` 2 个软链，**默认不执行 `systemctl enable`** | `remove`/`purge` 时直接删除软链并 `systemctl daemon-reload` |

### 2.3 联网依赖与 Selkies 隔离环境

- **APT 系统依赖（[control.in](file:///home/xxnuo/projects/xnulinux/packaging/jetson/debian/control.in)）**：
  - `Depends`: `zstd, curl, dnsmasq-base, iptables, iproute2, python3, python3-venv, libsdl2-2.0-0, libvulkan1, libdrm2, gstreamer1.0-tools, gstreamer1.0-plugins-base, gstreamer1.0-plugins-good, gstreamer1.0-plugins-bad, xclip, openssl, xinit, xserver-xorg-core, x11-xserver-utils, udev, pciutils, dmidecode, kmod, util-linux`
  - `Recommends`: `build-essential, linux-headers-tegra | linux-headers-generic`（仅当宿主机内核升级且超出预编译模块版本时需要）
- **Selkies 虚拟环境（[selkies-requirements.txt](file:///home/xxnuo/projects/xnulinux/packaging/jetson/selkies-requirements.txt)）**：
  - `postinst` 联网在 `/opt/xnulinux/venvs/selkies` 创建独立 `venv`（`--system-site-packages`），按 `.req.sha256` 标记避免重复安装，锁定已验证版本：`selkies==2.2.1`、`pixelflux==2.2.3`、`aiohttp==3.14.5`、`pillow==10.2.0`。

---

## 3. X3 / X5 硬件自适配与引导策略

### 3.1 硬件档位对照

`xnuctl` 在运行时先加载对应硬件 profile，再加载 `/opt/xnulinux/etc/config.env` 允许用户覆写：

| 参数 | X3 Orin（[orin.conf](file:///home/xxnuo/projects/xnulinux/packaging/jetson/profiles/orin.conf)） | X5 Thor（[thor.conf](file:///home/xxnuo/projects/xnulinux/packaging/jetson/profiles/thor.conf)） |
| :--- | :--- | :--- |
| 识别依据 | `nvidia,tegra234` | `nvidia,tegra264` |
| `CPUS` / `RAM_MB` | `9` / `57344` | `12` / `114688` |
| 内存策略 | `SPARSE_MEM=1`、`MEM_RESERVE_MB=10240` | `SPARSE_MEM=1`、`MEM_RESERVE_MB=10240` |
| 默认显示 | `1920x1080`、`FB_HIDPI=0` | `3840x2160`、`FB_HZ=60`、`FB_HIDPI=1` |
| `XNU_PRODUCT_NAME` / `SOC_NAME` | `LazyCat AI Pod X3` / `NVIDIA Tegra T234 (AGX Orin 64GB)` | `LazyCat AI Pod X5` / `NVIDIA Tegra T264 (AGX Thor T5000)` |
| `GPU_MODEL` | `Orin (nvgpu)` | `NVIDIA Thor` |
| Selkies 编码 | `USE_CPU=true`（规避 Tegra V4L2 析构段错误） | `USE_CPU=auto`（自动启用 NVENC + `libxnu-thor-nvenc-shim.so`） |
| 伴随功能 | `DISPLAY_ENABLE=1`、`SELKIES_ENABLE=1`、`TUNE_HOST=1`、`CLIP_SYNC=1`、`GUEST_UPDATE_ENABLE=1` | 同左 |

### 3.2 Orin NVMe 引导调优与重启行为

- **Orin（`nvidia,tegra234`）**：系统出厂默认启动项若带有 `nvme.use_threaded_interrupts=1`，会导致 XNU 下 NVMe I/O 30 秒超时与桌面严重卡顿。
  - `postinst` 自动调用 `xnuctl boot-tune apply` 检查 `/boot/extlinux/extlinux.conf` 与 `/factory/boot/extlinux/extlinux.conf`；若挂在只读（`ro`）文件系统，则临时 `remount,rw` 并在 `RETURN` trap 中恢复 `ro`。
  - 首次修改前将原文件备份至 `/opt/xnulinux/etc/extlinux.orig/`（伴随 `.path` 文件记录原路径），改为 `nvme.use_threaded_interrupts=0` 后提示用户**重启设备生效**。
  - `xnuctl up` 默认以 `NVME_IRQ_STRICT=1` 启动：若检测到运行中内核仍为 `use_threaded_interrupts=1`，会拦截启动并再次提示重启（测试/排障可传 `--ignore-nvme-irq` 绕过）。
- **Thor（`nvidia,tegra264`）**：默认无 `nvme.use_threaded_interrupts=1`，安装后免改引导、免重启即可启动。
- **宿主机重启后是否自启 macOS**：**默认不会**。安装与日常 `xnuctl up` 仅按需拉起运行时栈，不自动执行 `systemctl enable xnulinux.service`；仅当用户主动运行 `sudo systemctl enable xnulinux.service` 后才会随宿主机开机自启。

---

## 4. Guest 静默热更新架构

在宿主机通过 `apt upgrade xnulinux-jetson` 升级 `kc.bin`、`xnu.ko`、宿主服务及 `guest-payload/` 后，客体侧通过与外界隔离的 host-only 内网通道自动静默同步，无需用户重下 `~10 GiB` 黄金镜像，也不依赖 SSH 密码或串口传输：

1. **宿主侧只读分发与状态接收（[xnu-guest-update-srv.py](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-guest-update-srv.py)）**：
   - 由 `xnu-stack.sh` 在 `GUEST_UPDATE_ENABLE=1` 时随栈拉起为 `xnu-guest-updater` 服务，强制仅允许绑定内网地址（默认 `192.168.77.1:5990`，拒绝 `0.0.0.0`）。
   - 提供 `GET /manifest.json`、带 `realpath` 越界校验的 `GET /files/<relpath>`，以及限制载荷大小（`<= 4096 B`）的 `POST /report` 状态落盘至 `/opt/xnulinux/run/guest-update-status.json`。
   - 当收到 `status == "reboot-required"` 且未触发过当前版本的重启标记（`guest-update-rebooted.<version>`）时，写标记防循环后异步执行一次 `xnuctl restart` 优雅重启客体，使新的 GPU/Video 插件随重启一次性生效。
2. **客体侧静默拉取与原子回滚（[xnu-guest-agent.pl](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-guest-agent.pl) + [install-guest-agent.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/install-guest-agent.sh)）**：
   - 作为 root LaunchDaemon（`/Library/LaunchDaemons/xnulinux.guest-agent.plist`）后台轮询 `http://192.168.77.1:5990`（默认每 30 秒）。
   - **安全白名单**：仅允许替换 `/Library/GPUBundles/`、`/Library/Audio/Plug-Ins/HAL/`、`/Library/Video/Plug-Ins/`、`/usr/local/lib/`、`/usr/local/bin/`、`/Library/LaunchAgents/`、`/Library/LaunchDaemons/` 下的文件，拒绝任何 `..` 或越界目标；绝不执行清单中的任意 shell 命令。
   - **两阶段原子替换与签名**：内置 Perl `Digest::SHA` 对比本地 SHA-256，幂等跳过未变更文件；对变更文件先全部下载至 `<target>.xnu-new` 并逐一校验 SHA-256、设置权限与属主；全部通过后再逐一备份 `<target>.xnu-bak` 并 `rename` 激活，任一步失败即从 `.xnu-bak` 全量回滚；在真实 macOS 根文件系统下自动对变更的 `.dylib`/`.bundle`/`.driver` 执行 `codesign -s - --force`；最后仅按固定枚举触发 `clip-restart`、`audio-restart` 或上报 `reboot-required`。

---

## 5. 终端用户全生命周期命令参考

```bash
# 1. 安装（自动装齐依赖、建 venv、Orin 自动调优 extlinux 并提示重启）
sudo apt update
sudo apt install ./xnulinux-jetson_<ver>_arm64.deb
# Orin 首次安装提示重启时执行：sudo reboot

# 2. 导入系统镜像（本地文件，带 SHA256SUMS 校验与稀疏解压）
sudo xnuctl init --file /path/to/mac.img.zst

# 3. 启动、查看与日常运维
sudo xnuctl up                   # 拉起栈并输出 https://<host-ip>:8080/
sudo xnuctl status               # 查看硬件档位、模块、服务、磁盘与 guest 热更新状态
sudo xnuctl doctor               # 体检内核模块、NVMe IRQ、DRM、Selkies 与磁盘
xnuctl viewer                    # 本机直出全屏窗口
sudo xnuctl share ~/Projects     # 通过 WebDAV 共享宿主目录（xnuctl share stop 停止）
sudo xnuctl upgrade-guest --wait # 等待并查看静默热更新完成情况
sudo xnuctl down                 # 优雅停机、卸载 xnu.ko、清理 XNULINUX_* 防火墙链

# 4. 可选：仅当明确需要随宿主机开机自启时开启
sudo systemctl enable xnulinux.service

# 5. 软件升级（保留 mac.img 与 config.env，开机后自动静默热更新 guest）
sudo apt install ./xnulinux-jetson_<new_ver>_arm64.deb
sudo xnuctl restart

# 6. 重置出厂系统盘或彻底卸载
sudo xnuctl reset --file /path/to/mac.img.zst
sudo apt remove xnulinux-jetson  # 卸载程序栈，保留 data/ 与 config.env
sudo apt purge xnulinux-jetson   # 还原 Orin extlinux.conf 备份并彻底删除 /opt/xnulinux
```

---

## 6. 研发打包与发版流水线及当前基线

### 6.1 实现文件索引

| 类别 | 文件 | 职责 |
| :--- | :--- | :--- |
| 宿主路径集中化 | [xnulinux-boot.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnulinux-boot.sh)、[vm-net-up.sh](file:///home/xxnuo/projects/xnulinux/scripts/vm-net-up.sh)、[xnu-stack.sh](file:///home/xxnuo/projects/xnulinux/scripts/xnu-stack.sh)、[xnu-display.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-display.sh)、[Makefile](file:///home/xxnuo/projects/xnulinux/gpu/xnu-drm/Makefile) | 支持 `XNU_HOME`/`XNU_RUN_DIR`/`MODULE_DIR`/`FIRMWARE_DIR`/`XNUDRMD_BIN`/`XNU_IPTABLES_CHAINS=1`/`down` 与 `LDFLAGS` 注入，保持 dev 默认行为不变 |
| Guest 热更新 | [xnu-guest-update-srv.py](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-guest-update-srv.py)、[xnu-guest-agent.pl](file:///home/xxnuo/projects/xnulinux/tools/hosted/xnu-guest-agent.pl)、[install-guest-agent.sh](file:///home/xxnuo/projects/xnulinux/tools/hosted/install-guest-agent.sh) | 宿主只读分发服务、客体白名单原子更新器与 LaunchDaemon 安装器 |
| 打包与 CLI | [xnuctl](file:///home/xxnuo/projects/xnulinux/packaging/jetson/xnuctl)、[orin.conf](file:///home/xxnuo/projects/xnulinux/packaging/jetson/profiles/orin.conf)、[thor.conf](file:///home/xxnuo/projects/xnulinux/packaging/jetson/profiles/thor.conf)、[selkies-requirements.txt](file:///home/xxnuo/projects/xnulinux/packaging/jetson/selkies-requirements.txt)、[xnulinux.service](file:///home/xxnuo/projects/xnulinux/packaging/jetson/systemd/xnulinux.service) | 统一管理入口、双机预设档位、锁版本依赖与单一 systemd 单元 |
| Debian 控制 | [control.in](file:///home/xxnuo/projects/xnulinux/packaging/jetson/debian/control.in)、[postinst](file:///home/xxnuo/projects/xnulinux/packaging/jetson/debian/postinst)、[prerm](file:///home/xxnuo/projects/xnulinux/packaging/jetson/debian/prerm)、[postrm](file:///home/xxnuo/projects/xnulinux/packaging/jetson/debian/postrm) | 依赖声明、venv/兜底编译/引导调优及无残留 `remove`/`purge` |
| 打包流水线 | [pack-guest-payload.sh](file:///home/xxnuo/projects/xnulinux/packaging/jetson/pack-guest-payload.sh)、[build-deb.sh](file:///home/xxnuo/projects/xnulinux/packaging/jetson/build-deb.sh)、[pack-golden-image.sh](file:///home/xxnuo/projects/xnulinux/packaging/jetson/pack-golden-image.sh) | 客体载荷清单生成、arm64/mock `.deb` 构建、黄金镜像压缩流水线 |
| 自动化测试 | [packaging-jetson.test.sh](file:///home/xxnuo/projects/xnulinux/tests/scripts/packaging-jetson.test.sh) | 覆盖宿主钩子、专用链清理、真实 HTTP 热更新防篡改、引导调优还原与 mock `.deb` 检验 |

### 6.2 标准构建与发版步骤

1. 在 macOS 构建机（`tm`）编译并 `codesign` 签名最新 universal（`arm64 + arm64e`）客体组件至 `guest-staging/`（`XnuCpuMetal.bundle`、`XnuVideoDecoder.bundle`、`XnuAudio.driver`）。
2. 在任意已安装内核头文件与 `libvirglrenderer` 开发包的 Jetson（Orin 或 Thor）运行：
   ```bash
   bash packaging/jetson/build-deb.sh \
     --version "<ver>" \
     --guest-staging /path/to/guest-staging \
     --firmware-dir /lib/firmware/xnu \
     --out-dir /path/to/out
   ```
   注：`build-deb.sh` 同时支持 `--mock-artifacts` 在非 `arm64` 开发机快速验证打包结构与 Debian 控制脚本。

### 6.3 当前验证基线（2026-12-05，commit `d2abadd`）

- **全量脚本单测**：
  - [run.sh](file:///home/xxnuo/projects/xnulinux/tests/scripts/run.sh) 于 commit `92cbcd7` 前 14 组测试脚本全部通过（含 `xnulinux-boot.test.sh` `67/67`、`mk-macvm-disk.test.sh` `53/53`、`ux-ops.test.sh` `39/39`、`packaging-jetson.test.sh` `25/25`）。
  - 修改 [build-deb.sh](file:///home/xxnuo/projects/xnulinux/packaging/jetson/build-deb.sh) 至 `d2abadd` 后复测 [packaging-jetson.test.sh](file:///home/xxnuo/projects/xnulinux/tests/scripts/packaging-jetson.test.sh)，`25/25` 全部通过。
- **Orin（`gpu`）实机构建与静态检验产物**：
  - 归档文件：`xnulinux-jetson_20261205+gd2abadd_arm64.deb`（`35,086,678 B` / `33.5 MiB`，`SHA-256: 0c0f0fff20335f03fe8f7808985ad59257514bb1f865fd5bf8e24f7555ba78c8`）。
  - `dpkg-deb -c` 核验无任何 `/opt/xnulinux/` 之外的路径泄漏（`outside=NONE`），含 `guest-payload/manifest.json`（20 个客体文件）。
  - 解包验证 `xnudrmd` 带有 `RUNPATH: [$ORIGIN/../lib]`，`ldd` 解析 `libvirglrenderer.so.1` 命中包内 `lib/libvirglrenderer.so.1`（`libvirglrenderer.so.1.11.0`）；`fki.ko` 与 `xnu.ko` 的 `modinfo -F vermagic` 匹配 `6.8.12-1021-tegra SMP preempt mod_unload modversions aarch64`。

---

## 7. 待执行的实机闭环验收与黄金镜像刷新清单

当前暂不动现网 `gpu` 与 `thor1-2` 运行栈；后续安排窗口期验证与正式发版时，按以下顺序执行：

1. **刷新黄金镜像（可选但推荐，使新装用户开箱自带最新客体与热更新代理）**：
   - 在临时测试盘拉起 macOS 后执行：
     ```bash
     bash packaging/jetson/pack-golden-image.sh \
       --img <work.img> --mac-conf <mac.conf> --out-dir <out> \
       --guest-ssh xnu@192.168.77.2 --payload-dir <guest-payload/files> --zero-in-guest
     ```
   - 正常停机卸载 `xnu.ko` 后再执行 host 侧压缩：
     ```bash
     bash packaging/jetson/pack-golden-image.sh \
       --img <work.img> --mac-conf <mac.conf> --out-dir <out>
     ```
2. **双机实机全生命周期闭环验收（分别在 Orin 与 Thor 执行）**：
   - 停掉原手工开发栈，确认初始宿主机干净。
   - `sudo apt install ./xnulinux-jetson_<ver>_arm64.deb`（Orin 按提示 `sudo reboot`；Thor 免重启直接继续）。
   - `sudo xnuctl init --file <mac.img.zst>` -> `sudo xnuctl doctor` -> `sudo xnuctl up`。
   - 验证桌面、Venus GPU/OpenGL、NVDEC 视频硬解、Audio、双向剪贴板及 `guest-update-status.json` 静默升级状态（可通过构造 `+1` 版本测试包验证 `reboot-required` 自动触发单次重启且无循环）。
   - `sudo apt remove xnulinux-jetson` 验证服务与模块退出且 `data/mac.img` 与 `etc/config.env` 完整保留。
   - 重装后执行 `sudo apt purge xnulinux-jetson`，检查零残留门禁：
     - `lsmod | grep -E '^(fki|xnu)'` 为空；
     - `ip link show xnu0` 不存在；
     - `iptables-save | grep XNULINUX` 为空；
     - `ls /opt/xnulinux /usr/local/bin/xnuctl /etc/systemd/system/xnulinux.service` 全部不存在；
     - Orin 上 `/boot/extlinux/extlinux.conf`（与 `/factory/boot/extlinux/extlinux.conf`）恢复为与安装前逐字节一致。
