# iOS 图片瀑布流、批量删除与文件下载验收

## 自动化范围

`FileLibraryTests` 覆盖编码文件名、图片类型策略、非法路径和跨源下载地址、不同服务器同名文件隔离、HTTP/Content-Length/实际字节不一致、0 字节文件、符号链接路径、删除持久化与晚回调、索引写入失败回滚、重启中断恢复、真实 URLSession 下载回调及重复启动去重、图片下采样上限与损坏图片。

`FileRemoteDeletionTests` 验证旧版无版本清单兼容、同名同大小版本替换、ETag 和实际内容校验、同尺寸本地修改、编码删除地址、旧服务 HTML 200 响应拒绝、单次确认快照、跨服及 A→B→A 切换、异步核验后的下载实例重查、失败继续且保留本地副本。下载取消与批量队列、远程操作锁还通过 URLProtocol 测试覆盖。

新增回归检查下载内容校验在后台执行且主线程保持响应、网络完成后等待校验提交、取消后重试不受旧结果覆盖、失效任务不能提交文件、校验凭据拒绝不同下载实例或替换文件，以及启动时仅清理遗留的私有下载暂存。

`FileLibraryUITests/testImagesPreviewOrdinaryFilesDoNotAndDeletionNeedsConfirmation` 使用 `--ui-test-file-library`：隔离临时目录中生成 PNG 和 TXT；走正式列表、图片查看与删除流程，验证 TXT 没有图片入口、取消删除保留文件、确认删除仅删除指定记录、图片页删除后返回空列表。该 fixture 不联网，不使用用户下载目录。

新增的瀑布流 UI 回归使用 `--ui-test-file-library --ui-test-file-gallery-many`，在同一个隔离目录中生成正方形、竖幅、横幅图片与普通文本文件。预览图片的顺序为 `sample.png`、`portrait.png`、`landscape.png`。测试使用控件存在性、选择数量、当前预览文件名与页码等待状态变化，不使用固定休眠：

| UI 用例 | 验证的行为 |
| --- | --- |
| `testGalleryBatchDeletionCanBeCancelledAndPreservesUnselectedFiles` | 选择两张图片，取消确认后仍保留两张选择；再次确认只删除这两张，未选图片和 TXT 保留 |
| `testGallerySelectAllUsesSearchResultsAndDropsHiddenSelection` | 先选中一张图，再搜索另一张；隐藏图的选择被清除，全选只针对搜索结果，删除后清空搜索可再次看到其他图片和 TXT |
| `testGalleryPreviewDeletesCurrentPageAndKeepsPagingRemainingImages` | 从第一张滑到第二张并删除当前图，预览仍停留在剩余图片，页码总数更新为两张并能继续左右翻页 |

在 Mac 完成 `bash ios/setup.sh` 后执行（将 simulator ID 换为本机可用设备）：

```bash
xcodebuild test \
  -workspace ios/NiceVideos.xcworkspace \
  -scheme NiceVideos \
  -destination 'platform=iOS Simulator,id=SIMULATOR_ID' \
  -only-testing:NiceVideosTests/FileLibraryTests \
  -only-testing:NiceVideosTests/FileRemoteDeletionTests \
  -only-testing:NiceVideosUITests/FileLibraryUITests
```

上述 XCTest 与 UI 用例由 macOS CI 执行，验证记录以对应提交的 Actions 结果为准，不能把源码静态检查当作模拟器通过记录。

### 单独执行本次瀑布流回归

在仓库根目录运行 `bash ios/setup.sh`，再用 `xcrun simctl list devices available` 查询一个 iPhone 模拟器的 UDID，替换下方 `SIMULATOR_ID`。运行完整 `FileLibraryUITests` 会同时覆盖原有单图删除与三个新增回归：

```bash
xcodebuild test \
  -workspace ios/NiceVideos.xcworkspace \
  -scheme NiceVideos \
  -destination 'platform=iOS Simulator,id=SIMULATOR_ID' \
  -only-testing:NiceVideosUITests/FileLibraryUITests
```

测试会自行创建独立图片和文件，无需连接局域网服务。此文档提供执行步骤；实际是否通过须查看该命令或对应提交的 CI 结果。

### 手动验收图片浏览与选择

以下步骤可分别在主版和 iOS 15 版执行，使用已下载的图片与文件：

1. 准备至少三张图片（横图、竖图、正方形各一张）和一份 TXT，进入“图片与文件”的“本地”位置及“全部”类型。图片应直接以缩略图瀑布流展示，普通文件仍有独立文件行；切换为“图片”后仅剩图片。
2. 点击右上角“选择”，依次勾选其中两张。核对勾选标记、已选数量与删除按钮，先取消删除确认，确认图片和选择均保留；再确认删除，核对两张图片消失，未选图片、TXT 和服务器原图保留。
3. 重新下载已删图片，选中一张，再搜索另一张的独有文件名。核对隐藏图片不再计入选择；点击“全选”只选择搜索结果，删除后清空搜索，核对隐藏图片仍在。
4. 退出选择模式，打开一张图片并左右滑动。删除正在查看的中间一张，核对页码总数减少、剩余图片仍能翻页；删除最后一张时预览关闭，返回空图片状态。
5. 选中图片后切换位置或类型，再返回本地图片，确认旧选择不会混入后续删除。删除确认弹出时取消，不能产生任何文件删除。
6. 在包含多张高分辨率图片的图库快速滚动、切换横竖屏、返回再进入，确认缩略图不串图、界面可响应；损坏图片显示占位或错误状态，并可选中清理。用 Xcode 的内存工具检查重复滚动时的驻留内存，不能仅以小 fixture 的 UI 测试代替大图库性能验收。

iOS 15 的兼容性编译与文件模型检查可独立运行：

```bash
bash ios15/check-files.sh
bash ios15/setup.sh
xcodebuild \
  -project ios15/NiceVideos15.xcodeproj \
  -scheme NiceVideos15 \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO build
```

`ios15/check-files.sh` 验证文件存储与模型；iOS 15 的瀑布流操作还需按上述步骤在设备或模拟器验收，主版 UI 测试不能代替该版本的运行验证。

## 真机与服务端联调

| 场景 | 操作 | 通过标准 |
| --- | --- | --- |
| 图片下载与离线查看 | 新服务端媒体目录放 JPEG、PNG，App 下载后断网打开 | 本地仍显示图片，名称与大小正确，视频列表不混入图片 |
| 图片批量下载 | 图片筛选和搜索后点一键下载，再停止排队/取消单项 | 只处理可见图片；最多两项并发；取消后队列状态能结束，不影响普通文件 |
| 远程批量清理 | 完整下载多张图片后点删除远程已下载图片，先取消再确认 | 取消无删除；确认只清理已确认图片，服务器列表更新，本地仍可离线查看 |
| 图片版本替换 | 下载后把服务端同名图片换为同尺寸不同内容，再确认旧列表删除 | 服务器拒绝旧版本；新图保留，App 显示失败并刷新 |
| 本地内容变化 | 下载后在系统文件中将副本改为相同尺寸不同内容，再清理远程 | 内容核验失败，远程原图保留 |
| 切服/旧确认 | 确认弹窗或批次运行中切换服务器，包括 A→B→A | 旧确认不复用；剩余操作停止，当前服务器列表刷新 |
| 旧文件版本 | 升级前已有下载记录，服务端升级后再次刷新 | 旧图仍可查看；重新下载当前版本后才可远程删除 |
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
