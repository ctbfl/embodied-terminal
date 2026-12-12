<div align="center">

<img src="docs/media/icon.png" width="128" alt="Embodied Terminal 图标">

# Embodied Terminal

[English](README.md) · **简体中文**

**直接在终端查看机器人的运行结果。**

基于 [Ghostty](https://github.com/ghostty-org/ghostty) 的 macOS 和 Linux 原生终端，面向机器人和具身智能研究。

**[下载 Apple Silicon 版](https://github.com/ctbfl/embodied-terminal/releases/latest)** &nbsp;&nbsp; [Ubuntu 构建](docs/ubuntu-parity.md) &nbsp;&nbsp; [功能](#功能) &nbsp;&nbsp; [快速开始](#快速开始) &nbsp;&nbsp; [SSH 配置](#ssh-配置) &nbsp;&nbsp; [完整演示视频](docs/media/demo.mp4)

<a href="docs/media/demo.mp4"><img src="docs/media/demo.gif" width="100%" alt="复制远程路径后，运行录像在光标旁打开；放大图片可查看插入失败的细节"></a>

<sub>界面演示使用示例数据。机器人视频由 MuJoCo 仿真生成。</sub>

</div>

机器人在一台机器上运行，策略模型在另一台训练，编程智能体把结果写到第三台。每次想看一段运行录像，都得敲一遍 `scp`，再在本机找下载的文件。

用 Embodied Terminal，复制路径就能在光标旁打开文件。要把本地文件传回去，直接拖到对应的终端窗格里就行。

## 功能

### 复制路径即可预览

在本地或 SSH 窗格中选中文件路径，在 macOS 上按 <kbd>⌘</kbd><kbd>C</kbd>，在 Linux 上按 <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>C</kbd>。文件会在光标旁的小窗口中打开，键盘焦点留在终端。

点击终端中的 OSC 8 `file://` 链接，即可预览支持的文件。

| 类型 | 格式 |
| --- | --- |
| 视频 | MP4、MOV、M4V |
| 图片 | PNG、JPEG、GIF、WebP、HEIC、TIFF、BMP |
| 文档 | PDF，以及支持 LaTeX 独立公式的 Markdown |
| 音频 | MP3、WAV、M4A、AIFF |

展开图片预览后，可以按原始像素放大和平移。所有预览文件都可以另存为本地副本。远端音视频按需加载。macOS 上较大的 PDF 可在下载期间先显示首页。远端图片、音频和 PDF 上限为 100 MiB，Markdown 上限为 4 MiB，文本和代码上限为 1 MiB。

### 阅读智能体的 Markdown 笔记和公式

Markdown 预览会从文档所在的机器加载图片。例如 `![曲线](figures/plot.png)` 会从 Markdown 文件所在目录查找，在 SSH 窗格中也一样。也支持引用式图片、内嵌的 Base64 图片和独立的 `<img src="…">` 标签。

HTTP 和 HTTPS 图片默认在点击 **Load image** 后加载。要自动加载，请开启 **Automatically load web images in Markdown**。在 macOS 上打开 **Settings → Media Preview**，在 Linux 上右键单击终端窗格，选择 **Preview Settings…**。开启后，你的电脑会自动向图片所在网站发出请求。

用 `![回放](./videos/run.mp4)` 嵌入视频，或用 `[![回放](cover.png)](./videos/run.mp4)` 指定封面。也支持 HTML 的 `<video src="…">` 和 `<video><source src="…"></video>`。普通的 `[播放链接](./videos/run.mp4)` 在点击前保留文字形式。

点击后才加载本地、SSH 或网页视频。只有路径明确以 `.mp4` 结尾时才会启用内嵌播放。视频完全滚出视野后自动暂停，在同一文档中播放另一个视频时，上一段会停止。

Markdown 预览支持渲染 `\[` 和 `\]` 之间的 LaTeX 独立公式。也可以直接复制一段完整公式，连同两端的分隔符一起复制，即可单独预览该公式。

<img src="docs/media/notes.png" width="100%" alt="远程 Markdown 笔记和已渲染的公式">

### 拖放文件到当前远程机器

从文件管理器把文件拖到 SSH 窗格即可上传。在支持此功能的 Linux 服务器上，上传窗口会默认使用远程 shell 的当前目录。按 <kbd>Tab</kbd> 可以补全远程目录名。

上传完成后，在 macOS 上点击 **Copy Remote Paths**，在 Linux 上点击 **Copy Paths**，就能把路径粘贴给智能体。上传会保留远端已有的文件。

<img src="docs/media/upload.png" width="100%" alt="自动填入远程目录的上传窗口">

### 随时知道当前窗格连的是哪台机器

每个窗格都会在提示符上方显示 SSH 主机，也可以添加自定义标题。机器人控制器、仿真机和训练服务器一眼就能区分。

<img src="docs/media/panes.png" width="100%" alt="三个标有 SSH 主机和自定义标题的窗格">

## 快速开始

### Ubuntu

Ubuntu 26.04 amd64 可使用原生 `.deb`，安装后运行 `embodied-terminal`。Ubuntu 24.04 推荐 Flatpak，避免更换桌面系统库。两种包共用桌面应用 ID，建议只安装一种。详见[安装与构建说明](docs/ubuntu-parity.md)。

两种包均使用本机的 shell、OpenSSH 配置和 SSH agent。在仓库根目录执行以下命令，构建并安装 Flatpak 版本。

```sh
sudo apt install flatpak flatpak-builder appstream-compose openssh-client poppler-utils
flatpak remote-add --user --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
out="$PWD/output/$(date +%y%m%d-%H%M%S)-ubuntu"
mkdir -p "$out"
TMPDIR="$out" flatpak-builder --user --install-deps-from=flathub --install \
  --state-dir="$out/state" "$out/app" flatpak/com.mitchellh.ghostty.yml
flatpak run dev.embodied.terminal
```

右键单击窗格，选择 **Preview Settings…** 设置自动预览和文件类型，或选择 **Upload Files…** 上传文件。按住 Alt 拖放可粘贴本地路径。配置文件位于 `~/.var/app/dev.embodied.terminal/config/ghostty/config.ghostty`。本地构建没有官方更新源，升级时请重新构建安装。测试方法、签名更新和桌面环境限制见[Ubuntu 指南](docs/ubuntu-parity.md)。

### macOS

1. 从 [最新 Release](https://github.com/ctbfl/embodied-terminal/releases/latest) 下载 Apple Silicon 版 `.dmg`，打开后将 **Embodied Terminal** 拖入**应用程序**。
2. 像平时一样执行 `ssh your-host`，然后复制视频或图片的绝对路径。

复制路径后会自动打开预览。这项功能可在 **Settings → Media Preview** 中调整。

如果 **Embodied Terminal** 菜单里有 **Check for Updates…**，就可以在应用内更新。从没有这个菜单项的旧版升级时，手动安装一次最新的 DMG 即可。

主题、字体和快捷键沿用 Ghostty 的配置选项。详见 [Ghostty 文档](https://ghostty.org/docs)。

## SSH 配置

Embodied Terminal 使用 `~/.ssh/config` 中的 SSH 别名。在 Codex、Vim 等程序里复制路径时，预览仍使用当前聚焦窗格绑定的 SSH 连接。相对路径从远端 shell 的工作目录解析。如果程序使用了其他目录，请复制绝对路径。

| 连接方式 | 本机持有登录目标服务器的密钥 | 经跳板机 | 配置方式 |
| --- | --- | --- | --- |
| 直连 | 是 | 否 | 沿用现有配置 |
| `ProxyJump` | 是 | 是 | 沿用现有配置 |
| 先登录网关，再从网关登录目标 | 否 | 是 | 添加下方配置 |

只有通过网关二次登录时，需要在 `~/.ssh/config` 中添加这一段。

```sshconfig
Host <shortcut-name>
  HostName <gateway-address>
  RequestTTY force
  RemoteCommand exec ssh -t -o BatchMode=yes <target-server>
```

本机必须能免密 SSH 登录网关，网关也必须能免密 SSH 登录目标服务器。`<target-server>` 填网关用来访问目标服务器的名称或 SSH 别名。之后运行 `ssh <shortcut-name>`，文件就会传到最终的目标服务器。

最终目标必须提供 SFTP。如果在主机 A 上手动执行 `ssh` 登录主机 B，复制路径时仍会从 A 读取文件。要预览或上传 B 上的文件，请打开连接到 B 的窗格。脚本决定的连接目标无法用于自动传输。对于可读取远程 shell 当前目录的 Linux 服务器，上传窗口会自动填入该目录。

## 开发

Linux 版请参阅 [Ubuntu 构建与测试指南](docs/ubuntu-parity.md)。

### macOS

源码构建已用 Zig 0.17.1、Xcode 27.0 和 Nushell 0.117.0 验证。在仓库根目录运行以下命令，构建并打开应用。

```sh
zig build -Demit-macos-app=false -Doptimize=ReleaseFast
macos/build.nu --configuration ReleaseLocal
open "macos/build/ReleaseLocal/Embodied Terminal.app"
```

全新安装的 Xcode 还需要 Metal Toolchain。如果 `xcrun --sdk macosx metal --version` 提示缺少组件，请运行 `xcodebuild -downloadComponent MetalToolchain`。

运行 `macos/build.nu --action test` 执行 macOS 单元测试。

使用 `python3 macos/install.py` 安装本地构建。安装器需要 Apple Development 签名身份，默认将应用安装到 `/Applications/Embodied Terminal.app`，让 Dock 快捷方式在更新后仍可使用。若本机已有改名前的版本，安装器会在原位置更新。更新包可从 [GitHub Releases](https://github.com/ctbfl/embodied-terminal/releases) 下载。

[贡献指南](CONTRIBUTING.md) 介绍了项目如何跟进 Ghostty 上游。

## 致谢与许可证

Embodied Terminal 是 [Ghostty](https://github.com/ghostty-org/ghostty) 的一个分支，由独立于 Ghostty 官方团队的开发者维护。应用整体按 [GPL-3.0-or-later](LICENSE) 发布，Ghostty 原始代码沿用其 [MIT 许可证](LICENSES/Ghostty-MIT.txt) 和版权声明。详见 [版权与许可证声明](LICENSES/NOTICE.txt)。演示中的机器人模型来自 [MuJoCo Menagerie](https://github.com/google-deepmind/mujoco_menagerie)。
