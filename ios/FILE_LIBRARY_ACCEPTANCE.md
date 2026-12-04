# iOS 1.3.14（26）图片与普通文件验收

## 自动化范围

`FileLibraryTests` 覆盖编码文件名、图片类型策略、非法路径和跨源下载地址、不同服务器同名文件隔离、HTTP/Content-Length/实际字节不一致、0 字节文件、符号链接路径、删除持久化与晚回调、索引写入失败回滚、重启中断恢复、真实 URLSession 下载回调及重复启动去重、图片下采样上限与损坏图片。

`FileLibraryUITests/testImagesPreviewOrdinaryFilesDoNotAndDeletionNeedsConfirmation` 使用 `--ui-test-file-library`：隔离临时目录中生成 PNG 和 TXT；走正式列表、图片查看与删除流程，验证 TXT 没有图片入口、取消删除保留文件、确认删除仅删除指定记录、图片页删除后返回空列表。该 fixture 不联网，不使用用户下载目录。

在 Mac 完成 `bash ios/setup.sh` 后执行（将 simulator ID 换为本机可用设备）：

```bash
xcodebuild test \
  -workspace ios/NiceVideos.xcworkspace \
  -scheme NiceVideos \
  -destination 'platform=iOS Simulator,id=SIMULATOR_ID' \
  -only-testing:NiceVideosTests/FileLibraryTests \
  -only-testing:NiceVideosUITests/FileLibraryUITests
```

本次实现环境没有 Xcode；上述 XCTest 与 UI 用例需在 macOS CI 上执行，不能把源码静态检查当作模拟器通过记录。

## 真机与服务端联调

| 场景 | 操作 | 通过标准 |
| --- | --- | --- |
| 图片下载与离线查看 | 新服务端媒体目录放 JPEG、PNG，App 下载后断网打开 | 本地仍显示图片，名称与大小正确，视频列表不混入图片 |
| 普通文件 | 放 PDF、ZIP、TXT 和 0 字节 TXT，各下载一次 | 文件保存成功；普通文件无打开/预览入口，0 字节记录可删除 |
| 不支持或损坏图片 | 放扩展名正确但内容损坏的图片，下载后查看 | 显示读取失败；关闭和删除仍可用，App 不崩溃 |
| 大图片 | 下载高分辨率图片后查看 | UI 保持可操作，预览最长边不超过 2560 像素，原文件大小保持不变 |
| 删除确认 | 分别从本地行和图片查看页删除；先取消，再确认 | 取消保留；确认后本机记录和文件消失，服务器文件仍存在；其他记录保留 |
| 下载中取消与删除 | 较大文件下载中先取消重试，再在下载中删除 | 取消显示可重试；删除后进度和记录不再因迟到回调出现 |
| 进程结束 | 下载中结束 App 后重新打开 | 显示中断可重试；已完成文件保留且可离线查看 |
| 服务器隔离 | A、B 各放同名同大小不同内容的图片，分别下载 | 两份本地副本不同；切换时列表属于当前服务器，查看和删除互不影响 |
| 旧服务端 | 连接不支持 `/api/files` 的版本 | 404 显示升级服务端提示，已有本地文件仍可查看/删除 |
| 外部文件变化 | 系统「文件」移走、删除、改名或改大小后回到 App | 显示本地文件变化；删除记录可用，重下载不会无提示覆盖已有不同内容 |
| 蜂窝设置 | 分别关闭/开启「允许蜂窝数据」后启动新任务 | 新任务使用相应网络限制；现有视频下载策略不变 |

文件下载使用前台会话；长时间后台或进程终止后的自动续传不在本次范围。原视频后台会话继续使用现有实现。图片查看采用系统 ImageIO 支持的格式；动态图仅预览首帧，普通文件不提供预览。
