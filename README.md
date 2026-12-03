# 独立输入 · Coopanion World

让助手**在后台操作窗口**：按窗口标题定位，用 UI Automation / 窗口消息在目标窗口里点击、打字、按键、滚动、拖拽。
默认**不移动真实鼠标、不抢键盘焦点**，主人可以同时用这台电脑；屏幕上会跟一只 AI 光标（可换样式、可关）。

> 这是把 [dongcaodeliyu/dsh-independent-input](https://github.com/dongcaodeliyu/dsh-independent-input)（MIT）
> 的引擎移植到 **Coopanion** 的 World 版本。原作者：**冬草里的鱼**。改动清单见下。

## 和上游的差别

移植时按 Coopanion 的接口重写了一层壳，引擎协议保持一致：

- 环境变量同时认 `COOPANION_INPUT_*` 与 `DSH_INPUT_*`。
- AI 光标：15 种内置样式（`pointer work unavailiable link text cross busy move vert horz help handwriting dgn1 dgn2 alternate`）+ **自定义素材目录**，按动作自动切换；点/移动前先滑过去（移动动画，时长可调）。
- 剪贴板兜底：`type` 的文本含非 ASCII 字符时改走「写剪贴板 + Ctrl+V」，绕开 WM_CHAR 绕过输入法导致的乱码；粘完把原剪贴板内容放回去。
- 真光标 / AI 光标二选一（设置里选），真光标模式下动作走真实鼠标键盘、结束后指针回原位。
- 权限项「允许助手修改用户光标」单独一项，关掉后光标不出现、`move` / `overlay` 被拒绝。
- 陪伴模式下 Coopanion / World 重启后立刻点亮光标。
- 坐标体系走**窗口客户区**（截图 → 点击同一套坐标），和屏幕坐标隔离，可以多屏。

## 安装

1. 把整个目录放到 Coopanion 的本地扩展目录：`…\Coopanion\data\extensions\local\cortico-world-independent-input\`。
2. 在 Coopanion 的「World 扩展」里启用「独立输入」。
3. 重启 Coopanion（或重启 Core）。侧车首次启动要跑一次 `Add-Type` 编译，**2–5 秒**光标才出现。

## 工具

`independent_input`，`action` 取：`windows` / `capture` / `click` / `type` / `key` / `scroll` / `drag` / `move` / `overlay` / `status` / `pause` / `resume`。

- `window`：标题里连续的一段，或 `0x…` 句柄；必须**唯一命中**，多个命中会被拒绝并列出候选。
- `capture`：截目标窗口客户区，返回图片、尺寸和缩放比；之后 click / type / move 的 `x,y` 都用**这张图的像素**。
- `key`：只支持单个组合键（`ctrl+s`、`alt+f4`、`ctrl+a delete`）。
- `overlay`：`show` 显示/收起，`cursorStyle` 临时指定样式，`cursorMode` `clean`（动作后自动收起）或 `companion`（常驻）。

## 设置（设置 → 独立输入 → AI 光标 / 权限 / 回退）

- 权限：允许助手修改用户光标；
- 操作方式：AI 光标 / 真光标；
- 回退：**后台无效时回退前台键盘**（默认关，见下）；
- AI 光标：样式下拉、自定义素材目录、显示方式（陪伴 / 召唤 / 隐藏）、召唤停留、大小、移动动画与时长。

改完设置**下一次会话生效**。

### 回退：终端这类窗口怎么办

终端（conhost、Windows Terminal）和一部分自绘界面**根本不看**投递过去的窗口消息，后台打字、按键会悄无声息地失败。1.0.1 起：

- 引擎会按窗口类认出它们（`ConsoleWindowClass`、`CASCADIA_HOSTING_WINDOW_CLASS` 等），`type` / `key` 的 `auto` 模式直接报 `terminal-ignores-background-input`，并在 `note` 里写清原因——不再假装成功。
- 设置里打开「**后台无效时回退前台键盘**」后，遇到这类窗口会自动改成：把目标窗口切到前台 → 用真实键盘打字/按键 → 把焦点切回原来的窗口。**真实鼠标指针不动**，键盘焦点会被短暂抢一下。
- 也可以显式传 `mode:"physical"` 强制走前台键盘（只在回退开关开着、或「真光标」模式下有效）。

## 已知限制

1. **桌面（Program Manager）上的图标打不开**：窗口消息对桌面图标不生效，需要真实双击（切「真光标」或人工点）。
2. **Chromium / Edge 打中文**靠剪贴板兜底，这条路径会把目标窗口切到前台（和真键盘一样）；目标输入框要已有焦点，不确定就带坐标 `type`。
3. **真光标模式**会移动真实指针、抢键盘焦点。
4. 少数程序（游戏、部分 Chromium 输入框）会忽略投递的消息——动作之后用 `capture` 确认，不要假设成功。终端类窗口要么开「后台无效时回退前台键盘」，要么人工来；引擎只能认出已知的几类窗口类名，认不出的仍然靠 `capture` 看结果。
5. Windows only。

## 许可

代码：MIT（见 `LICENSE`，版权归原作者 冬草里的鱼；本移植版的改动同样以 MIT 发布）。
`src/assets/cursors/` 里的 AI 光标图片是**第三方素材**，版权不在原作者、也没有随包许可文本——
本仓库为「完整还原那套光标」原样收录；不接受其条款就删掉该目录，覆盖层会退回 GDI 圆环兜底。
来源与逐条改动见 `INDEPENDENT-NOTICE.md`。
