# 经典版 1.0 下载导出

这套工具用于历史 83 KB 的 Nice 视频 1.0 原版，包名为 `com.anxiong.nicevideos`、版本号为 1。当前 App 的版本、安装渠道和覆盖更新方式见 [Android README](./README.md)。当前 App 已包含「导出全部」和「导出到文件夹」，并支持公开目录、迁移及 VR 功能。

## 将原版已下载的视频复制到公共目录

连接 Android 主用户中的原安装，在手机启用并授权 USB 调试。Mac 需要 Python 3 和 Android SDK Platform Tools。仓库根目录执行：

```sh
adb devices
python3 android/tools/export_classic.py
```

连接多台设备时使用 `python3 android/tools/export_classic.py --serial 设备编号`。也可下载 [Mac 双击启动包](./tools/NiceVideos-Classic-Export-Mac.zip)，解压后打开其中的 `导出视频.command`。

导出完成后，在手机「文件管理 → 内部存储 → Download → NiceVideos」查看副本。工具只复制下载完成的影片，跳过未完成任务，核对大小及 SHA-256；相同内容重复执行会复用已有副本，同名不同内容会增加编号。原文件、收藏和播放进度保留。手机需要有存放副本的空间；若系统限制 USB 读取，保留原 App，按工具提示处理后重试。

1.2.0 试用版使用另一个包名，使用 [主说明中的 `legacy_download_backup.py`](./README.md#先导出到手机公共存储)；不要混用两个导出工具。

## 1.0.1 历史导出安装包

保留 [已签名包](./NiceVideos-1.0.1-classic-export.apk) 和 [供原签名持有人签署的未签名包](./NiceVideos-1.0.1-classic-export-unsigned.apk)，用于经典版兼容验证。它们的包名为 `com.anxiong.nicevideos`、版本号为 2，不是当前 1.3.14 的正式更新包。

已签名历史包使用的证书与仓库早期两份 1.0 APK 不同，不能直接覆盖这些旧安装。已有影片时优先使用上面的 USB 复制工具；卸载原 App 会清除其私有下载、片库和进度。只有掌握设备上原安装对应签名的用户，才可用该原始签名签署未签名包后做原位更新。

## 整合与验收

`main` 保留较新的 `MovieExporter`/`MovieExportTask` 与导出入口：读取源文件时使用片库锁，兼容私有下载、公开下载和迁移，保留导出与删除之间的互斥。旧分支相同的 UI 与 exporter 没有重复加入；导出保留播放书签的断言已合并到现有 `LegacyDownloadMigrationTest`。

```sh
# Linux，无需 Android 设备：执行实际复制脚本，覆盖复用、同名冲突、特殊文件名和校验失败清理
python3 -m unittest discover -s android/tools -p 'test_export_classic.py' -v
```

`classic-signed-check.yml` 单独检查历史安装包的包名/签名、Android 15 启动、从两份历史 1.0 安装导出且保留原数据，以及经典版同签名测试夹具的更新导出。它明确使用仓库里的 1.0.1 归档包，不将当前主分支的 Preview/Mobile 构建当作经典版。测试中的同签名夹具只用于模拟器，不证明归档包可更新用户手中的旧 App；真实历史 APK 的不同签名仍必须被系统拒绝。

当前 App 构建、播放/导出测试和正式更新包验收继续由原 Android 工作流执行。`test_classic_export.sh` 只允许在一次性的 GitHub Actions 模拟器中运行。
