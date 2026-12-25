# PodPulse

> **Ultra-low-latency AirPlay 2 realtime audio & stereo-pair caster for iPhone → HomePod (2nd gen).**  
> **将 iPhone 连接 HomePod 2 代（支持双机立体声对）的延迟从原生 ~2000 ms 压低至 ~117–237 ms 的开源纯 Swift iOS 应用。**

[![Platform](https://img.shields.io/badge/Platform-iOS%2016%2B-black.svg)](#)
[![Swift](https://img.shields.io/badge/Swift-5.0%20Zero%20Dependencies-F05138.svg)](#)
[![License](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

---

## 为什么做这个项目 / Why PodPulse?

使用 iPhone 原生隔空播放（AirPlay 2）连接 HomePod 2 代时，系统默认引入约 **2000 ms（88,200 帧）** 的缓冲以确保多房间同步。在打游戏、刷短视频、看第三方播放器或实时操作时，会出现明显的音画不同步与操作滞后。

**PodPulse** 完全用纯 Swift（零第三方依赖）在 iPhone 端实现了独立的低延迟 AirPlay 2 实时音频发送引擎，通过 ReplayKit 全局捕获系统音频并直连推送至局域网内的单台或双台 HomePod 2 立体声对。

## 核心特性 / Features

- **超低延迟实时链路（~117–237 ms）**：绕过 iOS 默认 2 秒缓冲，支持 **极速 (~117 ms)** / **流畅 (~177 ms)** / **稳定 (~237 ms)** 三档实时热切换与自定义微调，相比原生延迟降低 85%–94%。
- **真双机 HomePod 2 立体声对同步**：自动按 Bonjour `gid` 与声道标识发现 HomePod 立体声对，单时钟源并行握手，左音箱发送 `[L, L]`、右音箱发送 `[R, R]`，保持完整响度与真左右声道分离；支持播放中一键 **切换左右声道** 与 **左右音箱同步对齐 (±25 ms)**。
- **连接自动静音手机外放**：开启全局音频投射时自动将 iPhone 外放音量调至 `0`（仅让 HomePod 发声，消除手机与音箱重音），停止投射后自动恢复原手机音量。
- **零第三方依赖，兼容免费个人 Apple ID 签名**：内置 3072-bit `SRP-6a`、Knuth 大数模幂、`TLV8`、`HAP` / `RTP` `ChaCha20-Poly1305` 加密与 48 kHz→44.1 kHz 重采样；使用 `127.0.0.1` 本地桥接在主 App 与 ReplayKit 扩展间同步配置，**无需配置 App Groups 权限**即可用免费 Apple ID 直接真机编译安装。
- **极简苹果浅色界面**：黑白灰克制视觉、单按钮一键投射、触觉震动反馈。

## 技术原理 / How It Works

1. **AirPlay 2 实时 PCM 协议 (`PodPulseCore`)**：
   - Bonjour (`_airplay._tcp.`) 扫描与 `TXT` 监听，自动识别 `AudioAccessory6,1`（HomePod 2）、`gid` 与声道编号 `c`。
   - HomeKit 瞬态配对（`POST /pair-pin-start` → `POST /pair-setup` M1–M4，默认 PIN `3939`），建立 `ChaCha20-Poly1305` 加密的 RTSP 控制通道与 Events 通道。
   - 实时音频流协商：`type: 0x60`、`ct: 1`、`audioFormat: 0x800`（44.1 kHz / 16-bit Big-Endian 立体声，352 帧 ≈ **7.98 ms/包**）。
   - **负向 RTP Sync (`0xD4`) 锚点前移**：HomePod 实时流在 `latencyFrames = 0` 时基线延迟约 237 ms，通过在 Sync 包下发负向偏移（如 `-60 ms` / `-120 ms`）前移 DAC 播放锚点，配合 **40 ms Wi-Fi 预发提前量**、`mach_wait_until` 硬件定时与 `NET_SERVICE_TYPE_AV` 队列，实现低延迟且抗 Wi-Fi 抖动。
   - 滞回防抖环形缓冲 + 48 kHz→44.1 kHz 线性重采样 + 欠载平滑淡出，防止 ReplayKit 突发音频块引发卡顿与爆音。
2. **全局音频捕获 (`PodPulseBroadcast`)**：
   - 基于 `RPBroadcastSampleHandler` 捕获任意非 DRM App（游戏、B站、抖音、YouTube、浏览器等）的 `.audioApp` 实时音频流，整个推流引擎直接运行在扩展内（内存 `< 10 MB`，远低于 iOS 50 MB 上限）。

## 编译与安装 / Build & Install

### 环境要求
- macOS + Xcode 15+
- iPhone（iOS 16.0+）
- HomePod（2 代 / mini）且与 iPhone 连接在**同一 5 GHz Wi-Fi**

### 步骤
1. 克隆仓库并用 Xcode 打开工程：
   ```bash
   git clone https://github.com/wenkanglu354-gif/PodPulse.git
   cd PodPulse
   open PodPulse.xcodeproj
   ```
2. 在 Xcode 中配置签名（支持免费个人 Apple ID）：
   - 分别选中 Targets 下的 **`PodPulse`** 和 **`PodPulseBroadcast`** → **Signing & Capabilities**；
   - 勾选 **Automatically manage signing** 并选择你的 Team；
   - 将两个 Target 的 Bundle Identifier 改为你自己的唯一前缀（**务必保持扩展为 `<主App Bundle ID>.broadcast`**，例如 `com.yourname.podpulse` 与 `com.yourname.podpulse.broadcast`）。
3. 将 Xcode 运行配置建议切为 **Release**（Scheme → Run → Build Configuration → Release，以开启 Swift `-O` 音频处理优化），连接 iPhone 按 `Cmd + R` 安装。
4. **HomePod 前置设置**：
   - 打开 iPhone **家庭 (Home)** App → 右上角 `⋯` → **家庭设置** → **扬声器与电视** → 设为 **「同一网络上的任何人」**（如设置了密码，可在 PodPulse 右上角「更多设置」中输入密码）。

## 使用说明与已知限制 / Notes & Limitations

- **DRM 音频限制**：受限于 Apple ReplayKit 机制，带 FairPlay DRM 保护的内容（如部分 Apple Music 无损曲目、Netflix 等）可能会被系统静音，非 DRM 游戏、视频、直播、网页及多数第三方音乐 App 均可正常低延迟推流。
- **物理音量键**：由于绕过了 iOS 原生 AirPlay 路由，推流期间请使用 PodPulse 内的音量滑块或直接触摸 HomePod 顶部 `+ / −` 调节音量（连接时手机会自动静音，避免手机与 HomePod 同时发声）。

## 致谢 / Acknowledgements

本项目在 AirPlay 2 协议研究与互操作验证中参考了以下优秀开源社区项目与公开资料：
- [pyatv](https://github.com/postlund/pyatv)
- [pStrikeZ/Nyx-Refrain](https://github.com/pStrikeZ/Nyx-Refrain)
- [hugoh/airtap](https://github.com/hugoh/airtap)
- [qiyinxi/HomePodCast](https://github.com/qiyinxi/HomePodCast)
- [luowodeshijie/XiangTou](https://github.com/luowodeshijie/XiangTou)

## License

Released under the [MIT License](LICENSE).
