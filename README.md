# NativeTrackpad

原生 macOS 触控板手势工具。使用私有 `MultitouchSupport` 读取触点，用只读 `CGEventTap` 获取 Force Touch 压力，再投递键盘动作。不依赖 BetterTouchTool、DSH 或其他第三方库。

## 手势映射

| 手势 | 动作 |
| --- | --- |
| 双指并拢 | 复制 Command-C |
| 双指分开 | 粘贴 Command-V |
| 三指并拢 | 区域截图，保存 PNG 并复制到剪贴板 |
| 三指分开 | 粘贴 Command-V |
| 三指重按 | 退格一次 |
| 三指重按并保持 | 约 0.4 秒起每 0.08 秒连续退格 |
| 四指重按 | 回车一次 |
| 四指重按并保持 | 约 0.4 秒起每 0.08 秒连续回车 |
| 五指轻点（不超过 0.5 秒） | 空格 |
| 双指短按 | 保留系统右键 |

三指、四指轻点不会触发退格或回车。重按在压力释放、手指移动、指数量变化或抬起后立即停止。取消截图不会改变剪贴板。引擎对触点帧设置 150ms 超时：丢失抬起帧时安全结束当前会话，避免重复触发和手势卡死。

## 设置面板

应用以「触控板手势」为名安装到 `/Applications/触控板手势.app`，可从系统应用程序列表或启动台打开。也可以双击项目中的 `TrackpadGestures.app` 或 `设置面板.command`。面板提供：

- 监听进程 PID、运行状态和登录自启状态。
- 启动、重新启动、停止手势监听。
- 手势映射和权限状态。
- 辅助功能、输入监听授权入口和日志目录。

面板与监听相互独立：关闭面板不会停止手势；面板没有打开时，登录自启和手势监听仍然有效。命令行不带参数运行时也会打开面板。

## 登录自启

项目使用 LaunchAgent `local.native-trackpad`：

- 用户登录后自动启动监听进程。
- 监听退出后，LaunchAgent 按 5 秒间隔重新拉起。
- 手指离开后没有新触点是正常空闲，不会重注册设备。只有系统唤醒，或设备列表连续两次确认发生变化时，才重新注册；探测失败不会拆掉正在工作的监听。
- `control.sh stop` 或面板“停止”会停止监听并移除自启注册；下次启动会重新注册。
- `/Applications/触控板手势.app` 是应用程序列表和启动台中的中文面板；运行监听副本安装在 `~/Library/Application Support/NativeTrackpad`，避免中文路径影响 LaunchAgent。
- 日志位于 `~/Library/Application Support/NativeTrackpad/logs/`。

自启是**用户登录自启**，不是登录窗口出现前的系统级启动。

## 常用命令

```zsh
./control.sh start    # 启动并注册登录自启
./control.sh stop     # 停止并移除自启注册
./control.sh restart  # 同步运行副本并重启
./control.sh status   # 查看进程、自启注册和权限
```

也可以双击 `启动手势.command`、`停止手势.command`、`重启手势.command`、`查看状态.command` 或 `设置面板.command`。

其他命令：

```zsh
./bin/TrackpadGestures check
./bin/TrackpadGestures observe --verbose
./bin/TrackpadGestures self-test
./bin/TrackpadGestures action-check copy
./bin/TrackpadGestures action-check paste
./bin/TrackpadGestures action-check delete
./bin/TrackpadGestures action-check hold
```

## 权限

- **辅助功能**：用于投递键盘动作。若系统提示，请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 `NativeTrackpad`。
- **输入监听**：只读获取 Force Touch 重按压力，不修改或拦截鼠标事件。授权变更后请重新启动手势。
- **录屏**：三指并拢区域截图需要该权限。
- **稳定签名**：自启应用使用本机 `NativeTrackpadLocal` 代码签名身份，避免 ad hoc 重签后代码哈希变化导致权限失效。签名证书只保存在登录钥匙串，不进入仓库。
- **权限初始化**：程序启动时先初始化 `NSApplication`，再检查权限，确保系统能够展示授权提示。

## 构建

```zsh
cd /Users/zhuanzmima0000/Desktop/自定义触控板
swift build -c release --disable-sandbox --scratch-path /tmp/native-trackpad-build
cp /tmp/native-trackpad-build/release/TrackpadGestures bin/TrackpadGestures.new
mv bin/TrackpadGestures.new bin/TrackpadGestures
cp bin/TrackpadGestures TrackpadGestures.app/Contents/MacOS/TrackpadGestures
codesign --force --sign NativeTrackpadLocal TrackpadGestures.app
./bin/TrackpadGestures self-test
./control.sh restart
```

`--disable-sandbox` 用于避免部分自动化环境中的 SwiftPM 嵌套沙箱错误。仓库附带 Apple Silicon（ARM64）构建；其他架构请从源码重新构建。

项目使用私有框架，系统升级后可能需要适配，不适用于 Mac App Store。

## 项目结构

- `Sources/TrackpadGestures/`：设备监听、压力监听、手势识别、系统动作、原生面板和入口自检。
- `TrackpadGestures.app/`：标准应用包、图标及 `Info.plist`。
- `Assets/AppIcon.png`：应用图标的 1024px 源图。
- `LaunchAgents/local.native-trackpad.plist`：自启模板。
- `control.sh`：启动、停止、重启和状态检查。
- `bin/TrackpadGestures`：编译后的命令行可执行文件。

## 开源

基于 [MIT License](LICENSE) 开源。

仓库：[github.com/jimmyxu-code/NativeTrackpad](https://github.com/jimmyxu-code/NativeTrackpad)
