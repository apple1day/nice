# NiceVideos iOS 1.3.13 播放验收

版本：**1.3.13（25）**。本次工作修复自动化播放测试的重复点击风险，并补齐结果判定。
修复前的 [CI 46173119543](https://github.com/apple1day/nice/actions/runs/46173119543)
对应提交 `4338d078fc0a2eaa0604642d301c3c7da54b1a4b`，于 2026-11-28 通过。
**本次修改的 CI 与 iPhone 14 原片验收均须单独记录，当前状态为待验证。**

## 1. 测试动作约束

旧实现将“显控、点击、等待 2–3 秒”整体重试。第一次点击已经生效而观察较晚时，
下一次点击会反转播放/暂停或全屏状态；VR 按钮还可能由进入全景变成打开设置。

新的 `PlaybackControlAction` 将两个阶段分开：

1. 目标尚未满足时，可以重试显控及就绪检查。此阶段不得激活目标按钮。
2. 目标可用后只发出一次实际动作。随后仅等待完成条件，超时即失败。

目标已经满足应为零次动作；准备失败也应为零次动作。点击后超时必须保留“一次动作”的事实，
不能为了通过测试而重发。可见性检查应考虑 `isHittable`，不能仅凭无障碍树中 `exists` 判定控件正在屏幕上可点。

普通播放 UI 测试继续使用原有 4 秒控制栏自动隐藏时间。
大文件运动采样沿用已有的 DEBUG 扩展显控参数；它不能代替默认显控时间下的触摸验收。
新增两项真实触摸回归将完成条件延迟 3.5 秒才交给测试判断：暂停/恢复读取独立播放状态探针，
全屏/VR 则先暂停，让控制栏按正常暂停策略保持可见；原有播放中全屏、旋转和拖动测试继续覆盖 4 秒自动隐藏窗口。

## 2. 模拟器验收矩阵

下表是本次及相关现有测试应满足的条件；“待运行”不代表已通过。

| 场景 | 通过条件 | 覆盖位置 | 本次结果 |
|---|---|---|---|
| 状态更新或观察晚于旧重试间隔 | 完成条件延迟超过 3 秒时，目标动作仍恰好一次；最终状态正确 | `PlaybackControlActionTests`、延迟观察 UI 回归 | 待运行 |
| 点击后永不达到目标 | 超时失败，目标动作恰好一次，不自动补点 | `PlaybackControlActionTests` | 待运行 |
| 目标状态开始时已满足 | 不触发目标动作 | `PlaybackControlActionTests` | 待运行 |
| 控件需要多次准备才能就绪 | 准备可重试，目标动作仍只有一次 | `PlaybackControlActionTests` | 待运行 |
| 控件持续不可用 | 准备失败，不触发目标动作 | `PlaybackControlActionTests` | 待运行 |
| 暂停与恢复 | 每次请求只触发一次，等待期间不被第二次点击反转 | `PlaybackScrubbingUITests` | 待运行 |
| 暂停状态拖动及切换 SBS | 暂停保持；每次拖动只提交一次 seek；切换格式保留进度，不重建播放实例 | `PlaybackScrubbingUITests` | 待运行 |
| 全屏、横竖屏与下一视频 | 全屏结果稳定；旋转和换片后仍可拖动进度 | `PlaybackScrubbingUITests` | 待运行 |
| 4K HEVC、样本位于 4 GiB 之后 | 普通播放、进入双眼 VR、退出 VR 后均观察到两组不同的左右眼像素；进入 VR 不意外打开设置 | `MovingMovieUITests` | 待运行 |
| 全景环顾、回正与保存位置恢复 | 左右眼持续变化，回正正确，续播保持原位置 | `MovingMovieUITests` | 待运行 |
| 8K24 / 8K60 及 HEVC B 帧 | 保留现有直接 HEVC、VLC 缓冲与 GPU 运动回归 | `ios/test.sh vr-motion` | 待运行 |
| iPhone Release 构建 | 真机 SDK 编译、arm64 检查、IPA 完整性检查成功 | iOS CI 的 `Build iPhone IPA` | 待运行 |

单次动作策略测试中的“永不完成”和“不可用”是预期失败路径：测试应断言收到正确错误及动作次数，
因此这些回归测试本身应通过。

### 在 Mac 上运行

从仓库根目录执行。需要已安装 Xcode、iPhone 模拟器、XcodeGen、CocoaPods 和 FFmpeg。

完整验收与 CI 使用同一入口：

```bash
bash ios/test.sh
```

如需先检查本次涉及的测试，可生成资源与工程后仅运行三个测试类：

```bash
bash ios/Tests/generate-fixtures.sh
bash ios/setup.sh
xcrun simctl list devices available
playback_device_id='替换为上一步列出的 iPhone 模拟器 UUID'
xcodebuild -workspace ios/NiceVideos.xcworkspace -scheme NiceVideos \
  -destination "platform=iOS Simulator,id=$playback_device_id" \
  -derivedDataPath ios/DerivedData \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO \
  -only-testing:NiceVideosUITests/PlaybackControlActionTests \
  -only-testing:NiceVideosUITests/PlaybackScrubbingUITests \
  -only-testing:NiceVideosUITests/MovingMovieUITests test
```

定向通过后再执行完整验收。若按 CI 的两阶段顺序运行，应先
`bash ios/test.sh vr-motion`，再 `bash ios/test.sh remaining-after-vr`；后者依赖前者生成的工程及样片。
不能将只跑定向用例的结果写成完整 CI 已通过。

失败时保留测试名、完整错误、屏幕截图、无障碍层级及 `.xcresult`，并注明是“准备不可用”还是“已点一次后结果超时”。
CI 的 `ios-test-results` 包含测试结果与日志；新提交的两个 job 均成功后再填入下方记录表。

## 3. iPhone 14 原片验收

使用用户此前出现“进度条走、声音正常、画面不动”的原片，保留原编码和原存放位置。
至少记录一段 3–5 GB 的 8K HEVC 左右 SBS 原片；若文件超过 4 GiB，明确记录实际字节数。
合成片、4 GiB 后样本读取测试和转码后的兼容副本分别记录，不能替代原片结果。

### 测试步骤和通过条件

以下时长与阈值是本项目用于本轮验收的判定要求，不是已经取得的性能结果。

| 步骤 | 操作 | 通过条件 |
|---|---|---|
| 安装确认 | 保留原 Team 与 Bundle ID，覆盖安装本次提交构建 | 版本显示 1.3.13（25），记录实际提交 SHA；旧文件和进度仍在 |
| 首次打开 | 从「文件」普通播放，再单击进入 360° / 左右 SBS / 双眼 | 两眼均有与片源一致的动态图像和声音；没有意外打开 VR 设置 |
| 连续播放 | 在此前故障位置前后连续播放至少 3 分钟；保持前台 | 没有进度前进而画面连续停住超过 1 秒；不黑屏、不只更新一眼；声音与画面没有持续扩大偏差 |
| 暂停与恢复 | 每次仅单击一次，至少各 3 次；等待后再做下一步 | 暂停保持，恢复后持续出新画面；没有自行反转状态 |
| 前后跳转 | 前进/后退 15 秒；再拖动至中段及临近结束 | 每次操作仅跳转一次；位置正确并恢复双眼运动；暂停时跳转仍保持暂停 |
| 退出与重进 VR | 单击退出、重新进入，并切换横竖屏 | 投影模式与全屏状态正确；进度不意外归零；无残留设置页 |
| 播完重播 | 跳至片尾并等待结束，再重播 | 重播有新的动态图像，双眼都更新，不只恢复声音 |
| 锁屏及后台恢复 | 锁屏或切到后台，再返回并手动继续 | 状态正确，恢复后连续出画；没有旧会话声音或资源残留 |

遇到解码器回退或画质自动降档，记录前后 `route`、`output`、`loadID` 与发生时间。
允许的回退不等于原路径已通过；应记录最终播放路径及实际画质。

### 连续呈现证据

在 VR 稳定播放后，至少在约 30 秒、60 秒和 180 秒各复制一次「VR 设置 → 复制播放诊断」。
复制诊断时让视频继续播放；画面故障出现时立即再取一份，并记录对应片内位置。
需要分别判断以下三个环节：

| 诊断字段 | 用途 | 不能据此直接判定的事项 |
|---|---|---|
| `session`、`app`、`device`、`iOS`、`fileBytes`、`track` | 核对版本、设备、素材和同一次会话 | 不能只凭相同版本号确认是本次提交 |
| `phase`、`media`、`route`、`mode`、`loadID`、`videoReady` | 判断媒体时钟、路径与是否重新打开 | `media` 前进或 `videoReady=1` 不代表画面持续更新 |
| `decoded`、`displayed`、`deliveredFPS`、`copied`、`copyAge`、`framePTS`、`buffer` | 判断解码和交付进展；部分字段仅对应特定解码路径 | VLC 的 `displayed` 或交付帧率不等于手机屏幕呈现帧率 |
| `recvID`、`acceptID`、`submitID`、`completeID`、`uniqueGPUFrames` | 定位取帧、接收、提交与 GPU 完成环节 | GPU 完成不能替代屏幕上屏证据 |
| `presentID`、`presentAgeSec`、`presentFPS`、`maxPresentGapMs` | 真机上新的源视频帧实际呈现节奏 | `NA` 不能按通过处理；转头重绘同一帧不算新视频帧 |
| `thermal`、`gpuFailures`、`gpuError`、`noDrawable`、`gpuBusy` | 解释温度或渲染阻塞；结合相邻样本比较 | 单次累计计数不能直接换算故障率 |

对 Metal 双眼路径，本轮连续性通过条件为：稳定播放区间中 `presentID` 持续增长，
且上述三个采样点的 `presentFPS` 达到目标帧率的 90% 以上、`maxPresentGapMs` 不超过 250 ms。
这里的目标帧率取原片帧率和诊断 `drawFPS` 中较低者；`drawFPS` 是配置的绘制目标，不是实测吞吐，
不得把它替换为较低的实测帧率来降低门槛。例如 24 fps 原片配 30 Hz 绘制时以 24 fps 为目标，
60 fps 原片配 30 Hz 绘制时以 30 fps 为目标。排除主动暂停、跳转、旋转和解码器切换的过渡窗口，
过渡结束后应重新采样。数值达标仍须同时通过双眼画面和声音观察。
若指标缺失或不达标，记录为“待补证”或“不通过”，不能改用 `deliveredFPS` / GPU 帧率代填。

模拟器诊断明确输出 `presentID=NA` 和 `presentation=unavailable-on-simulator`。
因此模拟器测试可以证明所覆盖的逻辑、触摸和画面变化，无法完成上述真机呈现验收。

## 4. 验收记录

| 项目 | 记录 |
|---|---|
| 本次提交 SHA / 分支 | 待填写 / `feat/ios-sbs-vr-playback` |
| 本次 CI run / test job / iPhone job | 待验证 |
| 定向回归结果与 `.xcresult` | 待验证 |
| 设备 / iOS / 安装时间 | iPhone 14 / 待填写 / 待填写 |
| 原片字节数 / 分辨率 / 帧率 / 编码 / SBS 排列 | 待填写 |
| 故障复现位置 / 验收时间区间 | 待填写 |
| 实际路径 / 解码器回退 / 输出尺寸 | 待填写 |
| 30 秒、60 秒、180 秒的原始诊断 | 待附 |
| 三次 `presentFPS` / `maxPresentGapMs` | 待填写 |
| 暂停、跳转、VR 切换、重播、后台恢复结果 | 待填写 |
| 结论 / 尚未覆盖场景 | 待真机验收 |

合并前至少应确认本次提交的完整 CI 通过，并明确记录真实原片验收结论。
若本轮只完成自动化测试修复，交付说明应写清“测试修复已验证，iPhone 14 原片持续出画待验收”。
