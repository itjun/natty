# Natty

**New Agent TTY**

[中文](#中文) · [English](#english)

[![CI](https://github.com/itjun/natty/actions/workflows/ci.yml/badge.svg)](https://github.com/itjun/natty/actions/workflows/ci.yml)
[![MIT License](https://img.shields.io/github/license/itjun/natty)](LICENSE.md)

原生 macOS 终端。和 [1Panel](https://github.com/itjun/1Panel) 共用本机 OpenSSH。

[应用官网](https://itjun.github.io/natty/) · [安装指南](https://itjun.github.io/natty/install.html) · [下载最新版](https://github.com/itjun/natty/releases/latest)

## 中文

远程 SSH 连上之后，目标主机的状态仍然不好看：CPU、内存、磁盘和进程要再单独敲命令才能知道。另一边，打开终端时，现有收费软件往往不能马上打开，也留不下可用的会话记录。

Natty 和 1Panel 的做法是只使用通用 OpenSSH。两个应用都读取 `~/.ssh/config` 及其 `Include`，沿用已经配好的密钥、端口和跳板机，尽快把主机会话建起来。

[1Panel](https://github.com/itjun/1Panel) 负责看主机。它把 SSH 配置里的主机分组，直接给出状态，不用为了看一眼再去敲命令。Natty 负责终端：在 macOS 上快速打开本机或远程会话，支持标签、分屏和文件管理，并保留终端历史，离开后可以恢复。

两个项目可以单独使用。装在同一台 Mac 上时，1Panel 通过 `natty://open` 把当前主机交给 Natty 打开。Natty 只提供 macOS 终端；Windows 和 Linux 上的主机面板仍使用 1Panel。

### 下载安装

当前正式安装包适用于 Apple 芯片 Mac，要求 macOS 14 或更高版本。更名前的正式版仍以 1Agent 命名。从 [GitHub Releases](https://github.com/itjun/natty/releases/latest) 下载 DMG，打开后将 Natty 拖入“应用程序”。首次打开如被系统拦截，请按[安装指南](https://itjun.github.io/natty/install.html#first-open)处理。

### 本地构建

需要 macOS、Xcode、XcodeGen 和 Zig 0.17.x 稳定版（支持 0.17.0 及同系列补丁更新）。首次构建会下载固定版本的 Ghostty 源码并编译终端引擎。在项目目录执行：

```sh
make build
```

构建脚本会安装并启动 `/Applications/Natty.app`。应用的 Bundle ID 为 `com.itjun.natty`，URL 协议为 `natty://`。

开发安装重启会保留本地和 SSH 终端，并核对安装前后的进程号。如果运行中的旧版无法确认保留会话，安装会停止。首次升级这类旧版时，请在任务结束后自行退出，再安装。正常退出 Natty 会结束所有终端进程。

应用源码位于 `Sources/Natty/`，Swift 模块名为 `Natty`，Xcode 工程和 target 名为 `Natty`。官方 Ghostty 使用独立的 `com.mitchellh.ghostty` 与 `ghostty://` 身份。

GitHub 上的 [CI](https://github.com/itjun/natty/actions/workflows/ci.yml) 只编译 macOS 应用，不安装到运行器的 `/Applications`。推送 `v*` 标签会另外构建安装包和签名的 Sparkle `appcast.xml`，同时保留签名 `latest.json` 供旧客户端升级。新客户端仅使用 Sparkle 2.10.0 标准更新窗口，由用户确认安装；退出前先保存会话。发布必须配置独立的 Sparkle 密钥；当前使用 ad-hoc 签名，无需 Apple 开发者账号，见 [更新与验证说明](docs/official-components.md)。

### 第三方组件

终端引擎、Swift 封装、Sparkle、Shell 集成、字体和图标等第三方内容保留各自的许可证与署名，详见 `Vendor/libghostty-spm/LICENSE`、`Resources/Sparkle.LICENSE.txt`、`Resources/Fonts/SymbolsNerdFont-LICENSE.txt`、`Resources/FileIcons-NOTICE.txt` 和 `Resources/shell-integration/` 中的许可文件。

### 许可证

Natty 主项目采用 [MIT 许可证](LICENSE.md)，与 Ghostty 使用的许可证类型相同。第三方组件和素材遵循其各自的许可与署名要求。

## English

A remote SSH connection still leaves the host state hard to see. CPU, memory, disk, and processes each need another command. Opening the terminal has the same kind of friction: paid apps currently on the market often cannot open a session immediately, and they do not keep a usable record of it.

Natty and 1Panel stay on ordinary OpenSSH. Both read `~/.ssh/config` and its `Include` files, reuse the keys, ports, and jump hosts already configured there, and bring the host session up quickly.

[1Panel](https://github.com/itjun/1Panel) is for seeing the host. It groups the hosts from the SSH config and shows their state, so a glance does not require typing the commands. Natty is the terminal. On macOS it opens a local or remote session quickly, with tabs, splits, and file management, and it keeps the terminal history so the session can be restored.

Each project works on its own. On the same Mac, 1Panel hands the current host to Natty through `natty://open`. Natty is the macOS terminal; the host panel on Windows and Linux remains 1Panel.

### Install

The official DMG currently supports Apple silicon Macs running macOS 14 or later. Releases published before the rename use the name 1Agent. Download the DMG from [GitHub Releases](https://github.com/itjun/natty/releases/latest), open it, and drag Natty into Applications. See the [installation guide (Chinese)](https://itjun.github.io/natty/install.html) for first-launch instructions.

### Build locally

macOS, Xcode, XcodeGen, and a stable Zig 0.17.x release (0.17.0 or a later patch release in the same series) are required. The first build downloads the pinned Ghostty source and builds the terminal engine. From the project directory:

```sh
make build
```

The build script installs and launches `/Applications/Natty.app`. The bundle ID is `com.itjun.natty`, and the URL scheme is `natty://`.

Development installs preserve local and SSH sessions and check process IDs across the restart. If a running older version cannot confirm session handoff, installation stops. Finish your terminal tasks and quit that version before upgrading. Quitting Natty normally ends all terminal processes.

The app source is in `Sources/Natty/`. The Swift module is `Natty`, and the Xcode project and target are named `Natty`. Official Ghostty keeps its own `com.mitchellh.ghostty` bundle ID and `ghostty://` scheme.

The [CI workflow](https://github.com/itjun/natty/actions/workflows/ci.yml) compiles the macOS app. It does not install the app into `/Applications` on the runner. Pushing a `v*` tag builds the app and a signed Sparkle appcast, while retaining the signed `latest.json` for older clients. New clients use Sparkle 2.10.0 standard update windows, require user-triggered installation, and save sessions before quitting. Releases require dedicated Sparkle keys and currently use ad-hoc code signing without an Apple developer account; see [release and validation notes](docs/official-components.md).

### Third-party components

The terminal engine, Swift wrappers, Sparkle, shell integration, fonts, and icons keep their own licenses and attribution. See `Vendor/libghostty-spm/LICENSE`, `Resources/Sparkle.LICENSE.txt`, `Resources/Fonts/SymbolsNerdFont-LICENSE.txt`, `Resources/FileIcons-NOTICE.txt`, and the license files under `Resources/shell-integration/`.

### License

The Natty project itself uses the [MIT License](LICENSE.md), the same license type used by Ghostty. Third-party components and artwork remain under their own licenses and attribution requirements.
