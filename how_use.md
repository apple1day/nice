# NiceVideos：两台固定手机的安装与强制续签

## 1. 日常直接执行

先按 **⌘Q 完全退出 Xcode**，用数据线连接并解锁目标手机；首次连接请在手机上选择“信任”。在公司 Mac 的仓库目录执行：

```bash
cd /Users/even/mine/anxiong/app/git_nice
git switch main
git pull --ff-only origin main
```

### iOS 完整版 → xiong

```bash
bash refresh-ios-signing.sh
```

固定设备：`00008110-00016DD90AD8401E`。构建 `ios` 下的 `NiceVideos`，自动强制续签并覆盖安装。

### iOS 15 版 → 123

```bash
bash refresh-ios15-signing.sh
```

固定设备：`15c7218f4662ee07d73eebeb2c6a8d55fb8e46c8`，来自此前 iOS 15.8.4 真机日志。构建 `ios15` 下的 `NiceVideos15`，自动强制续签并覆盖安装。

两台设备可以同时连接。入口按固定硬件 UDID 选择手机；目标未连接、不可用或系统不兼容时停止，不会自动换另一台。两个脚本都可从其他目录用绝对路径执行，工程始终以脚本所在仓库为准。

| 入口 | 安装版本 | 固定硬件 UDID | 默认 Bundle ID |
| --- | --- | --- | --- |
| `refresh-ios-signing.sh` | iOS 17+ 完整版 | `00008110-00016DD90AD8401E` | `com.anxiong.nicevideos` |
| `refresh-ios15-signing.sh` | iOS 15+ 版 | `15c7218f4662ee07d73eebeb2c6a8d55fb8e46c8` | `com.anxiong.nicevideos15` |

Bundle ID 和 Team 默认读取本机已有工程，保留原安装身份。若终端已设置 `TEAM`、`DEVELOPMENT_TEAM`、`TEAM_IOS` / `TEAM_IOS15` 或 `BUNDLE_IOS` / `BUNDLE_IOS15`，仍按通用脚本规则优先采用这些值；固定入口中的设备 ID 始终优先于设备环境变量。脚本会覆盖安装，不会先卸载 App；请继续使用现装 App 的 Team 和 Bundle ID，以保留本地下载和设置。

## 2. 首次准备

Mac 需要安装并启动过 Xcode，完成组件安装，在 Xcode → Settings → Accounts 登录原 Apple ID。已能运行这两个项目的 Mac 通常无需重复安装依赖。

完整版依赖：

```bash
brew install xcodegen cocoapods
```

iOS 15 版依赖：

```bash
brew install xcodegen ios-deploy
```

脚本还需可用的 `python3`。iOS 17+ 安装使用 Xcode 自带的 `devicectl`；iOS 15/16 安装使用 `ios-deploy`。iOS 16+ 真机还需开启“开发者模式”。

本机工程已经配置 Team 时，直接用第 1 节的一行命令。首次生成工程、脚本提示“尚未选择明确的开发团队”时，可按原签名身份指定 Team：

```bash
bash refresh-ios-signing.sh --team 8S268HD8GR
```

```bash
bash refresh-ios15-signing.sh --team 8S268HD8GR
```

`8S268HD8GR` 是此前续签使用的 Team；只有现装对应 App 也使用该 Team 时才用以上参数。如果某版本原来使用其他 Team，填写那个原值。日常入口不强行覆盖已有 Team 或自定义 Bundle ID。

## 3. 执行过程与结果

流程与 Cassette 的强制续签类似：

1. 核对指定真机、依赖、工程 Team 和 Bundle ID，更新工程与依赖；准备失败时尚未移走签名缓存。
2. 备份当前 Team 下所选 App 的专用描述文件，再移走这些缓存，保留共享通配符描述文件和其他 App/Team 的缓存。
3. 使用独立的新构建目录请求签名资产并重新编译。
4. 核验实际 App 签名、描述文件中的 Bundle ID、Team、目标 UDID 和有效期。
5. 覆盖安装到指定手机，输出描述文件 UUID、创建时间、实际到期时间、剩余天数及是否延长。

备份和日志位于本次输出的桌面 `NiceVideos-Profiles-*` 目录。构建、签名校验或安装失败，以及可捕获的中断，会尝试恢复尚未安装成功版本的旧描述文件；恢复不会覆盖 Xcode 新生成的同名文件。强制终止进程、断电后可按下面的命令手动恢复缓存。

**实际是否续期，以本次 App 中的到期时间为准。** 新 UUID 或重新安装成功不等于有效期已延长。若 Apple/Xcode 仍返回相同或更早的日期，脚本会显示“未延长”；兼容原 `--renew` 行为，安装成功仍返回 `0`。没有可比较的旧文件时会明确提示，不猜测原签名日期。

## 4. 通用命令与恢复

固定入口已经带上强制续签选项。需要查看或复用底层命令时，等价写法如下：

```bash
sh refresh.sh --force-renew --variant ios --device-ios 00008110-00016DD90AD8401E
```

```bash
sh refresh.sh --force-renew --variant ios15 --device-ios15 15c7218f4662ee07d73eebeb2c6a8d55fb8e46c8
```

`--force-renew` 与原有 `--renew` 等价，均会处理缓存、重新构建、签名并安装。单独运行 `sh refresh.sh` 仍只重置缓存，不会安装。

需要手动恢复时，将目录替换为本次输出的实际备份路径：

```bash
sh refresh.sh --restore "$HOME/Desktop/NiceVideos-Profiles-实际备份目录"
```

查看用法：

```bash
bash refresh-ios-signing.sh --help
bash refresh-ios15-signing.sh --help
sh refresh.sh --help
```

固定入口只接受 `--team` 和帮助参数。更换手机时应明确更新对应入口中的 UDID；临时安装到其他设备可使用通用 `refresh.sh` 的设备参数。
