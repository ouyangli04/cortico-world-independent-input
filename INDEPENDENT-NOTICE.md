# 独立输入引擎的来源与许可

`independent.ps1` 与 `independent.ts` 里的引擎协议移植自 **dsh-independent-input** 0.2.0：

- 来源：**本机副本 `C:\dsh-plugins\dsh-independent-input`**（DSH 里已安装并在用）。
- 本机 GitHub TLS 不通，`git clone` / 拉 Release 不可依赖；这次没有联网，也没有用 git。
- 作者署名：冬草里的鱼（见原项目 LICENSE）。
- 许可：MIT（仅源代码；原项目的 AI 光标图片素材是第三方素材，**没有**随本补丁分发）。
- 上游更新只能手动把 `sidecar.ps1` / `lib/engine.js` 的差异合并进来，再重跑 `apply.mjs`。

本补丁对引擎做的改动：

1. 环境变量同时认 `COOPANION_INPUT_*` 与 `DSH_INPUT_*`；
2. 光标素材随扩展本地放在 `src/assets/cursors/`（15 只 24 帧 sprite sheet + preview）；缺素材或读不出时覆盖层退回画圆环；
3. `key` 命令接受 `chords`（Coopanion 的 `parseKeys` 解析好的 `{vk, extended}`），并支持用 `x, y` 指定窗口内控件；
4. `type` / `key` 不带坐标时投给目标窗口线程的焦点控件（`FocusOfWindow`），而不是顶层窗口；
5. 新增 `moveClient`：按目标窗口客户区坐标放 AI 光标（Coopanion 的坐标体系），真实鼠标不动；
5. 头注释与版本号改成 Coopanion 的说明，行为与安全边界（physical 全拒绝、Ctrl+Alt+Q 暂停）保持不变。

## MIT License（原文）

Copyright (c) 2026 冬草里的鱼

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

> 注意：原项目 `assets/cursors/*.png` 是第三方免费素材，版权不属于原作者，也没有随包提供许可文本。
> 本扩展为了「完整搬那套 AI 光标」把这份素材**原样本地放在 `src/assets/cursors/`**（不随 npm 包分发、不上传），
> 使用/再分发请遵守原素材包许可；若不能接受这份素材的条款，删掉该目录即可退回 GDI 圆环兜底。
