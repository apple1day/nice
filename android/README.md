# Nice 视频 · Android

## Android 1.3.15（27）：视频版本与远程清理

视频下载记录保存发起系统下载时的服务器 `version`，并把该版本作为精确的 `If-Match` 条件交给 DownloadManager。同名同大小的新版本会另存一份，不再复用旧副本。普通直链、旧版记录及旧下载任务不会被补写版本，也不能作为删除服务器原片的依据；现有文件仍可播放和在本机管理。

「一键删除已下载视频」和「一键下载然后删除远程视频」只使用原下载版本。每次删除前重新核对目录版本，再对原下载地址发出带原版本 `If-Match` 和 `X-Nice-Video-Verify: sha256` 的 HEAD。客户端要求 HTTP 200、精确 ETag、`X-Nice-Video-Version: 1`、原文件长度及 `X-Nice-Video-SHA256` 内容摘要，随后流式读取本机副本并比对 SHA-256。读取前后核对设备、inode、大小、纳秒修改/变更时间和下载任务，发送 DELETE 前还会重新打开同一系统下载核验。公开文件即使在系统完成下载后、App 首次检查前被同大小改写，也不能触发远端清理。

验证通过后才发送带原版本 `If-Match` 的 DELETE。服务端同名文件更新会返回 412 并保留新文件；只有 HTTP 200、能力头及回执中的文件名和版本全部符合原下载，才计入删除成功。版本是服务器文件世代的标识，并非内容 SHA-256；内容摘要按清理请求现场计算，不能用目录版本代替，也不缓存为以后清理的授权。普通列表与下载不预先读取整个文件计算摘要。每次清理会在服务器和本机分别完整读取影片，增加磁盘 I/O 和等待时间，但本机使用固定 256 KiB 缓冲区，适用于大文件；摘要请求和删除请求各允许等待 300 秒。

从请求摘要到 DELETE 返回或失败，片库只保护当前处理的影片；其他页面或新打开的 Activity 也不能删除、移除记录、重试覆盖或迁移这部本机副本。切换服务器或停止界面任务不会提前解除已发出请求的保护，其他影片仍可管理。

这套流程需要配套更新 `videos/` 服务。Android 系统 DownloadManager 不开放实际下载响应 ETag，本机保存的是新发起的条件 GET 请求凭据；该请求和首次观察到的文件属性本身都不能证明当前公开文件的内容。旧服务不提供摘要或不能严格校验原版本时，客户端保留远端并提示更新服务，不回退到按文件名删除。Android 8.0（API 26）不提供纳秒文件时间，自动清理保守跳过；Android 8.1 及以上具备相应本地文件校验。下载、离线播放和本机删除继续可用。公开下载首次检查发现 HTML、JSON 等非视频内容时，标记失败并保留该公共文件供用户核对；此类文件不具有远端清理资格。

## APK 更新

当前源码版本由 [`version.properties`](./version.properties) 统一管理。Gradle、APK 校验、分发文件名和本机更新工具读取同一份版本信息。

**获取本次构建：** 打开 [Android APK build and update 工作流](https://github.com/apple1day/nice/actions/workflows/android-mobile.yml)，选择对应提交且状态成功的运行，下载 `NiceVideos-Android-<版本>-<渠道>` artifact，解压后安装其中的 APK。`release.json` 记录实际包名、版本、签名指纹、SHA-256 和是否通过旧包兼容性校验；`SHA256SUMS` 可用于核对下载内容。仓库里早期的 `NiceVideos-Mobile.apk` 和 `releases/1.3.12/` 是历史包及升级测试基线，不代表最新构建。

| 渠道 | 安装包 | 应用标识 | 更新对象 |
| --- | --- | --- | --- |
| downloads | `NiceVideos-Android-1.3.15.apk` | `com.anxiong.nicevideos.mobile.downloads` | 已安装的「Nice 视频·下载」；必须使用原 Downloads 签名 |
| mobile | `NiceVideos-Android-1.3.15-Mobile.apk` | `com.anxiong.nicevideos.mobile` | 原版「Nice 视频」；必须使用原 Mobile 签名 |
| preview | `NiceVideos-Android-1.3.15-Preview.apk` | `com.anxiong.nicevideos.vr.preview` | 独立预览安装，不是上面两个正式包的覆盖更新 |

CI 优先使用已配置的 Downloads 签名，其次使用原 Mobile 签名。两组签名均未配置时只生成明确标记的 Preview；不会创建新证书冒充旧应用更新。Preview 的临时调试签名也不保证能覆盖以前的 Preview。正式更新在打包时校验实际 APK 包名、版本号和签名，使用对应已发布旧包做 Android 15 `adb install -r` 升级检查，不会通过重签旧包来模拟兼容。

在设备上使用系统文件管理器打开适合当前应用的 APK，按系统提示完成安装；也可使用 `adb install -r <安装包路径>`。签名不符时应保留旧应用及其视频，恢复原签名后重新构建。当前 App 没有内置自动检查及下载 APK 的更新器。

### 1.3.14 的功能

本地列表在进入页面、回到 App 和前台停留时自动检查已完成的视频；确认文件不存在时只移除对应片库记录（包括收藏）。常驻「一键清理已删除的视频」可立即重新扫描。正在下载、下载失败、无法确认文件不存在、权限异常、未挂载的存储和无法确认的外置/云端文档保留。清理不会调用远端删除接口，也不会删除任何本机文件。

## Android 1.3.13（25）开发版

「服务器 → 一键下载然后删除远程视频」立即启动本次列表的串行下载：完成一部、持久化下载记录并核验本机文件及当前服务器片单后才删除对应原片，随后处理下一部。已完成的匹配副本可直接进入核验；失败或无法核验的项目保留远端。点击「停止下载并删除」停止后续自动删除，已经交给 Android 的系统下载可以继续；退出 App 后需要重新点击才能继续自动清理。当前源码已升级为上述版本条件清理协议；早期 1.3.13 安装包只有文件名和字节数核验，应更新客户端和服务后使用远程清理。安装包需以本次构建产物为准。

## Android 1.3.12（24）

[下载 NiceVideos-Android-1.3.12.apk](./releases/1.3.12/NiceVideos-Android-1.3.12.apk)

此安装包可直接更新 1.3.11 的「Nice 视频·下载」。在「服务器」页，首次使用的地址为 `http://192.168.168.2:8106`。已设置过其他地址的设备继续使用保存的地址，可通过「设置地址」修改。

- 点影片旁的「下载」，或点「全部下载 → 加入下载队列」。完成的视频位于 `Download/NiceVideos/`。批量下载会跳过已有副本、正在下载的影片和播放清单；同名影片大小发生变化时另存一份。
- 「服务器 → 一键删除已下载视频」点一次就开始清理服务器原片。App 核对当前服务器片单、下载记录、本机文件和字节数，跳过未完成或无法核对的项目。本机下载保留，操作结束后显示删除、跳过和失败的数量。
- 「本地 → 批量删除本机副本」用于释放设备空间，确认后才删除本机下载。

### 旧版本

[下载 Android 1.3.11 安装包](./releases/1.3.11/NiceVideos-Android-1.3.11.apk)

1.3.11（23）在「本地」页新增「一键删除已下载视频」。点开后会显示这次可删除的影片总数。点「确认删除」后，App 在后台删除这些下载副本和对应的片库记录，并显示结果。统计涵盖整个片库，即使当前在「收藏」筛选中也一样。手动打开的影片、另外导出的副本、服务器原片和仍在传输的任务均会保留。已移动、改名或在确认后发生变化的文件会跳过。

同一安装的更新版可以继续管理 1.3.10 下载的影片；独立安装的「Nice 视频·下载」管理自己的下载记录。

## Android 1.3.10


[下载 Nice 视频 Android 1.3.10 安装包](./NiceVideos-Mobile.apk)

Android 1.3.10（22）适用于 Android 8.0 及以上手机和平板，参照同版本 iOS 的文件管理与 VR 播放功能。安装后打开「Nice 视频」。

- **从服务器下载影片**　进入「服务器」，设置 Nice 服务器地址，点影片旁的「下载」。
- **用视频链接下载**　进入「本地 → 视频直链」，粘贴可直接访问视频文件的 HTTP 或 HTTPS 地址，点「开始下载」。可填写希望在文件管理器中显示的文件名。链接可以带签名参数，网页、登录页和 HLS／DASH 播放列表不适用。
- **查找已经下载的视频**　在系统文件管理器打开「内部存储 → Download → NiceVideos」。完成的影片也出现在 App 的「本地」。在文件管理器移走文件后，可在服务器列表重新下载，或在本地页清理已删除文件的记录。
- **将本机视频上传到服务器**　在「服务器」设置地址后，点「上传本机视频」，用系统文件选择器挑选一部或多部影片。
- **在平板上看 VR**　在「VR」打开文件或添加文件夹，可按片源选择 180°、360°、左右分屏或上下分屏。

此版使用独立的应用标识，可以与早期试用版并存。已放在公共目录的影片可以从系统文件选择器打开，旧 App 私有目录里的历史下载仍由旧 App 管理。

## 早期 Android 1.3.0 试用版本

[下载并存版 NiceVideos-VR.apk](./NiceVideos-VR.apk) · [下载原包名版 NiceVideos.apk](./NiceVideos.apk)

Android 1.3.0（版本号 6），适用于 Android 8.0 及以上手机和平板。两个安装包都包含 Media3 播放、VR 文件夹、公共下载和导出功能。

| 安装包 | 桌面名称 | 何时使用 |
| --- | --- | --- |
| `NiceVideos-VR.apk` | Nice VR 播放器 | 手机已有旧版时可直接并存。首次打开进入「VR」，可以授权访问旧版导出的公共影片。它使用独立片库、收藏和续播记录。 |
| `NiceVideos.apk` | Nice 视频 VR | 沿用原包名，默认进入「本地」。自行构建且和旧版签名相同时，可覆盖安装并保留片库。 |

## 在手机上试播 VR

1. 打开「VR → 添加文件夹」，选择影片所在的公共子目录，例如 `Download/NiceVideos`。在系统中点「使用此文件夹」，回到 App 后点影片即可播放。也可以点「VR → 打开影片」直接选择一部。视频从所选位置读取。
2. 对于 `vr360-8k-sbs-8s-hevc.mp4` 这类明确带有 360 标记的文件，首次从 VR 入口打开会选用 360° 全景。普通文件默认 180° 左右分屏。可在「VR 设置」修改投影和片源排布，已保存的手动选择优先。手持手机／平板选「单屏观看」，放进手机眼镜时点「双眼眼镜」。
3. 视频播放完后，在同一页面点「重播」。播放器从零开始，重新建立解码器和视频输出。播放中如果时间持续前进而画面没有新帧，播放器会尝试一次按原进度重连。若仍有声音却没有画面，点「片源信息 → 复制诊断」，查看编码、原始分辨率、实际选择的解码器、GL 纹理上限和本次视频输出帧数。
4. 8192 × 2048、24 fps 的左右分屏文件需要设备支持这个完整尺寸、帧率和编码配置。降低 VR 渲染清晰度会减少屏幕绘制开销，设备仍需要解码完整视频轨。

## 先导出到手机公共存储

**已经安装 83 KB 的 1.0 原版（`com.anxiong.nicevideos`）时**，使用 [经典版导出说明](./CLASSIC_EXPORT.md) 和 `python3 android/tools/export_classic.py`。该工具从原安装复制已完成的视频并校验内容，Mac 也可使用文档中的双击启动包。1.0.1 导出 APK 作为历史兼容包保留；当前版本和更新渠道仍以上面的 1.3.15 构建说明为准。

**已经安装仓库的 1.2.0，有旧下载时请先保留它。** 在 Mac 上连接手机或平板，授权 USB 调试，确认已安装 Python 3.8+ 和 Android 平台工具（`adb devices` 显示设备状态为 `device`）。在本分支仓库根目录运行：

```sh
python3 android/tools/legacy_download_backup.py export
```

工具直接在手机上复制已完成的下载，并核对副本大小和 SHA-256。看到 `Verified export complete` 后，在「文件管理 → 内部存储 → Download → NiceVideos」按片名打开。再次执行会复用内容相同的同名文件，遇到同名不同内容会给新文件加编号。原 App 里的视频、收藏和进度保留；导出文件仅包含影片本身。若设备拒绝 USB 读取旧目录，工具会停止，请继续保留旧版。

**已安装 1.2.2 或更新版本时**，进入「本地」，点影片右边「⋮ → 导出到文件夹」，或点「导出全部」。在系统选择器中选择或新建一个公共子文件夹，例如 `Movies/NiceVideos`，再点「使用此文件夹」。Android 11 及以上可在 `Download` 内选择一个子文件夹。导出只复制下载完成的影片，同名且内容相同的文件会复用。原片和播放记录保留。如果已经安装 1.2.1，已下载到 `Download/NiceVideos/` 的影片可以直接通过文件管理器复制。无需为了导出这些公共影片卸载 1.2.1；卸载会清除它的片库和进度。

## 安装试用

将 `NiceVideos.apk` 传到设备，在系统文件管理器中点开安装。如果系统询问是否允许本次来源安装应用，可给打开 APK 的文件管理器授权。已连接 USB 调试的 Mac 也可在仓库根目录执行：

```sh
adb install -r android/NiceVideos.apk
```

### 从 1.2.0 升级并保留历史视频

同一证书签名的自建版本可直接覆盖安装。仓库分发的 APK 由 CI 使用临时调试证书签名，旧版分发包和新构建可能签名不同。已有仓库旧版时，可以直接安装上面的并存版使用公共目录影片。遇到 `INSTALL_FAILED_UPDATE_INCOMPATIBLE` 或「签名不一致」，保留旧应用，先备份视频。卸载会清理旧版专属目录。

从仓库的 1.2.0 调试包换到不同签名的新版时，可以用 Mac、Python 3.8+ 和 Android 平台工具中的 `adb` 保留离线影片、收藏、服务器配置和续播进度。连接平板并授权 USB 调试，在旧版中等下载结束或取消未完成的下载。用以下命令将副本备份到 Mac 上空间充足的新文件夹。旧视频目录的 USB 访问能力取决于设备系统。若提示无法读取目录、发现影片缺失或校验失败，请保留旧应用和它的数据；这种情况下还没有可用于换包的完整备份。示例命令在仓库根目录运行。

```sh
python3 android/tools/legacy_download_backup.py backup "$HOME/NiceVideos-1.2-backup"
```

看到 `Verified backup complete` 后，核对影片数量和备份中的 `manifest.json`。有下载记录却显示 0 个文件时，请保留旧安装并检查当前设备和用户。确认备份完整后，可在设备上卸载旧版、安装此版，再运行下面的命令。请在恢复完成后再添加新影片。

```sh
python3 android/tools/legacy_download_backup.py restore "$HOME/NiceVideos-1.2-backup"
```

看到 `Verified restore complete` 后打开 App 的「本地」。旧版中通过「打开文件」选过的外部影片仍在原处；更换安装后，Android 可能需要重新授权那些文件。请保留 Mac 上的备份直到在文件管理器和 App 内确认影片可播放。

### 下载位置与历史迁移

新下载保存在内部存储的 `Download/NiceVideos/`。可用文件管理器按片名查找，同名文件会使用新的文件名。Android 8、9 首次向公共目录写入时需要授予存储权限。

1.2.2 覆盖升级后，旧版下载会留在原处，可以先导出副本。要将原片移到公共目录，在「本地 → 迁移历史下载」中确认「开始迁移」。之前已经开始的迁移会继续，使用备份工具恢复的影片会按恢复流程自动迁移。迁移保留片库编号、收藏及续播位置。覆盖升级时仍在传输的任务可在完成后迁移，失败任务再次下载时使用公共目录。迁移会先核对公共副本，再清理旧文件。设备不支持直接链接时，需要为当前影片留出复制空间。中断后可重新打开 App 继续，或点「本地 → 迁移历史下载」重试。

在已下载影片右侧菜单中，「从列表移除」保留公共文件，「删除本机副本」会删除公共文件。

## 播放

- 在首页点「打开文件」，用 Android 系统文件选择器选视频。播放器直接使用提供方交给它的 URI，无需将手机或平板上已有的视频导入片库。网盘提供方可能会先下载或缓存文件。拖动进度需要提供方支持随机读取。
- 打开影片后先显示原始画面，点底部「VR」进入。首次默认按 180° 全景、左右分屏、单屏观看处理，适合在平板上直接拖动环顾。点「VR 设置」按原片指定投影、片源排布和观看方式，设置按文件保留。
- 左右两幅为经纬全景图时选「180° 全景」或「360° 全景」；左右各有一个圆形鱼眼图像时可试「180° 鱼眼」（等距圆形，图像居中）；普通左右 3D 影片选「平面影院」里的半宽／全宽 SBS。全景同时支持单画面、左右和上下排布。180° 片源在后半球没有影像。
- 平板直接看选「单屏观看」，横放进手机眼镜选「双眼眼镜」。全景下单指拖动环顾、双指缩放、默认双击或点「回正」恢复正面。在「VR 设置」可以把「画面双击」改为播放／暂停、显示／隐藏控件，或把「双指缩放幅度」设为精细、标准或快速。这些手势偏好对各部影片生效。陀螺仪跟随可手动打开，依赖设备旋转传感器。切换观看方式和投影沿用同一播放进度和解码器。
- 高分辨率屏幕进入 VR 时默认用「流畅（最长边 1920）」绘制最终画面，保持屏幕比例。需要看清细节时可在「VR 设置 → VR 渲染清晰度」切换「屏幕原生」。该选项只控制 VR 画面绘制，播放器继续直接读取和解码原文件。
- 在 VR 播放画面中，Android 手柄 A 键切换播放／暂停，X 键回正全景视角，Y 键显示／隐藏控件，L1 后退 15 秒，R1 快进 15 秒。音量键保留系统行为。
- 拖动画面时可继续听当前声音。拖动底部进度条会预览时间，松开时跳一次，系统取消手势时继续原位置。需要排查断音时，可查看「片源信息」里的本次音频缓冲耗尽次数。
- 「片源信息」显示可读取的分辨率、编码、帧率和解码器名称。播放时会监测进入 GL 绘制的不同视频帧，重连后仍然停帧会提示检查解码。遇到有声无图或解码失败，可在「片源信息」尝试设备提供的软件解码。设备缺少适用的软件解码器时，点「恢复自动解码」即可回到原进度。原文件的码率、分辨率和帧率决定解码负载。播放器支持超过 4 GiB 的文件偏移。
- 本地列表可按收藏或已下载筛选。文件菜单可以收藏影片、移除最近记录或删除已下载副本。
- 服务器页可填写本仓库 `videos/` 服务的地址，例如 `http://192.168.1.20:8106`，从列表下载到本机后离线播放。连接同一 Wi-Fi 时填服务器的局域网 IP。

## 自行构建

使用 JDK 17、Python 3、Android SDK Platform 35 及 Build Tools 35.0.0，设置 `ANDROID_HOME`。Gradle Wrapper 位于本目录。

### Mac 首次配置

如果终端提示 `Unable to locate a Java Runtime`，说明当前构建进程没有找到可用的 Java。macOS 的 `/usr/bin/java` 可能只是系统启动入口，能找到这个命令不代表已安装 JDK。已安装 Homebrew 时，执行：

```sh
brew install --cask temurin@17
export JAVA_HOME="$(/usr/libexec/java_home -v 17)"
export PATH="$JAVA_HOME/bin:$PATH"
java -version
javac -version
```

两条版本命令应显示 `17.x`。没有 Homebrew 时，可从 [Eclipse Temurin 官方下载页](https://adoptium.net/temurin/releases/?version=17&os=mac)安装 macOS JDK 17，再执行上面的环境变量和版本检查命令。使用的是完整 JDK，包含 `java` 和 `javac`。

构建脚本会实际运行 Java 和编译器检查环境；未设置 `JAVA_HOME` 时，在 Mac 上优先寻找系统登记的 JDK 17 和 Homebrew 的 `openjdk@17`，然后检查 `PATH`。显式设置但无效的 `JAVA_HOME` 会给出错误和修复命令，不会悄悄切换到另一个版本。当前 Gradle 8.11.1 与 Android Gradle Plugin 8.9.2 组合接受 JDK 17–23，推荐与 CI 一致的 JDK 17。

首次准备 Android SDK 时，在 [Android Studio](https://developer.android.com/studio) 的 SDK Manager 中安装 **Android SDK Platform 35**、**Android SDK Build-Tools 35.0.0** 和 **Android SDK Platform-Tools**。将 `ANDROID_HOME` 设置为 SDK Manager 显示的实际 SDK Location；使用 Mac 常见的默认位置时：

```sh
export ANDROID_HOME="$HOME/Library/Android/sdk"
export PATH="$ANDROID_HOME/platform-tools:$PATH"
```

`JAVA_HOME`、`ANDROID_HOME` 的这些设置对当前终端生效；需要长期使用时，可按自己的 JDK 和 SDK 路径写入 `~/.zshrc`。若随后出现 `SDK location not found`，应检查 SDK 安装和 `ANDROID_HOME`，无需重新处理 Git 分支。

环境配置参考：[Android 构建的 JDK 要求](https://developer.android.com/build/jdks)、[Gradle 8.11.1 Java 兼容范围](https://docs.gradle.org/8.11.1/userguide/compatibility.html)、[Temurin 17 的 Homebrew 安装命令](https://formulae.brew.sh/cask/temurin@17)。

### 构建 APK

以下命令从仓库根目录运行：

```sh
bash android/build-apk.sh preview
```

验证后的文件位于 `android/app/build/distributions/1.3.15-preview/`。脚本会运行单元测试，再核对真实 APK 版本和签名，生成版本化 APK、`release.json` 与 `SHA256SUMS`。它不会将历史 APK 改名后作为新版。

要生成可以覆盖「Nice 视频·下载」的更新包，使用原 Downloads 的 PKCS12 签名文件（alias 为 `nice-mobile`）：

```sh
export NICE_MOBILE_STORE_FILE="/absolute/path/to/original-downloads.p12"
read -r -s -p 'Signing password: ' NICE_MOBILE_STORE_PASS
export NICE_MOBILE_STORE_PASS
bash android/build-apk.sh downloads
unset NICE_MOBILE_STORE_PASS
```

上面的交互式密码读取命令在 Bash 中执行。原版「Nice 视频」使用它自己的签名文件，并将最后的 `downloads` 改为 `mobile`。两种正式渠道都必须与对应历史 APK 的证书一致，版本号必须更大；缺少或用错签名会停止，不会自动改用其他签名。

### CI 签名与升级验收

在仓库 Actions secrets 中配置已有签名的一整组值；不要用新生成的 keystore 替换已发布应用的签名：

| 渠道 | PKCS12 文件的 Base64 | 密码 |
| --- | --- | --- |
| downloads | `NICE_DOWNLOADS_KEYSTORE_B64` | `NICE_DOWNLOADS_STORE_PASS` |
| mobile | `NICE_MOBILE_KEYSTORE_B64` | `NICE_MOBILE_STORE_PASS` |

只配置一半会报错。来自 fork 的 PR 没有这些 secrets，因此只构建预览包。`main` 推送和相关 PR 会触发统一构建；也可手动运行工作流。旧的 download/move 工作流转为调用统一构建流程，避免分别维护版本和签名逻辑。

后续发版只修改 `version.properties` 中的 `versionName` 和递增的 `versionCode`；`releases/1.3.12/` 与原 `NiceVideos-Mobile.apk` 的版本属于历史测试基线，应保留。更换升级基线时，必须使用同一应用身份、实际已发布的旧包。

### 原版 Mobile 本机更新工具

CI 的 owner update kit 用于原包名 `com.anxiong.nicevideos.mobile`。它包含待签名 payload、与 payload 内容绑定的 `payload.properties`、签名工具及脚本，**仍需要原 Mobile 的加密签名备份和对应 SSH 私钥**。Downloads 的备份不能替代 Mobile 的备份。该工具包本身不是已经签好的覆盖安装包。

本机安装 Java 17 和 `age` 后，完整解压工具包，将原来的 `NiceVideos-Mobile-Recovery.tar.age` 放在脚本旁，或者通过 `NICE_MOBILE_RECOVERY_FILE` 指定已有备份路径。原备份若仍保存在历史 Actions artifact，可从 [1.3.10 构建](https://github.com/apple1day/nice/actions/runs/45960534474) 的 `Mobile-owner-encrypted-recovery` 下载并妥善保存；Actions artifact 会过期。

```sh
cd /path/to/extracted-owner-update-kit
NICE_MOBILE_RECOVERY_FILE="/path/to/NiceVideos-Mobile-Recovery.tar.age" \
  bash 更新安装包.command "$HOME/.ssh/id_ed25519"
```

脚本先验证 metadata、payload 内容和原包名，再使用本机私钥解封已有签名备份。输出文件名随 payload 版本生成，例如 `NiceVideos-Android-1.3.15-Update.apk`，并检查原始签名指纹及 APK 内容。没有对应备份时会明确停止；不同内容的同名文件也不会被覆盖。私钥和解封后的 keystore 不需要提交到 Git。

### 测试

打包与更新脚本的回归检查无需 Android SDK：

```sh
python3 -m unittest discover -s android/tools -p 'test_*.py' -v
```

运行设备测试另需 FFmpeg、Python 3 和一台 Android 设备或模拟器。测试资源由 Gradle 生成，只放入测试包：

```sh
cd android
./gradlew :app:connectedDebugAndroidTest
```
