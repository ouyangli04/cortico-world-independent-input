/**
 * 独立输入：用 UI Automation / 窗口消息操作**指定窗口**，默认不动真实鼠标、不抢键盘焦点，
 * 所以主人可以同时用这台电脑——这是它和 `pet_cua_*`（SendInput，会移动真实指针、需要主人停手）的分工。
 *
 * 引擎是常驻的 Windows PowerShell 5.1（STA）进程，移植自 dsh-independent-input 的 sidecar
 * （MIT，作者：冬草里的鱼；见同目录 LICENSE）。这里只做三件事：
 *   1. 按行收发 JSON（Node ↔ sidecar），懒启动、崩了下次调用自动拉起；
 *   2. 把截图坐标换成物理像素的调用参数；
 *   3. 把结果写成模型读得懂的话。
 *
 * 安全边界：
 *   - 所有输入都必须带目标窗口句柄；不按屏幕坐标“碰运气”点。
 *   - sidecar 里的 physical 分支全部拒绝，客户端也从不调用。
 *   - 主人按 Ctrl+Alt+Q 暂停；暂停后所有输入返回 paused，模型必须停手。
 */
import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process';
import { existsSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));

/**
 * 侧车脚本和本模块放在一起。历史上文件名改过一次（sidecar.ps1 → independent.ps1），
 * 所以两个名字都找，避免“装完少一个文件”再次变成运行时错误；也可以用环境变量显式指定。
 */
function resolveSidecar(): string {
  const override = process.env.COOPANION_INPUT_SIDECAR;
  const candidates = override
    ? [override]
    : [join(HERE, 'independent.ps1'), join(HERE, 'sidecar.ps1')];
  const found = candidates.find((file) => existsSync(file));
  if (!found) {
    throw new Error(`侧车脚本不存在：试过 ${candidates.join('、')}。扩展安装不完整，重装扩展即可。`);
  }
  return found;
}

/** 第一次启动要 Add-Type 编译 C#，慢一点；之后就只是进程通信。 */
const START_TIMEOUT_MS = 60_000;
const CALL_TIMEOUT_MS = 30_000;

function resolvePowerShell(): string {
  const explicit = process.env.COOPANION_INPUT_POWERSHELL;
  if (explicit) return explicit;
  const system = join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
  return existsSync(system) ? system : 'powershell.exe';
}

export interface SidecarWindow {
  hwnd: number;
  title: string;
  className: string;
  process: string;
  pid: number;
  rect: { x: number; y: number; w: number; h: number };
  foreground: boolean;
  iconic: boolean;
}

export interface SidecarStatus {
  paused: boolean;
  pauseReason: string;
  lastUserInputAgeMs: number;
  cursor: { x: number; y: number };
  foreground: { hwnd: number; title: string; className: string; pid: number };
  overlay: boolean;
  hotkey: string;
  hotkeyRegistered: boolean;
  uia: boolean;
  cursorMode: 'clean' | 'companion' | 'hidden';
  cursorHoldMs: number;
  cursorSize: number;
  cursorState: string;
  /** 可选的 15 个光标样式名（sidecar 的 StyleNames，缺素材时也照样列出）。 */
  styles?: string[];
  /** 是否允许助手修改光标（权限项）。 */
  allowCursor?: boolean;
  /** 助手当前用哪种光标：ai / real。 */
  operate?: 'ai' | 'real';
}

export interface SidecarInputResult {
  ok: boolean;
  paused?: boolean;
  reason?: string;
  via?: string;
  pattern?: string;
  name?: string;
  type?: string;
  title?: string;
  className?: string;
  hwnd?: number;
  target?: number;
  verified?: boolean;
  note?: string;
  x?: number;
  y?: number;
  visible?: boolean;
  cursorMode?: string;
  cursorSize?: number;
  cursorState?: string;
}

export interface IndependentOptions {
  /** 覆盖层模式，每次显示时读。 */
  cursorMode: () => 'clean' | 'companion' | 'hidden';
  /** clean 模式收起前的停留毫秒数。 */
  cursorHoldMs?: () => number;
  /** 覆盖层大小（24–192）。 */
  cursorSize?: () => number;
  /** 默认样式（overlay 不指定 cursorStyle 时用）。 */
  cursorStyle?: () => string;
  /** 自定义素材目录；空串 = 只用内置。 */
  cursorAssetDir?: () => string;
  /** 光标移动动画时长（毫秒），0 = 瞬移。 */
  cursorMoveMs?: () => number;
  /** 是否允许助手修改光标（显示/移动/改样式）。 */
  cursorAllowed?: () => boolean;
  /** 助手操作时用哪种光标：ai = 覆盖层；real = 真实鼠标/键盘。 */
  operate?: () => 'ai' | 'real';
  /** 后台投递无效时是否允许回退到「切前台 + 真实键盘」（只动键盘，不动指针）。 */
  frontFallback?: () => boolean;
  log?: (message: string, meta?: Record<string, unknown>) => void;
}

interface Pending {
  resolve: (value: unknown) => void;
  reject: (error: Error) => void;
  timer: NodeJS.Timeout;
}

export class IndependentInput {
  private proc: ChildProcessWithoutNullStreams | null = null;
  private starting: Promise<void> | null = null;
  private buffer = '';
  private stderr = '';
  private seq = 0;
  private ready = false;
  private readonly pending = new Map<number, Pending>();
  /** sidecar 是否报告 UIA 可用；没启动过是 null。 */
  uia: boolean | null = null;
  /** 本次进程 pid，日志用。 */
  pid: number | null = null;

  private readonly opts: IndependentOptions;

  constructor(opts: IndependentOptions) {
    this.opts = opts;
  }

  /** 进程是否已经起来（不会为了查询而启动它）。 */
  get running(): boolean {
    return this.proc !== null && this.proc.exitCode === null && this.ready;
  }

  async ensure(): Promise<void> {
    if (this.running) return;
    this.starting ??= this.start().finally(() => { this.starting = null; });
    return this.starting;
  }

  private async start(): Promise<void> {
    this.stopProcess();
    this.ready = false;
    this.buffer = '';
    this.stderr = '';

    const shell = resolvePowerShell();
    const sidecar = resolveSidecar();
    if (!existsSync(shell)) {
      throw new Error(`独立输入引擎没有起来：找不到 PowerShell（${shell}）。检查 SystemRoot 或设置 COOPANION_INPUT_POWERSHELL。`);
    }
    let spawnError = '';
    const env: NodeJS.ProcessEnv = {
      ...process.env,
      COOPANION_INPUT_CURSOR_MODE: this.opts.cursorMode(),
      COOPANION_INPUT_CURSOR_HOLD_MS: String(this.opts.cursorHoldMs?.() ?? 2600),
      COOPANION_INPUT_CURSOR_SIZE: String(this.opts.cursorSize?.() ?? 64),
      COOPANION_INPUT_CURSOR_STYLE: this.opts.cursorStyle?.() ?? 'pointer',
      COOPANION_INPUT_CURSOR_DIR: this.opts.cursorAssetDir?.() ?? '',
      COOPANION_INPUT_CURSOR_ANIM_MS: String(this.opts.cursorMoveMs?.() ?? 200),
      COOPANION_INPUT_ALLOW_CURSOR: this.opts.cursorAllowed?.() === false ? '0' : '1',
      COOPANION_INPUT_OPERATE: this.opts.operate?.() ?? 'ai',
      COOPANION_INPUT_FALLBACK: this.opts.frontFallback?.() === true ? '1' : '0',
    };
    const proc = spawn(shell, ['-NoLogo', '-NoProfile', '-NonInteractive', '-STA', '-ExecutionPolicy', 'Bypass', '-File', sidecar], {
      windowsHide: true,
      stdio: ['pipe', 'pipe', 'pipe'],
      env,
    });
    this.proc = proc;
    this.pid = proc.pid ?? null;

    proc.stdout.setEncoding('utf8');
    proc.stdout.on('data', (chunk: string) => this.onData(chunk));
    proc.stderr.setEncoding('utf8');
    proc.stderr.on('data', (chunk: string) => {
      this.stderr = (this.stderr + chunk).slice(-6000);
      this.opts.log?.(`[independent] sidecar stderr: ${chunk.trim().slice(0, 400)}`);
    });
    proc.on('error', (error) => {
      spawnError = error.message;
      this.failAll(new Error(`独立输入引擎启动失败：${error.message}`));
    });
    proc.on('exit', (code) => {
      if (this.proc === proc) {
        this.proc = null;
        this.ready = false;
        this.pid = null;
        this.failAll(new Error(`独立输入引擎退出（code=${String(code)}）${this.stderr ? `：${this.stderr.slice(-600)}` : ''}`));
      }
    });

    const startedAt = Date.now();
    while (!this.ready) {
      if (!this.proc || this.proc.exitCode !== null) {
        const detail = [
          `script=${sidecar}`,
          `powershell=${shell}`,
          spawnError ? `spawn=${spawnError}` : '',
          `exit=${String(proc.exitCode)}`,
          this.stderr ? `stderr=${this.stderr.slice(-900)}` : 'stderr=（空）',
        ].filter(Boolean).join('；');
        throw new Error(`独立输入引擎没有起来：${detail}`);
      }
      if (Date.now() - startedAt > START_TIMEOUT_MS) {
        this.stopProcess();
        throw new Error(`独立输入引擎 ${START_TIMEOUT_MS / 1000} 秒内没有就绪：${this.stderr.slice(-900) || '没有收到 ready'}`);
      }
      await sleep(80);
    }
  }

  private onData(chunk: string): void {
    this.buffer += chunk;
    for (;;) {
      const index = this.buffer.indexOf('\n');
      if (index < 0) break;
      const line = this.buffer.slice(0, index).trim();
      this.buffer = this.buffer.slice(index + 1);
      if (!line) continue;
      let message: { event?: string; id?: number; ok?: boolean; result?: unknown; error?: string; uia?: boolean };
      try {
        message = JSON.parse(line);
      } catch {
        this.opts.log?.(`[independent] 非 JSON 输出：${line.slice(0, 300)}`);
        continue;
      }
      if (message.event === 'ready') {
        this.ready = true;
        this.uia = message.uia === true;
        continue;
      }
      if (typeof message.id !== 'number') continue;
      const pending = this.pending.get(message.id);
      if (!pending) continue;
      this.pending.delete(message.id);
      clearTimeout(pending.timer);
      if (message.ok) pending.resolve(message.result);
      else pending.reject(new Error(message.error || '独立输入引擎返回错误'));
    }
  }

  private failAll(error: Error): void {
    for (const [, pending] of this.pending) {
      clearTimeout(pending.timer);
      pending.reject(error);
    }
    this.pending.clear();
  }

  async request<T>(cmd: string, args: Record<string, unknown> = {}, timeoutMs = CALL_TIMEOUT_MS): Promise<T> {
    await this.ensure();
    const id = ++this.seq;
    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`独立输入引擎超时：${cmd}（${timeoutMs / 1000} 秒）`));
        // 卡住的进程留着只会让下一次也卡；杀掉，下次调用重新拉起。
        this.stopProcess();
      }, timeoutMs);
      this.pending.set(id, { resolve: resolve as (value: unknown) => void, reject, timer });
      const proc = this.proc;
      if (!proc || !proc.stdin.writable) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(new Error('独立输入引擎的输入流不可写'));
        return;
      }
      try {
        proc.stdin.write(`${JSON.stringify({ id, cmd, ...args })}\n`);
      } catch (error) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(error as Error);
      }
    });
  }

  private stopProcess(): void {
    const proc = this.proc;
    this.proc = null;
    this.ready = false;
    this.failAll(new Error('独立输入引擎已关闭'));
    if (!proc) return;
    try { proc.stdin.write(`${JSON.stringify({ id: ++this.seq, cmd: 'shutdown' })}\n`); } catch { /* ignore */ }
    try { proc.stdin.end(); } catch { /* ignore */ }
    const timer = setTimeout(() => { try { proc.kill(); } catch { /* ignore */ } }, 1200);
    timer.unref?.();
    proc.once('exit', () => clearTimeout(timer));
  }

  stop(): void {
    this.stopProcess();
  }

  /* ---------------- 具体能力 ---------------- */

  status(): Promise<SidecarStatus> {
    return this.request<SidecarStatus>('status', {}, 15_000);
  }

  async windows(): Promise<SidecarWindow[]> {
    const result = await this.request<{ windows: SidecarWindow[] }>('windows', {}, 20_000);
    return Array.isArray(result?.windows) ? result.windows : [];
  }

  async click(args: { x: number; y: number; hwnd: number; button: 'left' | 'right' | 'middle'; count: number; client?: boolean }): Promise<SidecarInputResult> {
    return this.request<SidecarInputResult>('click', { ...args, mode: 'auto' });
  }

  async type(args: { hwnd: number; text: string; replace: boolean; x?: number; y?: number; client?: boolean; mode?: 'auto' | 'physical' }): Promise<SidecarInputResult> {
    return this.request<SidecarInputResult>('type', { ...args, mode: args.mode ?? 'auto' }, 60_000);
  }

  async key(args: { hwnd: number; keys: string; chords?: Array<Array<{ vk: number; extended: boolean }>>; x?: number; y?: number; client?: boolean; mode?: 'auto' | 'physical' }): Promise<SidecarInputResult> {
    return this.request<SidecarInputResult>('key', { ...args, mode: args.mode ?? 'auto' });
  }

  /** 目标窗口客户区截图：PrintWindow 优先，超过上限时等比缩小。 */
  async captureWindow(args: { hwnd: number; path: string; maxWidth: number; maxHeight: number; includeFrame?: boolean }): Promise<{ ok: boolean; path: string; width: number; height: number; clientWidth: number; clientHeight: number; clientOffsetX: number; clientOffsetY: number; includeFrame: boolean; scale: number; title: string; reason?: string }> {
    return this.request('captureWindow', args, 30_000);
  }

  async scroll(args: { x: number; y: number; hwnd: number; delta: number }): Promise<SidecarInputResult> {
    return this.request<SidecarInputResult>('scroll', { ...args, mode: 'auto' });
  }

  async drag(args: { x: number; y: number; toX: number; toY: number; hwnd: number; durationMs: number }): Promise<SidecarInputResult> {
    return this.request<SidecarInputResult>('drag', { ...args, mode: 'auto' }, 60_000);
  }

  /** 只移动 AI 光标（覆盖层），真实鼠标不动。 */
  async moveTo(x: number, y: number): Promise<SidecarInputResult> {
    return this.request<SidecarInputResult>('move', { x, y }, 15_000);
  }

  /** 把 AI 光标放到目标窗口客户区的 (x, y)（capture 像素已换算成客户区像素），真实鼠标不动。 */
  async moveToClient(hwnd: number, x: number, y: number): Promise<SidecarInputResult> {
    return this.request<SidecarInputResult>('moveClient', { hwnd, x, y }, 15_000);
  }

  async showOverlay(x?: number, y?: number, style?: string): Promise<SidecarInputResult> {
    return this.request<SidecarInputResult>('overlay', {
      show: true,
      ...(x !== undefined && y !== undefined ? { x, y } : {}),
      ...(style ? { style } : {}),
    }, 30_000);
  }

  async hideOverlay(): Promise<void> {
    if (!this.proc || !this.ready) return;
    await this.request('overlay', { show: false }, 15_000);
  }

  async pause(): Promise<SidecarStatus> {
    return this.request<SidecarStatus>('pause', {}, 15_000);
  }

  async resume(): Promise<SidecarStatus> {
    return this.request<SidecarStatus>('resume', {}, 15_000);
  }

  async setCursorMode(mode: 'clean' | 'companion' | 'hidden', holdMs?: number): Promise<void> {
    await this.request('setCursorMode', { mode, ...(holdMs ? { holdMs } : {}) }, 15_000);
  }

  async setCursorSize(size: number): Promise<void> {
    await this.request('setCursorSize', { size }, 15_000);
  }

  /** 手动指定 AI 光标样式（15 个名字之一）；不调用就由动作自动切。 */
  async setCursorStyle(style: string): Promise<{ ok: boolean; cursorStyle?: string; styles?: string[] }> {
    return this.request('setCursorStyle', { style }, 15_000);
  }
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

/* ---------------- 给模型读的文字 ---------------- */

export type TextLanguage = 'zh' | 'en';

/** 状态行：模型据此决定还能不能动手。 */
export function statusLine(status: SidecarStatus, language: TextLanguage): string {
  const ageKnown = Number.isFinite(status.lastUserInputAgeMs) && status.lastUserInputAgeMs >= 0 && status.lastUserInputAgeMs < 4294967295;
  const age = ageKnown ? `${Math.round(status.lastUserInputAgeMs)}ms 前` : '没有记录';
  const fg = status.foreground?.title || status.foreground?.className || '未知';
  const mode = status.cursorMode === 'clean' ? '整洁（动作后自动收起）' : '陪伴（一直显示）';
  if (language === 'en') {
    return [
      `Independent input: ${status.paused ? `paused (${status.pauseReason || 'the person took over'})` : 'running'}`,
      `Person's last real input: ${ageKnown ? `${Math.round(status.lastUserInputAgeMs)} ms` : 'unknown'} ago`,
      `Real pointer: (${status.cursor?.x ?? '?'}, ${status.cursor?.y ?? '?'}) · AI cursor: ${status.overlay ? 'shown' : 'hidden'} · ${status.cursorMode} mode`,
      `Foreground window: ${fg}`,
      `UI Automation: ${status.uia ? 'available' : 'unavailable (window messages only)'} · hotkey ${status.hotkey}`,
      status.paused ? `The person paused input. Do not act; wait for them to say continue, then use action:"resume".` : 'The person can pause at any time with ' + status.hotkey + '.',
    ].join('\n');
  }
  const lines = [
    `独立输入：${status.paused ? `已暂停（${status.pauseReason || '主人接管'}）` : '运行中'}`,
    `主人最近一次真实输入：${age}`,
    `真实光标：(${status.cursor?.x ?? '?'}, ${status.cursor?.y ?? '?'}) · AI 光标：${status.overlay ? '显示' : '隐藏'} · ${mode}`,
    `前台窗口：${fg}`,
    `UIA：${status.uia ? '可用' : '不可用（只能靠窗口消息）'} · 暂停热键 ${status.hotkey}`,
  ];
  lines.push(status.paused
    ? '⚠ 主人已经暂停/接管输入。不要继续操作；等主人说继续，再调用 action:"resume"。'
    : `主人随时可按 ${status.hotkey} 暂停。`);
  return lines.join('\n');
}

/** 窗口列表：句柄用 0x 十六进制，和 sidecar 的数值对得上。 */
export function windowsText(list: SidecarWindow[], language: TextLanguage): string {
  if (!list.length) return language === 'en' ? 'No visible windows.' : '没读到可用窗口。';
  const lines = list.slice(0, 30).map((w) => {
    const handle = `0x${w.hwnd.toString(16)}`;
    const rect = `${w.rect?.x ?? 0},${w.rect?.y ?? 0} ${w.rect?.w ?? 0}×${w.rect?.h ?? 0}`;
    const mark = w.foreground ? (language === 'en' ? ' [foreground]' : ' [前台]') : '';
    const mini = w.iconic ? (language === 'en' ? ' (minimized)' : ' (最小化)') : '';
    return `- ${handle} 「${w.title}」 ${rect} · ${w.process}${mini}${mark}`;
  });
  if (list.length > 30) lines.push(language === 'en' ? `… ${list.length - 30} more not listed` : `……还有 ${list.length - 30} 个窗口未列出`);
  return (language === 'en' ? 'Visible windows (handle in hex; pass it as window):\n' : '可见窗口（句柄是十六进制；后台操作时作为 window 传回）：\n') + lines.join('\n');
}

/** 环境提示词里的「后台操作」小节；关掉时返回空串。 */
export function envSection(language: TextLanguage, enabled: boolean, cursorMode: string, hotkey: string): string {
  if (!enabled) return '';
  if (language === 'en') {
    return [
      '### Operating a window in the background',
      '',
      '`pet_cua_independent` drives one window with UI Automation and window messages: the real pointer does not move and keyboard focus does not change, so the person can keep using the computer while you work. Take a handle from `pet_cua_windows`, give it as `window`, and use pixels of the latest screenshot.',
      'It can click, type, press keys, scroll and drag. A window may ignore posted messages: after a step, look with `pet_cua_screenshot` instead of assuming it worked. When a step keeps failing, `pet_cua_*` still exists, but it moves the real pointer and waits for the person to stop using the mouse and keyboard — do not fall back silently; say why.',
      `AI cursor: shown where you act, ${cursorMode === 'clean' ? 'hidden again after a moment' : 'kept until you hide it'}. ${hotkey} pauses you at any time.`,
    ].join('\n');
  }
  return [
    '### 后台操作（不打扰主人）',
    '',
    '`pet_cua_independent` 用 UI Automation / 窗口消息直接操作**指定窗口**：真实鼠标不动、键盘焦点不换，主人可以同时用这台电脑。先用 `pet_cua_windows` 拿 `window` 句柄，坐标用最近一张截图的像素。',
    '能点击、输入文字、按键、滚动、拖拽。窗口不一定处理投递的消息：每步之后用 `pet_cua_screenshot` 看结果，不要假设成功。连续失败时 `pet_cua_*` 仍然可用，但那套会移动真实鼠标、还要等主人停手；不要默默切过去，先说清为什么。',
    `AI 光标会出现在你操作的位置，${cursorMode === 'clean' ? '过一会儿自动收起' : '留到你主动收起'}；主人随时可按 ${hotkey} 暂停你。`,
  ].join('\n');
}

/** 失败和提示的短句；`pet_cua_independent` 的 handler 用。 */
export interface IndependentPhrases {
  off: string;
  noShot: string;
  needWindow: (action: string) => string;
  windowMissing: (handle: string) => string;
  windowMinimized: (title: string) => string;
  otherDisplay: (title: string, display: number) => string;
  offScreen: (title: string) => string;
  pointOutside: (x: number, y: number, title: string) => string;
  numbers: string;
  paused: (reason: string) => string;
  failed: (action: string, why: string) => string;
  unknown: (action: string) => string;
  emptyText: string;
  emptyKeys: string;
  moved: (x: number, y: number) => string;
  overlayShown: string;
  overlayHidden: string;
  overlayChanged: (mode: string, size: number) => string;
  scrollNone: string;
}

export function phrases(language: TextLanguage): IndependentPhrases {
  if (language === 'en') {
    return {
      off: 'Background operation (UI Automation / window messages) is off. Ask the person to turn on 「Operate windows in the background」 under Settings → Computer use, or use the pet_cua_* tools, which move the real pointer.',
      noShot: 'No screenshot yet: coordinates for a background click, scroll or drag are pixels of the latest screenshot. Take pet_cua_screenshot first.',
      needWindow: (action) => `${action} needs window: the target window\'s handle. Take it from pet_cua_windows and pass it unchanged; without a target window nothing is posted, so the person\'s own window is never hit.`,
      windowMissing: (handle) => `Window ${handle} is gone (closed or changed). List windows again with pet_cua_windows.`,
      windowMinimized: (title) => `「${title}」 is minimized, so UI Automation cannot see its controls. Bring it back with pet_cua_focus first, or use pet_cua_click, which moves the pointer.`,
      otherDisplay: (title, display) => `「${title}」 is on display ${display}, not the one in the latest screenshot. Take pet_cua_screenshot(display:${display}) and use that image\'s pixels.`,
      offScreen: (title) => `「${title}」 is on no display; the coordinates would be meaningless.`,
      pointOutside: (x, y, title) => `(${x}, ${y}) is not inside 「${title}」 after mapping the screenshot pixels. Take a screenshot, or choose another point.`,
      numbers: 'x and y must be numbers.',
      paused: (reason) => `Independent input is paused${reason ? ` (${reason})` : ''}: nothing was done. Wait for the person to say continue, then call action:"resume".`,
      failed: (action, why) => `[pet_cua_independent ${action} failed] ${why}`,
      unknown: (action) => `Unknown action "${action}". Use status / windows / click / type / key / scroll / drag / move / pause / resume / overlay.`,
      emptyText: 'text is empty.',
      emptyKeys: 'No keys given.',
      moved: (x, y) => `The AI cursor is at (${x}, ${y}); the person's real pointer did not move.`,
      overlayShown: 'The AI cursor is shown; the person\'s real pointer did not move.',
      overlayHidden: 'The AI cursor is hidden; the person\'s real pointer did not move.',
      overlayChanged: (mode, size) => `AI cursor: ${mode === 'clean' ? 'clean (hidden again after a moment)' : 'companion (kept until hidden)'}, ${size}px.`,
      scrollNone: 'down is 0, so there is nothing to scroll.',
    };
  }
  return {
    off: '后台操作（UIA / 窗口消息）已关闭。让主人在 设置 → 电脑操作 里打开「后台操作（不动鼠标、不抢焦点）」，或者改用 pet_cua_*（那套会移动真实鼠标）。',
    noShot: '还没有截图：后台点击/滚动/拖拽的坐标要用最近一张截图的像素。先 pet_cua_screenshot。',
    needWindow: (action) => `${action} 需要 window（目标窗口句柄）：先用 pet_cua_windows 拿，再把它原样传回来。没有目标窗口就不发消息，免得点到主人正在用的窗口。`,
    windowMissing: (handle) => `窗口 ${handle} 不在了（关了或换了）。先用 pet_cua_windows 重新看。`,
    windowMinimized: (title) => `「${title}」最小化了：UIA 读不到它的控件，先用 pet_cua_focus 恢复，或者用会移动鼠标的 pet_cua_click。`,
    otherDisplay: (title, display) => `「${title}」在显示器 ${display}，不是最近截图那块。先 pet_cua_screenshot(display:${display})，再用那张图的坐标。`,
    offScreen: (title) => `「${title}」不在任何显示器上，坐标没有意义。`,
    pointOutside: (x, y, title) => `(${x}, ${y}) 换算成屏幕坐标后不在「${title}」窗口里。先截图看看窗口在哪，或者换一个点。`,
    numbers: 'x、y 要是数字。',
    paused: (reason) => `独立输入已暂停${reason ? `（${reason}）` : ''}：这次没有执行。等主人说继续，再调用 action:"resume"。`,
    failed: (action, why) => `[pet_cua_independent ${action} 失败] ${why}`,
    unknown: (action) => `不认识的 action「${action}」。可用：status / windows / click / type / key / scroll / drag / move / pause / resume / overlay。`,
    emptyText: 'text 是空的。',
    emptyKeys: '没有给出按键。',
    moved: (x, y) => `AI 光标已到 (${x}, ${y})；主人的真实光标没有动。`,
    overlayShown: 'AI 光标已显示；主人的真实光标没有动。',
    overlayHidden: 'AI 光标已隐藏；主人的真实光标没有动。',
    overlayChanged: (mode, size) => `AI 光标：${mode === 'clean' ? '整洁模式（动作后自动收起）' : '陪伴模式（留到主动收起）'}，${size}px。`,
    scrollNone: 'down 是 0，没有可滚动的。',
  };
}

/** 一次后台动作的结果，写成模型读得懂的话。 */
export interface ReceiptInfo {
  action: 'click' | 'type' | 'key' | 'scroll' | 'drag';
  title: string;
  x?: number;
  y?: number;
  chars?: number;
  keys?: string;
  down?: number;
  count?: number;
}

/** 统一的结果文字。 */
export function receipt(language: TextLanguage, info: ReceiptInfo, input: SidecarInputResult): string {
  const via = input.via ?? 'unknown';
  const name = input.name ? ` · ${input.name}` : '';
  const verify = input.verified === true
    ? (language === 'en' ? 'read back and confirmed' : '已回读确认')
    : (language === 'en' ? 'a window may ignore messages; confirm with a screenshot' : '窗口消息不一定被处理，用截图确认');
  if (language === 'en') {
    switch (info.action) {
      case 'click': return `Clicked 「${info.title}」 at (${info.x}, ${info.y}) in the background (${via}${name}); the real pointer did not move and focus did not change. ${verify}.`;
      case 'type': return `Typed ${info.chars ?? 0} characters into 「${info.title}」 in the background (${via}); ${verify}; focus did not change.`;
      case 'key': return `Pressed ${info.keys ?? 'keys'} in 「${info.title}」 in the background (${via}); ${verify}; focus did not change.`;
      case 'scroll': return `Scrolled ${info.down ?? 0} notches in 「${info.title}」 in the background (${via}); the real pointer did not move.`;
      case 'drag': return `Dragged inside 「${info.title}」 in the background (${via}); the real pointer did not move.`;
    }
  }
  switch (info.action) {
    case 'click': return `已在后台点击「${info.title}」(${info.x}, ${info.y})：${via}${name}；没有移动真实鼠标，也没有抢焦点。${verify}。`;
    case 'type': return `已向「${info.title}」后台输入 ${info.chars ?? 0} 个字符（${via}）；${verify}；没有抢焦点。`;
    case 'key': return `已向「${info.title}」后台按键 ${info.keys ?? ''}（${via}）；${verify}；没有抢焦点。`;
    case 'scroll': return `已在「${info.title}」后台滚动 ${info.down ?? 0} 格（${via}）；没有移动真实鼠标。`;
    case 'drag': return `已在「${info.title}」后台拖拽（${via}）；没有移动真实鼠标。`;
  }
  return '';
}
