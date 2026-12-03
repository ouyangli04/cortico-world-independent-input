## 独立输入

这个 World 提供 `independent_input`：按窗口标题定位，用 UI Automation / 窗口消息在目标窗口里点击、打字、按键。
它**不移动真实鼠标、不抢键盘焦点**，主人可以同时用电脑。

- 先 `action:"windows"` 看可见窗口；`window` 传标题里连续的一段（或 `0x…` 句柄），必须**唯一命中**，多个命中会被拒绝并列候选。
- `action:"capture"` 截目标窗口的客户区，返回图片、尺寸和缩放比；**click/type/move 的 x、y 用这张图的像素**，工具会按缩放比换回客户区坐标。
- `type` 带 x、y 时投给该点的控件；不带时投给目标窗口的焦点输入框。`key` 只支持单个组合键（`ctrl+s`、`alt+f4`）。
- 文本含中文等**非 ASCII** 字符时，`type` 会自动改用「写剪贴板 + Ctrl+V」（Chromium/Edge 的 WM_CHAR 会绕过 IME 出乱码）：带 x、y 时先用 UIA 聚焦该点控件；不带坐标时只把目标窗口切到前台，所以**目标输入框要已有焦点**——不确定就先带坐标 type。粘贴完原剪贴板内容会恢复。
- AI 光标只是覆盖层（{{ii.cursor}}），不占用真实鼠标和焦点：`move` 可以把它放到 capture 里的某一点，`overlay({show:false})` 收起，点/打字/滚动时它自己出现在动作落点。外观按操作自动切换（点击 link、输入 text、拖拽 move/dgn、失败 help、暂停 unavailiable），不用指定样式；`overlay` 不传 `cursorStyle` 时用主人在设置里选的默认样式。
- 权限：{{ii.permission}}。主人关掉「允许助手修改用户光标」后，光标不会出现，`move` / `overlay` 会被拒绝；点击、打字、按键不受影响。
- 操作方式：{{ii.operate}}。选「真光标」时动作走真实鼠标/键盘（会移动指针、抢焦点，结束后指针回原处），AI 光标不显示；选「AI 光标」时全程不碰真实指针。
- {{ii.fallback}}。终端（conhost、Windows Terminal）和自绘界面不看窗口消息，`type`/`key` 会直接报 `terminal-ignores-background-input`；回退开着时它们会自动改走前台键盘，回执里写着「前台回退」。想强制走前台键盘可以传 `mode:"physical"`（只在回退开关开着、或真光标模式下有效）。
- 窗口可能不处理合成消息：动作之后再用 `capture` 看一眼，不要假设成功。
- 状态：{{ii.enabled}}；截图上限 {{ii.max}}；{{ii.coords}}。
- 主人随时可以暂停；暂停后所有输入返回 paused，等主人说继续再 `resume`。
