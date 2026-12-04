# 视频、图片与文件下载服务

基于 Go 标准库实现的在线视频网站，**后端 API** 与 **前端静态页面** 完全分离。

## 目录结构

```
videos/
├── main.go          # 后端：Go HTTP 服务（API + 静态托管）
├── go.mod
├── static/          # 前端：纯静态页面（HTML/CSS/JS）
│   ├── index.html
│   ├── style.css
│   └── app.js
├── file_downloads.go # 图片与普通文件的独立列表/下载接口
└── README.md
```

## 运行

```bash
cd videos
go run .            # 或 go build -o video-site . && ./video-site
```

打开浏览器访问 http://localhost:8106

### 环境变量

| 变量 | 说明 | 默认值 |
|------|------|--------|
| `PORT` | 监听端口 | `8106` |
| `VIDEO_DIR` | 视频、图片和普通文件存储目录 | `/Users/even/mine/down` |
| `STATIC_DIR` | 前端目录 | `./static` |
| `DATA_DIR` | 服务端下载历史目录 | `./data` |

## 后端 API

| 方法 | 路径 | 说明 |
|------|------|------|
| `GET` | `/api/videos` | 获取视频列表（名称、大小、播放/下载地址） |
| `GET` | `/api/stream/{name}` | 流式播放，支持 HTTP Range（拖动进度） |
| `GET` | `/api/download/{name}` | 以附件形式下载 |
| `GET` | `/api/files` | 图片及其他非视频文件列表，返回 `files` 数组 |
| `GET` / `HEAD` | `/api/file-download/{name}` | 下载图片或普通文件，支持 Range；不提供删除操作 |
| `POST` | `/api/upload` | 上传视频（multipart，多文件） |
| `DELETE` | `/api/videos/{name}` | 删除视频 |

已内置路径穿越防护（仅允许访问 `VIDEO_DIR` 内文件）与 CORS 头，便于前后端独立部署。

## iOS 图片与普通文件

把图片、PDF、ZIP、文本等文件放入 `VIDEO_DIR` 指向的目录根层，更新并重启这个 Go 服务后，
在 NiceVideos 完整版或 iOS 15 精简版的「文件」页刷新。App 沿用现有服务器地址。
下载完成的图片可以查看；其他文件显示名称和大小，不提供预览。
App 的「删除」仅删除手机副本，服务器原文件保留。

`/api/files` 使用独立接口，原 `/api/videos` 继续只返回视频，旧版 iOS 与 Android 客户端无需改变。
文件列表忽略子目录、隐藏文件、符号链接和特殊文件。图片格式通过文件扩展名标记；图片能否显示由手机解码能力决定，
损坏或无法解码的图片仍可在 App 中删除。SVG 等其余类型作为普通文件下载。

接口示例：

```json
{"files":[{"name":"照片.jpg","size":2048,"contentType":"image/jpeg","downloadUrl":"/api/file-download/%E7%85%A7%E7%89%87.jpg","kind":"image"}]}
```

如果 App 提示服务器暂不支持文件列表，确认运行的是更新后的服务（`go run .`，或重新 `go build` 后启动）；
仅更新手机 App 不会让旧服务出现这个新接口。

## 使用

1. 点击右上角「上传视频」添加视频（或把文件直接放进 `VIDEO_DIR` 指向的目录）。
2. 点击卡片「播放」在线观看，支持进度拖动（基于 Range 请求）。
3. 点击「下载」保存视频。
4. 点击「删除」移除视频。
