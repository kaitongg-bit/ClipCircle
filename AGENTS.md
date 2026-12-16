# AGENTS.md

给要帮用户**构建、安装、维护**这个项目的 AI agent 看的说明。人类用户请读 [使用说明.md](使用说明.md)。

## 一句话

秒截是个 macOS 菜单栏 App：一直把最近 N 秒的屏幕画面编码后存在内存里，按 `⌥⇧R` 把这段写成 MP4。你要做的事是**把它构建好、装到 `/Applications`、然后引导用户手动授权屏幕录制**。

## 你做不到的那件事：屏幕录制权限

**授权这一步必须由人类在系统设置里点击，任何脚本、CLI、API、GUI 自动化都替代不了。** 不要尝试下面这些，全部会失败或者更糟：

- 直接改 `~/Library/Application Support/com.apple.TCC/TCC.db` —— 受 SIP 保护，且属于绕过系统安全边界，禁止。
- 用 `osascript` / 各种 GUI 自动化去替用户点「允许」——即使技术上可行，也不该由 agent 代用户授予隐私权限。
- 反复重试 `SCStream.startCapture()` 期待它某次成功 —— 被拒绝后系统不会再弹窗，只会一直返回 `-3801`。

你该做的是：构建 → 安装 → 启动 → **读日志判断状态** → 把授权步骤明确讲给用户，然后等用户确认。

## 标准流程

```bash
# 1. 构建（需要 Xcode 命令行工具：swiftc）
./build.sh

# 2. 安装（覆盖前先退出旧实例）
killall ClipCircle 2>/dev/null
rm -rf /Applications/秒截.app
cp -R 秒截.app /Applications/

# 3. 启动
open -a /Applications/秒截.app
```

### 判断当前到底是哪种状态

```bash
log show --last 1m --predicate 'process == "ClipCircle"' 2>/dev/null | grep "ClipCircle\]"
```

- 出现 `capture started 1920x1080` → 已授权、正在录，可以直接进入验收。
- 出现 `start failed: ... -3801 "用户拒绝了应用程序、窗口、显示器捕捉的TCC"` → 没权限，把下面的步骤讲给用户。

界面上也能看出来：屏幕上那颗圆点 **白圈+跳动红点**＝正常，**橙色**＝缺权限，**灰色**＝被暂停。

### 需要讲给用户的授权步骤

1. 打开 **系统设置 › 隐私与安全性 › 录屏与系统录音**。
2. 在列表里把「秒截」打开；如果列表里没有，点左下角 **+** 添加 `/Applications/秒截.app`。
3. **完全退出 App 再重新打开**（右键小圆点 →「退出」，或 `killall ClipCircle`）。
4. 屏幕右侧圆点变成白圈+红点即成功。

如果之前被拒绝过、怎么点都不生效，可以清掉这条记录让系统重新认一次（这不会绕过任何确认，只是删除历史决定）：

```bash
tccutil reset ScreenCapture com.local.miaojie.clipcircle
```

然后重新 `open -a /Applications/秒截.app`，系统会重新弹一次授权提示。

## 验收（自动化冒烟测试）

项目内置了一个自测开关，不用人去点圆点：

```bash
CLIP_TEST=1 /Applications/秒截.app/Contents/MacOS/ClipCircle > /tmp/clip.log 2>&1 &
sleep 16
grep -E "TEST_SAVED|TEST_FAIL|写入完成" /tmp/clip.log
```

跑起来后第 13 秒自动触发一次保存，把结果打到 stdout 后退出。成功的标志：

- `写入完成 video=N/N audio=M/M` —— 两条轨都写全了，没有卡在末尾（N 和 M 相等说明没丢帧）。
- `TEST_SAVED /Users/<...>/Movies/高光片段/片段 <时间>.mp4`

再用 AVFoundation 或 `mdls` 校一下产物：时长应等于缓冲区设定值（默认 10.00 秒），有 `vide`（avc1）和 `soun`（aac）两条轨。

⚠️ 自测会往用户的片段文件夹写真文件，**验收完请删掉这些测试产物**，不要留在用户目录里。

## 签名：改代码之前先看这一段

macOS 把屏幕录制权限记在**代码签名身份**上。

- `build.sh` 优先用本机的 `Apple Development` 证书签名，身份固定（Team ID + Bundle ID），重新编译后权限依然有效。
- 找不到证书时退回 ad-hoc 签名，此时**每次重新编译都会被系统当成新 App，权限立刻作废**，必须让用户重新授权一次。

所以：如果你要改代码再重建，先确认 `build.sh` 里走的是证书签名分支（看它输出的 `→ 签名（...）` 那行）；如果走了 ad-hoc，务必提前告诉用户「重建后要再授权一次」，别让他以为坏了。

另外别改 `CFBundleIdentifier`（`com.local.miaojie.clipcircle`）—— 它同时是 TCC 记录的键和偏好设置的域，一改权限和设置全部丢失。

## 硬性约束

- **不要提交构建产物**：`秒截.app/`、`clipcircle`、`*.zip` 都已在 `.gitignore` 里，保持这样。
- **不要提交用户的录像**：`~/Movies/高光片段/` 里的 mp4 属于用户隐私，任何情况下都不要读取内容上传、不要贴进 issue。
- **不要引入网络请求**：这个 App 的全部处理都在本地，加任何上报/统计都违背它的定位。
- 改 `main.swift` 时保持在单一文件、只依赖系统框架（`ScreenCaptureKit` / `VideoToolbox` / `AVFoundation` / `AppKit` / `Carbon`），不要为了个小功能引入 SPM 依赖。

## 代码里三个必须保留的“反直觉”处理

改代码时容易“顺手优化”掉，改了就出 bug：

1. **系统音频 buffer 必须深拷贝**（`Recorder.deepCopy`）。直接把 `SCStream` 给的音频 `CMSampleBuffer` 攒在数组里，约 1.2 秒后系统就不再送音频了——因为没有把 buffer 归还。视频帧没这个问题（它们立刻被编码掉了）。
2. **音频 timing 的 `duration` 是每采样帧的时长**（`Recorder.deepCopy` 里除以 `frameCount`）。系统给的是整段时长，直接塞进去会让时长乘上帧数（960 倍），AAC 编码随即卡死。
3. **两个 `AVAssetWriterInput` 要用 `requestMediaDataWhenReady` 各自拉取**（`Feeder`）。在一个循环里死等 `isReadyForMoreMediaData` 再按时间戳交替 append，写入器会等另一条轨，最后几个帧永远写不进去。
## 掉线自愈（v1.1 加的，别删）

息屏、睡眠、锁屏、换显示器之后，macOS 会**悄悄**掐掉 `SCStream`：不抛错、不回调、日志里什么都没有，`state` 还停在 `.running`，但再也不送帧。用户看到的现象就是按热键只弹「正在准备捕获，稍等 2 秒再按一次」，按多少次都不成功。

现在有四道保险：

1. `withTimeout(8)` 包住 `SCShareableContent` 和 `startCapture()`。这两个 async 调用在息屏后可能**永不返回**，没有超时就会永久卡住，而且拿不到任何日志。
2. 监听 `didWake` / `screensDidWake` / `com.apple.screenIsUnlocked` / `didChangeScreenParameters`，醒来或解锁 1.5 秒后调用 `restart()` 重建流。
3. 60 秒一次的健康检查：醒着、没锁屏，却 180 秒没收到一帧 → 重建。
4. 按热键时如果缓冲是空的，或屏幕不可用且帧龄超过 30 秒 → 当场重启并明确告诉用户「等 1 秒再按」，而不是只弹一句提示就完事。
5. `finishWriting` 有 20 秒超时。否则一次导出卡住会让 `state` 永远停在 `.saving`，之后所有按键都落进「准备捕获」分支。

判断屏幕是否可用要用 `CGDisplayIsAsleep` + `CGSessionCopyCurrentDictionary()["CGSSessionScreenIsLocked"]`，**不要**只看 `frameAge`——画面完全静止时本来就一帧不产，误判会白清空缓冲区。

## 唤醒后不要弹权限框（v1.2）

macOS 刚睡醒的一瞬间，`SCShareableContent` 往往返回**空的显示器列表**。别把它当成"没权限"——原来这里直接抛错，界面就弹出「需要屏幕录制权限」，用户每次合盖再打开都被吓一次。现在的处理：

- 显示器列表为空时等 0.7 秒重试，最多 6 次（约 4 秒），仍为空才抛 `code 10`。
- 只有 `-3801` / `-3802` / declined / not authorized 才算真没权限，并且**每次启动只弹一次**权限框。
- 其余所有失败一律走 `scheduleQuietRetry()`：2s → 4s → 8s → 15s → 30s 退避，不弹窗、不 `activate` 抢焦点；成功启动后清零。
- 唤醒通知会连发（`didWake` + `screensDidWake`），`revive()` 用 `reviveWorkItem` 去重，避免两条流互相打架。
