# HandSync iOS 发送端

录屏裁手牌 ROI → JPEG → WebSocket `roi_frame` 实时直传，与 Android 发送端（实时版）行为一致：
**稳定确认 200~350ms（缩略图变化检测，不过滤提牌/拖动过程）+ 持续变化 700ms 兜底发帧 +
画面变化即发（最快 intervalMs 一帧）+ 相同帧 2s 内跳过**。
裁剪模式两种：`横条`（handSpan 只裁左右空白，麻将/跑得快）与 `矩形`（contentRect 四边去透明/纯色背景，十三张/扇形/多排）。
Android 接收端不变，直接可用（同一房间、同一协议）。

## 组成

| 目录 | 内容 |
|---|---|
| `project.yml` | XcodeGen 工程定义：`HandSync`（App）+ `BroadcastExtension`（Broadcast Upload Extension） |
| `App/` | SwiftUI 界面：激活码/服务器、广播启动按钮、实时状态、ROI 校准滑条、直传参数 |
| `Extension/` | 广播上传扩展（系统独立进程）：`SampleHandler` + `SyncClient`（WebSocket）+ `FrameProcessor`（裁剪/压缩） |
| `Shared/` | 两 target 共用：`SharedConfig`（App Group 配置）、`SharedState`（状态共享）、`RoiTrim`（handSpan/contentRect/thumb 移植） |

## 在 Mac 上构建

1. 装 XcodeGen：`brew install xcodegen`
2. 生成工程并打开：
   ```bash
   cd handsync/ios
   xcodegen generate
   open HandSync.xcodeproj
   ```
3. Xcode 里选中 `HandSync` target → Signing & Capabilities → 勾选 **Automatically manage signing** 并选你的开发者团队；`BroadcastExtension` target 同样操作。
   - App Group `group.com.test.handsync` 已写进 entitlements，Xcode 会自动申请（免费个人账号也可用）。
4. **必须用真机**（模拟器不支持屏幕广播）：连 iPhone → 选 `HandSync` scheme → Run。

## 使用

1. Android 接收端先进房间（记住 6 位激活码）；iOS 端填同一激活码。
2. 点界面上方的圆形广播按钮 → 系统弹窗选「手牌同步」→ **开始广播**。
   - iOS 15+ 弹窗里选「手机屏幕」（整个屏幕）；选「单个 App」时游戏画面可能被系统加密成黑帧（App 状态栏会提示）。
3. 切到游戏横屏游玩，手牌区域实时传到接收端（自动去空白/纯色背景）。
4. 停止广播：控制中心红色状态条 → 结束（会自动通知接收端隐藏）。

## 参数（与 Android ceshi profile 对齐）

- ROI 默认 `(0.005, 0.80, 0.998, 1.00)`（横屏底部整条手牌区），可在 App 里用滑条微调，改完需重新开始广播。
- 最大宽 1280px、JPEG 质量 75、发送周期 200ms、单帧上限 140KB（超限自动降质最低 40 → 缩 3/4 重压 → 丢帧）。
- 稳定确认默认 250ms（可调 200~350ms）：画面安静 ≥ 该值立即发最新帧；提牌/拖动等持续变化每 700ms 兜底发一帧，不长时间等待稳定。
- 裁剪模式：`横条`（麻将/跑得快，只裁左右空白，高度不变）；`矩形`（十三张/扇形扑克：先在 ROI 校准把区域框住整副手牌，再选「矩形」，四边自动去透明/纯色背景，等比裁剪不变形）。
- 服务器默认 `ws://146.56.235.162:8080/ws`，可在 App 里改。

## iOS 平台限制（与 Android 的差异）

- **每次都要手动开始广播**：iOS 不允许 App 静默录屏，广播由用户在系统弹窗里启动；扩展是独立进程，游戏在前台时它在后台持续工作。
- **扩展内存约 50MB 上限**：本实现每帧只保留一份 ROI RGBA 缓冲，实测占用很小；超限系统会直接结束广播。
- **黑帧检测**：游戏禁录 / 选了「单个 App」时画面全黑，扩展连续 10 帧全黑后在 App 状态区提示（广播不中断）。
- 改激活码 / ROI / 参数后需要**重新开始广播**才生效（扩展只在启动时读一次配置）。
- 广播时状态栏有红色指示条，属系统行为，无法隐藏。
