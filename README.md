# NiceVideos

局域网视频服务及 Android、iOS 客户端，支持下载、本地管理与播放。

## 视频远程清理版本保护

完整版 **1.3.18（30）**、iOS 15 版 **1.4.3（8）**、Android **1.3.15（27）** 配合同次更新的 Go 服务，
修复同名、同大小视频被替换后可能误删新文件的问题。下载保存原视频版本和本地安装凭据；清理只向服务器申请删除这个已下载版本。
服务端在执行删除时再次检查文件，版本变化返回 `412`，无条件删除返回 `428`。网页删除也使用同一版本保护。

请先更新并重启 `videos` 服务，再更新 App、刷新列表。**旧下载继续可播放，但不会自动补成当前服务器版本，也不参加远程清理。**
需要清理对应源文件时，从更新后的服务器重新下载当前版本；已有本地片库继续可用，清理远程源文件不会移除手机副本。
若本地副本被改写、服务器切换或服务不支持版本保护，会跳过或提示失败；不会重试为按名称删除。
清理当前视频的远程原片期间，App 会阻止其他页面删除或替换对应本机副本；请求结束后恢复本地管理。
Android 的公共下载可能在 App 未运行时被外部改写，因此删除前还会逐字节计算本地 SHA-256，并与服务端原版本的按需摘要比对；首次发现下载完成时的文件大小和时间不能单独授权删除。
目录列表不读取视频正文；内容摘要按清理需要生成，实际删除也会流式复核内容，大视频清理可能需要较长时间。

服务端进一步支持**删除中断后的版本恢复**：取消、超时或进程退出后，恢复时核对原文件身份及完整内容，
核验通过就保留已下载的原版本。刷新列表后可使用现有手机副本再次清理，无需因服务端暂存、恢复操作而重复下载。
恢复凭据持久保存，重启后仍可使用；同名替换、内容改写或缺少可信恢复凭据时，继续拒绝旧版本删除。
这项优化只需更新并重启 `videos` 服务，已支持版本保护的 App 可直接使用。
升级前已经丢失原版本且没有恢复凭据的文件，不能自动补回旧下载资格。

接口及部署说明见 [视频服务](videos/README.md)，验证场景见 [功能验收](FILE_DOWNLOAD_ACCEPTANCE.md#视频版本保护回归)。

## iOS 图片下载和远程清理

完整版 **1.3.18（30）** 与 iOS 15 版 **1.4.3（8）** 的本地图片页改为瀑布流相册：手机双列，宽屏自动增加列数，直接显示全部已下载图片的缩略图。点击图片可左右翻页、双指缩放或双击放大；删除当前图片后继续查看相邻图片。

在「文件 → 本地下载 / 本地」点右上角 **选择**，逐张勾选，或点底部 **全选 / 取消全选**，再点 **删除** 并确认。全选只包含当前筛选、搜索结果中的图片；批量删除仅移除手机副本，保留服务器原图，普通文件不会被一并删除。删除失败的图片保留选择并显示结果，方便重试。

完整版与 iOS 15 精简版都提供独立的「文件」页，沿用已有服务器地址：

1. 将图片、PDF、ZIP、文本等文件放到服务端 `VIDEO_DIR` 目录根层。
2. 更新并重启 Go 服务：在仓库的 `videos` 目录执行 `go run .`，或重新编译后启动。
3. 在 App「文件 → 服务器」刷新，按「全部 / 图片 / 其他文件」筛选。图片可单张下载，也可「一键下载图片」；完整版的「服务器」视频页也有「图片与文件下载」入口。
4. 下载完成后，在「本地下载 / 本地」直接浏览图片瀑布流；普通文件显示名称和大小。iOS 15 文件页默认打开本地相册。
5. 在服务器页点击「删除远程已下载图片」并确认，可清理当前筛选和搜索结果中已完整下载的远程原图，手机副本保留。每张已下载图片也支持单独删除远程原图。
6. 「删除本地」只移除手机上的副本和记录，服务器原文件保留；与远程删除使用不同入口和确认提示。

两个版本均支持上述图片操作。视频和图片共用服务器地址与 `VIDEO_DIR`；iOS 15 版还支持在下载页一起获取视频和图片。
远程清理前会重新核对本地图片的完整内容和服务器版本；未下载完成、本地副本缺失或内容变化的图片不会删除。同名图片被替换时，服务器拒绝旧版本删除请求。
旧版已下载图片继续保留、可查看和本地删除；没有版本信息的旧记录需从更新后的服务端重新下载，才能用于远程清理。

文件下载与视频下载分开存储，不会把图片或文档加入视频播放列表。批量图片下载支持停止后续排队；文件下载期间保持 App 运行；
如果系统终止 App，重新打开后可以重试。旧服务若提示不支持文件列表，需要先更新服务端。

详见 [文件下载验收](FILE_DOWNLOAD_ACCEPTANCE.md)、[服务端说明](videos/README.md)、
[完整版说明](ios/README.md) 和 [iOS 15 版说明](ios15/README.md)。

### iOS 15 视频与图片批量操作

NiceVideos 15 **1.4.1（构建 6）** 的“下载”页会同时获取服务器视频和图片，提供 **一键下载全部视频和图片**、**删除已经下载的远程视频和图片**。图片下载记录与“文件”页共享，下载后可离线查看；普通文档继续在“文件”页单独下载。

远程清理会保留手机上的副本，并核验图片内容与服务器版本一致。使用前同时更新、重启 `videos` 服务，两个版本共用图片删除接口。具体操作见 [iOS 15 说明](ios15/README.md#视频和图片一起下载清理远端)。

## 在 Mac 上启动 iOS App

在 Finder 中打开 `nice` 仓库，双击对应的启动脚本。使用终端时，在仓库根目录运行表中的命令。

| 要运行的 App | 启动命令（首次或更新工程后） | 在 Xcode 选择的 Scheme |
| --- | --- | --- |
| iOS 17+ 完整版，含 VR 播放 | `./open-ios.command` | `NiceVideos` |
| iOS 15+ 精简版，含视频下载、本地导入/播放、左滑删除和文件管理 | `./open-ios15.command` | `NiceVideos15` |

Xcode 打开后，在顶部选中表中的 Scheme 和目标 iPhone 或模拟器，按 **⌘R** 编译并运行。首次在真机运行时，到对应 App target 的 **Signing & Capabilities → Team** 选择自己的开发团队。

### 首次准备

在 Mac 上安装并打开一次 Xcode，完成组件安装。两版都用 XcodeGen 生成工程，并用 `python3` 保留本地签名配置；完整版还用 CocoaPods 安装 MobileVLCKit。已安装 Homebrew 时，按要运行的版本执行一条命令。

| 使用场景 | 安装命令 |
| --- | --- |
| 只用 iOS 15 精简版 | `brew install xcodegen`（另用 `python3 --version` 确认 Python 3 可用） |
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

启动器在 `ios15` 目录准备 nice 图标、保留已有 Team / Bundle ID 并重新生成独立工程。以下命令可以直接从仓库根目录执行。首次生成时，在 `NiceVideos15` target 中选择 Team。

```bash
bash ios15/setup.sh
open ios15/NiceVideos15.xcodeproj
```

### 日常重新打开已生成的工程

工程和依赖已就绪时，可用下面的命令直接打开。拉取的更新包含新增源码、工程配置或依赖变动时，再运行对应的启动脚本。

| 版本 | 在仓库根目录执行 |
| --- | --- |
| iOS 17+ 完整版 | `open ios/NiceVideos.xcworkspace` |
| iOS 15+ 精简版 | `open ios15/NiceVideos15.xcodeproj` |

## 两个 iOS 版本的签名续期

在仓库根目录执行，先按 **⌘Q 完全退出 Xcode**。根目录 `refresh.sh` 默认覆盖两个独立版本：

| 版本参数 | App / Scheme | 默认 Bundle ID | 可安装的系统 |
| --- | --- | --- | --- |
| `--variant ios` | NiceVideos | `com.anxiong.nicevideos` | iOS 17+ |
| `--variant ios15` | NiceVideos15 | `com.anxiong.nicevideos15` | iOS 15+ |
| `--variant all`（默认） | 两个版本分别处理 | 分别读取原工程配置 | 按每版要求选择设备 |

**重置两版缓存，然后在 Xcode 运行：**

```sh
sh refresh.sh
```

脚本只移动明确匹配所选 App 或其子 Bundle ID 的描述文件，备份到桌面的 `NiceVideos-Profiles-*` 目录，并输出恢复命令。这一步尚未重新签名或安装；按照输出分别打开两个工程并按 ⌘R。

**自动重新编译、签名并覆盖安装：**

```sh
# 两个版本安装到同一台兼容的手机；只有一台兼容设备时自动选择
sh refresh.sh --renew

# 仅更新 iOS 15 版
sh refresh.sh --variant ios15 --renew

# 多台设备时，为两个版本分别指定真机；UDID 会在脚本输出中列出
sh refresh.sh --renew --device-ios '完整版手机UDID' --device-ios15 'iOS15版手机UDID'
```

Team 和 Bundle ID 默认从已有 Xcode 工程读取，重新生成工程时保留。首次没有 Team 时，在命令后加 `--team '你的TeamID'`；两版使用不同团队时分别加 `--team-ios`、`--team-ios15`。仅连接 iOS 15/16 手机时使用 `--variant ios15`。向 iOS 15/16 手机安装需要 `brew install ios-deploy`，iOS 17+ 使用 Xcode 自带的 `devicectl`；仅续签 iOS 15 版不需要 CocoaPods。

每版使用独立的新构建目录，核验签名与目标设备后覆盖安装，并报告 `embedded.mobileprovision` 中的实际到期时间、剩余天数及是否延长。若 Apple/Xcode 仍返回原到期时间，脚本会明确显示“未延长”。覆盖安装会保留同一 Team / Bundle ID 下的本地数据，脚本不会先卸载应用。

**预览或恢复：**

```sh
sh refresh.sh --dry-run
sh refresh.sh --restore "$HOME/Desktop/脚本输出的NiceVideos-Profiles备份目录"
sh refresh.sh --help
```

恢复保留备份且不覆盖 Xcode 已重新下载的同名描述文件。原入口 `ios/refresh-signing.sh` 继续可用，默认只处理完整版并复用同一实现。

### 统一查看三个 App 的签名到期时间

配合 [vrPlay 的 `check-app-signatures.sh`](https://github.com/apple1day/vrPlay/blob/main/check-app-signatures.sh)，可在一个入口查看 vrPlay、NiceVideos 和 Cassette 的签名到期时间。NiceVideos 完整版和 iOS 15 版按各自的设备、Team 与 Bundle ID 分别记录。

在更新后的 vrPlay 仓库根目录执行：

```sh
bash check-app-signatures.sh
```

本仓库的 `sh refresh.sh --renew` 会在每个版本**覆盖安装成功后**、临时构建目录清理前，保存本次安装包的签名到期回执。只重置缓存、构建失败或安装失败均不生成成功记录；双版本续签中，先完成的版本会保留自己的记录。如果保存回执失败，终端会提示“已安装成功，但签名到期记录保存失败”，不会把成功安装判为失败。

回执默认保存在 `~/Library/Application Support/AppSigningMonitor`；需要改位置时，为续签脚本和统一检查命令设置同一个 `SIGNING_MONITOR_DIR`。统一检查读取的是本机保存的安装证据，不会实时读回手机的签名；在 Xcode 或其他工具重新安装后，旧记录可能不再代表手机当前版本。以前脚本完成的安装没有这类回执，下一次通过更新后的 `--renew` 安装成功时会自动记录。
