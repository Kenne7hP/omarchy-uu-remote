# omarchy-uu-remote

[English](README.en.md) | 简体中文

面向 **Omarchy（Arch Linux + Hyprland / Wayland）** 的 [VallierDev/uu-remote-linux](https://github.com/VallierDev/uu-remote-linux) 被控端零拷贝硬件编码优化脚本与配置模板。

> **免责声明**：本仓库是面向 Omarchy / Arch + Hyprland 用户的非官方配套部署脚本与调优记录，**不隶属于网易或 UU 远程官方**，也不分发上游源码或预编译二进制。所有核心远控能力均由上游开源项目 [VallierDev/uu-remote-linux](https://github.com/VallierDev/uu-remote-linux)（GPL-3.0）提供。

---

## 为什么需要这个优化？

官方预编译版 `VallierDev/uu-remote-linux` 为了通用兼容性，默认未编译 `--features inproc-av`。在 **Omarchy / Hyprland + AMD 核显（VA-API）** 环境下使用默认外部 `ffmpeg` 管线时，常见以下现象：

- **CPU 飙高**：即使启用了 `h264_vaapi`，外部 `ffmpeg` 子进程仍需通过管道持续接收 1080p@60fps 原始 BGRA 像素并在 CPU 上软转 NV12，单核 CPU 容易长期吃满（实测可达 99%）。
- **画面抖动与清晰度忽高忽低**：静止桌面也会固定 60 fps 满速推流，加上默认 0.5 秒关键帧间隔，容易把上行网络和单核撑爆，触发大量 NACK 丢包 -> 拥塞治理器每 4--18 秒阶梯降码率（如 `8000k → 4000k → 2000k → 1250k → 800k`）并反复重启编码器，视觉上表现为频繁抖动、发虚、像分辨率不断掉档。

上游从 `v0.2.82` 起新增了可选的 **Hyprland / wlroots 原生 DMA-BUF → 进程内 VA-API 零 CPU 拷贝编码 + damage 驱动动态帧率**（以及 `v0.2.84` 针对 AMD Radeon 的显式线性 GBM 分配修复）。本仓库脚本用于在用户本机一键编译启用该特性、先离线做 GPU 零拷贝探针验收、再安全切换服务并保留自动回滚。

---

## 实测前后对比

测试环境：ThinkPad T14（AMD Ryzen 7 PRO 5850U / Cezanne Vega iGPU）、Omarchy 4.6.2（Linux 7.2.15）、Hyprland 0.56.2、Mesa 26.3.1、`VallierDev/uu-remote-linux` `v0.2.87`、1920x1080@60Hz（`scale: 1.5`）、H.264 VA-API。

| 观测项 | 改造前（预编译包 + 外部 FFmpeg 管线） | 改造后（本地编译 `wayland,portal,inproc-av`） |
| --- | --- | --- |
| 视频管线 | `wayland-capture` 管道 + `ffmpeg` 子进程 | `pipeline=in-process`、`dma-buf zero_cpu_copy=true` |
| 音频管线 | 外部 `ffmpeg` PulseAudio 子进程 | `pipeline=in-process opus 48k stereo` |
| 动态帧率 | 固定 60 fps 空转推送 | `dynamic_fps=true`（静止 ~1 Hz 保活，变化即满帧） |
| 实机远控 CPU 占用 | ~102%（`ffmpeg` 视频 99% + 音频 3.2%） | **~0.5%**（无外部 `ffmpeg` 子进程） |
| 码率与稳定性 | 每 4--18 秒在 `800k--8000k` 锯齿震荡并重启编码器 | 稳锁 `8000k`，无频繁降档与画面抖动 |

> 注：以上为单机实际远控观测结果，不同 GPU、Mesa 版本、显示器缩放与网络环境表现会有差异。

---

## 前置条件

1. 已按上游指南完成基础安装与扫码登录，且用户级服务 `uuremote-native.service` 已配置为 Wayland + VA-API（`uuremote-server set-encoder vaapi`、`uuremote-server set-codec h264`）。
2. 当前用户对渲染节点（通常为 `/dev/dri/renderD128`）具备读写权限，且 `vainfo` 正常显示 VA-API 硬件编码支持。
3. 安装编译与探测依赖（Arch / Omarchy）：

```bash
sudo pacman -S --needed base-devel rust git pkgconf libpulse opus x264 mesa libdrm wayland libva ffmpeg
```

---

## 快速使用

### 1. 先做只读预检（不改动系统）

```bash
git clone https://github.com/Kenne7hP/omarchy-uu-remote.git
cd omarchy-uu-remote
./scripts/install-inproc-vaapi.sh --dry-run
```

### 2. 编译、GPU 探针验收并切换服务

请在 **Hyprland 图形会话内的终端** 以普通用户身份运行（不要用 `sudo`）：

```bash
./scripts/install-inproc-vaapi.sh
```

脚本会自动完成以下流程：

1. 拉取上游 `VallierDev/uu-remote-linux` 指定 tag（默认 `v0.2.87`，可传 `--tag latest` 获取最新正式版）到 `/tmp` 临时目录。
2. 执行 `cargo build --release --locked --bin uuremote-server --features wayland,portal,inproc-av`。
3. 替换前先调用新二进制跑 `desktop-video-probe`，强制确认日志包含 `pipeline=in-process` 与 `zero_cpu_copy=true`，并用 `ffprobe` 校验码流可解码；任一失败则直接中止，不碰现有服务。
4. 自动备份原有 `~/.local/bin/uuremote-server` 与 systemd drop-in 到 `~/.local/state/uu-remote-linux-setup/inproc-vaapi-<timestamp>/`（含 SHA-256 校验清单）。
5. 原子替换二进制，写入 `~/.config/systemd/user/uuremote-native.service.d/25-wayland-inproc-vaapi.conf` 并重启 `uuremote-native.service`。
6. 重启后复检服务状态，若出现未运行或自动重启（`NRestarts != 0`），自动回滚到备份版本，避免远程连接中断无法恢复。

### 3. 常用选项

```bash
# 跟踪上游最新正式版
./scripts/install-inproc-vaapi.sh --tag latest

# 指定多显卡机器上的渲染节点
./scripts/install-inproc-vaapi.sh --device /dev/dri/renderD129

# 仅安装文件，稍后手动重启服务
./scripts/install-inproc-vaapi.sh --no-restart
```

### 4. 可选：切换 HEVC（H.265）硬编

若 H.264 稳定运行且你的 GPU 支持 `VAProfileHEVCMain`（可用 `vainfo` 查看），可切换 HEVC 以在同码率下获得更清晰的文字边缘：

```bash
uuremote-server set-codec h265
# 如部分旧控制端不兼容，随时切回：
uuremote-server set-codec h264
```

---

## 验证方法

控制端连上后，运行以下命令确认进程内零拷贝已命中：

```bash
uuremote-server doctor
journalctl --user -u uuremote-native.service -n 50 --no-pager | grep -E 'pipeline=|zero_cpu_copy|Desktop encoder:'
```

正常输出应包含：

- `build features         wayland, portal, inproc-av`
- `Native Wayland VAAPI pipeline=dma-buf zero_cpu_copy=true ... dynamic_fps=true`
- `Desktop audio pipeline=in-process opus 48k stereo`

---

## 一键回滚

如需恢复到改造前的预编译二进制并移除本 drop-in：

```bash
# 查看可用备份
./scripts/rollback.sh --list

# 演练检查
./scripts/rollback.sh --dry-run

# 执行回滚（默认恢复最新一次备份）
./scripts/rollback.sh
```

---

## 目录结构

- `scripts/install-inproc-vaapi.sh`：一键拉取上游源码编译、GPU 零拷贝验收、备份、安装与自动回滚脚本
- `scripts/rollback.sh`：一键回滚至备份版本
- `systemd/25-wayland-inproc-vaapi.conf`：systemd user drop-in 参数参考模板
- `README.md` / `README.en.md`：中英双语文档

---

## Credits / 致谢

本仓库的所有底层协议、捕获与硬件编码能力均归功于上游社区开发者：

- **[VallierDev/uu-remote-linux](https://github.com/VallierDev/uu-remote-linux)**（GPL-3.0）：提供原生 Linux 被控端 / 控制端、Wayland 后端及完整的进程内编码架构。
- **[@ferstar](https://github.com/ferstar)**：实现 Hyprland / wlroots 原生 DMA-BUF → 进程内 VA-API 零 CPU 拷贝编码与 damage 驱动动态帧率（上游 PR `#154`，`v0.2.82`，文档见 [`docs/wayland-vaapi.md`](https://github.com/VallierDev/uu-remote-linux/blob/v0.2.87/docs/wayland-vaapi.md)）。
- **[@Infinifar](https://github.com/Infinifar)**：贡献 AMD Radeon 显式线性 GBM 修饰符分配修复（PR `#299`）、动态多屏热插拔、Omarchy 启动器体验与升级检测（`v0.2.80`、`v0.2.84`）。
- **[@KremeCN](https://github.com/KremeCN)**：共同贡献 Hyprland / niri 动态多屏与竖屏采集支持（PR `#298` / `#301`，`v0.2.84`）。
- **[Omarchy](https://omarchy.org/)** 与 **[Hyprland](https://hypr.land/)** 社区。

---

## License

本仓库中的脚本与配置模板采用 [MIT License](LICENSE) 开源；脚本拉取并编译的上游软件 [VallierDev/uu-remote-linux](https://github.com/VallierDev/uu-remote-linux) 遵循其原有的 **GPL-3.0** 协议。
