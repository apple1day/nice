# nice
# 2026-9-18
给我增加视频的收藏功能，收藏按钮可以放到删除按钮的旁边，视频收藏了以后在列表显示已收藏图标

## 在 Mac 上启动 iOS App

在 Finder 中打开 `nice` 仓库，双击对应的启动脚本。使用终端时，在仓库根目录运行表中的命令。

| 要运行的 App | 启动命令（首次或更新工程后） | 在 Xcode 选择的 Scheme |
| --- | --- | --- |
| iOS 17+ 完整版，含 VR 播放 | `./open-ios.command` | `NiceVideos` |
| iOS 15+ 精简版，含视频下载和本地管理 | `./open-ios15.command` | `NiceVideos15` |

Xcode 打开后，在顶部选中表中的 Scheme 和目标 iPhone 或模拟器，按 **⌘R** 编译并运行。首次在真机运行时，到对应 App target 的 **Signing & Capabilities → Team** 选择自己的开发团队。

### 首次准备

在 Mac 上安装并打开一次 Xcode，完成组件安装。两版都用 XcodeGen 生成工程，完整版还用 CocoaPods 安装 MobileVLCKit，并调用 `python3`。已安装 Homebrew 时，按要运行的版本执行一条命令。

| 使用场景 | 安装命令 |
| --- | --- |
| 只用 iOS 15 精简版 | `brew install xcodegen` |
| 用完整版，或两个版本都用 | `brew install xcodegen cocoapods`（另用 `python3 --version` 确认 Python 3 可用） |

### 生成工程并打开 Xcode

启动脚本使用当前检出的代码。要编译 GitHub 上最新的 `main`，先在仓库根目录执行以下命令，再启动所需版本。

```bash
git switch main && git pull --ff-only origin main
```

**iOS 17+ 完整版** · [open-ios.command](./open-ios.command)

先保存并关闭此前打开的 NiceVideos 工程窗口。启动器调用仓库已有的脚本，重新生成工程、安装 Pods 并打开 `ios/NiceVideos.xcworkspace`。在终端也可以直接执行同一条命令。

```bash
bash ios/repair-project.sh
```

**iOS 15+ 精简版** · [open-ios15.command](./open-ios15.command)

启动器在 `ios15` 目录生成并打开独立工程。以下命令可以直接从仓库根目录执行。重新生成后，如果 Xcode 提示缺少签名团队，在 `NiceVideos15` target 中重新选择 Team。

```bash
(cd ios15 && xcodegen generate && open NiceVideos15.xcodeproj)
```

### 日常重新打开已生成的工程

工程和依赖已就绪时，可用下面的命令直接打开。拉取的更新包含新增源码、工程配置或依赖变动时，再运行对应的启动脚本。

| 版本 | 在仓库根目录执行 |
| --- | --- |
| iOS 17+ 完整版 | `open ios/NiceVideos.xcworkspace` |
| iOS 15+ 精简版 | `open ios15/NiceVideos15.xcodeproj` |
