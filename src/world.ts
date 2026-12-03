/**
 * 独立输入 World：按窗口标题定位，用 UIA / 窗口消息在目标窗口里点击、打字、按键，
 * 不移动真实鼠标、不抢键盘焦点。
 *
 * 坐标 = 最近一次 capture（目标窗口客户区截图）的像素；截图超过 maxWidth/maxHeight 时等比缩小，
 * 工具内部按 scale 换回客户区像素。没有截图时按客户区像素处理。
 *
 * 引擎是独立输入插件的 PowerShell sidecar（MIT，见 INDEPENDENT-NOTICE.md），只在本进程里懒启动。
 */
import { readdirSync, openSync, readSync, closeSync } from 'node:fs';
import { readFile, unlink } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { Language } from 'cortico/core/language.ts';
import type { ToolDef, ToolOutcome, World, WorldHost, WorldWebUiDecl } from 'cortico/core/types.ts';
import type { WorldDefinition } from 'cortico/world.ts';
import { IndependentInput, phrases, type SidecarInputResult, type SidecarWindow, type TextLanguage } from './independent.ts';
import { BUILTIN_CURSOR_STYLES, CURSOR_DEFAULTS, CURSOR_MODE_LABELS, FALLBACK_CONFIG_GROUP, OPERATE_LABELS, PERMISSION_CONFIG_GROUP, cursorConfigGroup, normalizeCursorConfig, type CursorConfig, type CursorMode } from './config.ts';

export interface IndependentConfig extends CursorConfig {
  enabled: boolean;
  /** 后台投递无效时（终端这类窗口）是否回退到「切前台 + 真实键盘」。 */
  frontFallback: boolean;
  /** 截图最长边（客户区超过时等比缩小）。 */
  maxWidth: number;
  maxHeight: number;
}

export const DEFAULTS: IndependentConfig = { enabled: false, frontFallback: false, maxWidth: 1280, maxHeight: 800, ...CURSOR_DEFAULTS };

/** 内置样式名；overlay 的 cursorStyle 还能填自定义素材目录里的名字。 */
export const CURSOR_STYLES: string[] = BUILTIN_CURSOR_STYLES;

/** 读 PNG 头里的宽高（只为了筛掉尺寸不对的自定义素材）。 */
function pngSize(file: string): { w: number; h: number } | null {
  let fd = -1;
  try {
    fd = openSync(file, 'r');
    const buf = Buffer.alloc(24);
    readSync(fd, buf, 0, 24, 0);
    if (buf.readUInt32BE(0) !== 0x89504e47) return null;
    return { w: buf.readUInt32BE(16), h: buf.readUInt32BE(20) };
  } catch {
    return null;
  } finally {
    if (fd >= 0) { try { closeSync(fd); } catch { /* ignore */ } }
  }
}

const ENV_PROMPT = fileURLToPath(new URL('./ENV_PROMPT.md', import.meta.url));

function lang(v: Language | undefined): TextLanguage {
  return v === 'en' ? 'en' : 'zh';
}

/** 标题/句柄 → 唯一窗口；0 个或多个都拒绝。 */
async function resolveWindow(engine: IndependentInput, key: string, language: TextLanguage): Promise<SidecarWindow | string> {
  const list = await engine.windows();
  const k = key.trim();
  if (!k) return language === 'en' ? 'window is empty.' : 'window 是空的。';
  const exact = /^0x[0-9a-f]+$/i.test(k) ? list.find((w) => `0x${w.hwnd.toString(16)}` === k.toLowerCase()) : undefined;
  const hits = exact ? [exact] : list.filter((w) => w.title.toLowerCase().includes(k.toLowerCase()));
  if (!hits.length) {
    const titles = list.slice(0, 12).map((w) => `「${w.title}」`).join('、');
    return language === 'en' ? `No window title contains "${k}". Visible: ${titles || 'none'}` : `没有标题包含「${k}」的窗口。现在有：${titles || '（没有）'}`;
  }
  if (hits.length > 1) {
    const titles = hits.slice(0, 8).map((w) => `「${w.title}」`).join('、');
    return language === 'en' ? `"${k}" matches ${hits.length} windows (${titles}); give a longer, unique title.` : `「${k}」匹配到 ${hits.length} 个窗口（${titles}），请给更长的唯一标题。`;
  }
  return hits[0]!;
}

function receipt(language: TextLanguage, action: string, title: string, r: SidecarInputResult): string {
  if (r.paused) return language === 'en' ? 'Independent input is paused; nothing was done. Wait for the person, then resume.' : '独立输入已暂停，这次没有执行。等主人说继续，再 resume。';
  if (r.ok === false) return language === 'en' ? `[${action} failed] ${r.reason ?? ''} ${r.note ?? ''}` : `[${action} 失败] ${r.reason ?? ''} ${r.note ?? ''}`;
  const via = r.via ?? 'uia';
  if (via === 'physical') {
    const note = r.note ?? '';
    return language === 'en'
      ? `[${action}] 「${title}」 used the real keyboard (foreground fallback): the window was brought forward, so keyboard focus was taken for a moment and then returned to the previous window. ${note}`
      : `[${action}] 「${title}」走的是前台回退——目标窗口被切到前台、用真实键盘${action === 'key' ? '按键' : '打字'}（会短暂抢焦点，结束后切回原窗口；真实鼠标指针没动）。${note}`;
  }
  if (via === 'message-hwnd') {
    return language === 'en'
      ? `[${action}] 「${title}」 posted as window messages; ${r.verified === true ? 'confirmed' : 'the window may ignore them — capture to verify'}.`
      : `[${action}] 「${title}」用窗口消息投递；${r.verified === true ? '已确认' : '窗口不一定处理，用 capture 确认'}。`;
  }
  if (via === 'clipboard-paste') {
    return language === 'en'
      ? `[${action}] 「${title}」 pasted via clipboard + Ctrl+V (non-ASCII, bypasses the IME); the target window was brought forward and the original clipboard was restored.`
      : `[${action}] 「${title}」用剪贴板 + Ctrl+V 粘贴（含非 ASCII，绕开 IME）；目标窗口被切到前台，原剪贴板已恢复。`;
  }
  const verified = r.verified === true ? (language === 'en' ? 'confirmed' : '已确认') : (language === 'en' ? 'a window may ignore it; verify with capture' : '窗口不一定处理，用 capture 确认');
  if (language === 'en') return `[${action}] 「${title}」 via ${via}; the real pointer did not move and focus did not change; ${verified}.`;
  return `[${action}] 「${title}」 via ${via}；没有移动真实鼠标、没有抢焦点；${verified}。`;
}

export class IndependentWorld implements World {
  readonly id = 'independent-input';
  private host: WorldHost | null = null;
  private readonly engine: IndependentInput;
  /** 最近一次 capture 的目标、缩放与客户区偏移（图像像素 → 客户区像素）。 */
  private last: { hwnd: number; scale: number; offX: number; offY: number } | null = null;

  constructor(private readonly cfg: IndependentConfig, private readonly language: () => TextLanguage) {
    this.engine = new IndependentInput({
      cursorMode: () => this.cfg.cursorMode,
      cursorHoldMs: () => this.cfg.cursorHoldMs,
      cursorSize: () => this.cfg.cursorSize,
      cursorStyle: () => this.cfg.cursorStyle,
      cursorAssetDir: () => this.cfg.cursorAssetDir,
      cursorMoveMs: () => (this.cfg.cursorMoveAnim ? this.cfg.cursorMoveMs : 0),
      cursorAllowed: () => this.cfg.allowCursorControl,
      operate: () => this.cfg.operateCursor,
      frontFallback: () => this.cfg.frontFallback,
      log: (message) => this.host?.log?.warn?.(`[independent-input] ${message}`),
    });
  }

  /** 当前可选样式：内置 15 个 + 自定义素材目录里合格的 png（文件名即样式名）。 */
  private stylesNow(): string[] {
    const names = [...BUILTIN_CURSOR_STYLES];
    const dir = this.cfg.cursorAssetDir;
    if (!dir) return names;
    let entries: string[] = [];
    try { entries = readdirSync(dir); } catch { return names; }
    for (const file of entries.sort()) {
      if (!/\.png$/i.test(file)) continue;
      const size = pngSize(join(dir, file));
      if (!size || size.w !== 512 || size.h < 64 || size.h % 64 !== 0) continue;
      const name = file.slice(0, -4).toLowerCase();
      if (name === '' || names.includes(name)) continue;
      names.push(name);
    }
    return names;
  }

  /** 真光标模式要动真实鼠标/键盘，必须同时有「允许助手修改用户光标」；否则给出可行动的原因。 */
  private realBlocked(language: TextLanguage): string | null {
    if (this.cfg.operateCursor === 'real' && !this.cfg.allowCursorControl) {
      return language === 'en'
        ? 'Real-cursor mode also needs "allow the assistant to change the cursor" turned on in Settings → Independent input → Permission.'
        : '「真光标」模式需要同时打开「允许助手修改用户光标」（设置 → 独立输入 → 权限），否则点击 / 打字 / 按键会被拒绝。';
    }
    return null;
  }

  /** 真光标模式下，回执要说明这次真的动了真实鼠标/键盘，别让模型以为还是后台消息。 */
  private realNote(language: TextLanguage): string {
    if (this.cfg.operateCursor !== 'real') return '';
    return language === 'en' ? ' (real-cursor mode: the real pointer/keyboard was used)' : '（真光标模式：这次用的是真实鼠标/键盘，指针会动、焦点会被抢）';
  }

  envPromptVars(): Record<string, string> {
    const t = this.language();
    const mode: CursorMode = this.cfg.cursorMode;
    const modeEn = mode === 'clean' ? 'clean (hides a moment after acting)' : mode === 'hidden' ? 'hidden unless summoned with move/overlay' : 'companion (kept until hidden)';
    const modeZh = mode === 'clean' ? '召唤（动作后停留一会儿收起）' : mode === 'hidden' ? '隐藏（只有 move/overlay 显式召唤才出现）' : '陪伴（一直显示）';
    return {
      'ii.enabled': this.cfg.enabled ? 'on' : 'off',
      'ii.max': `${this.cfg.maxWidth}×${this.cfg.maxHeight}`,
      'ii.coords': t === 'en' ? 'coordinates are pixels of the latest capture of the target window' : '坐标是最近一次 capture 的目标窗口截图像素',
      'ii.cursor': t === 'en'
        ? `AI cursor ${this.cfg.cursorSize}px, style ${this.cfg.cursorStyle}, ${modeEn}`
        : `AI 光标 ${this.cfg.cursorSize}px，样式 ${this.cfg.cursorStyle}，${modeZh}`,
      'ii.permission': this.cfg.allowCursorControl
        ? (t === 'en' ? 'Cursor control allowed' : '允许助手修改光标')
        : (t === 'en' ? 'Cursor control NOT allowed: the cursor never appears' : '不允许助手修改光标：光标不出现，输入照常'),
      'ii.operate': this.cfg.operateCursor === 'real'
        ? (t === 'en' ? 'real cursor: actions move the real pointer and take keyboard focus' : '真光标：动作会移动真实鼠标并抢键盘焦点')
        : (t === 'en' ? 'AI cursor: actions never touch the real pointer' : 'AI 光标：动作不碰真实鼠标'),
      'ii.fallback': this.cfg.frontFallback
        ? (t === 'en' ? 'Foreground fallback ON: terminals and self-drawn windows get the real keyboard (focus is taken for a moment, then returned)' : '前台回退：开（终端这类窗口会自动切前台用真实键盘，短暂抢焦点后切回）')
        : (t === 'en' ? 'Foreground fallback OFF: terminals and self-drawn windows refuse background input — tell the person instead of retrying' : '前台回退：关（终端这类窗口会拒绝后台投递；遇到就告诉主人，不要反复重试）'),
    };
  }

  async start(host: WorldHost): Promise<void> {
    this.host = host;
    // 陪伴模式下 sidecar 一起来就会点亮光标，所以这里主动把引擎拉起来（异步，不挡启动）。
    if (this.cfg.enabled && this.cfg.cursorMode === 'companion' && this.cfg.allowCursorControl && this.cfg.operateCursor === 'ai') {
      this.engine.ensure().catch((error: unknown) => {
        this.host?.log?.warn?.(`[independent-input] 启动 AI 光标失败：${(error as Error)?.message ?? String(error)}`);
      });
    }
  }

  async stop(): Promise<void> {
    this.host = null;
    this.engine.stop();
  }

  tools(): ToolDef[] {
    const tool: ToolDef = {
      name: 'independent_input',
      tags: ['act'],
      description: 'Locate a window by title, then click / type / press keys in it with UI Automation and window messages: the real mouse pointer does not move and keyboard focus does not change. Coordinates are pixels of the latest capture of that window. Use capture first, then click with the same coordinates; type without x,y goes to the window\'s focused input. Windows may ignore posted messages: capture again to confirm.',
      parameters: {
        type: 'object',
        properties: {
          action: { type: 'string', enum: ['windows', 'capture', 'click', 'type', 'key', 'move', 'overlay', 'status', 'pause', 'resume'], description: 'What to do' },
          window: { type: 'string', description: 'Part of the target window title (or 0x handle); unique match required' },
          x: { type: 'integer', minimum: 0, description: 'X in the latest capture of the target window' },
          y: { type: 'integer', minimum: 0, description: 'Y in the latest capture of the target window' },
          button: { type: 'string', enum: ['left', 'right', 'middle'], description: 'Default left' },
          clicks: { type: 'integer', minimum: 1, maximum: 3, description: '1 single (default), 2 double' },
          text: { type: 'string', maxLength: 2000, description: 'Text to type; with x,y it goes to the control there, else to the focused input' },
          replace: { type: 'boolean', description: 'type: true replaces the control content, false (default) appends' },
          mode: { type: 'string', enum: ['auto', 'physical'], description: 'type/key: auto = background window messages (default); physical = bring the window forward and type with the real keyboard, restoring focus afterwards (needs the fallback switch on, or real-cursor mode)' },
          keys: { type: 'string', description: 'key: "ctrl+s", "alt+f4", "ctrl+a delete"' },
          fullWindow: { type: 'boolean', description: 'capture: true includes the title bar and frame; default false = client area only' },
          show: { type: 'boolean', description: 'overlay: false hides the AI cursor; default true shows it again' },
          cursorMode: { type: 'string', enum: ['companion', 'clean', 'hidden'], description: 'overlay: companion keeps the AI cursor on screen; clean hides it a moment after each action; hidden keeps it off the screen until moved/shown' },
          cursorSize: { type: 'integer', minimum: 24, maximum: 192, description: 'overlay: AI cursor edge length in pixels' },
          cursorStyle: { type: 'string', enum: this.stylesNow(), description: 'overlay: pin a cursor style (built-in 15 plus any from the custom asset folder); omit to use the style chosen in settings' },
        },
        required: ['action'],
      },
      handler: async (args) => this.run(args),
    };
    return [tool];
  }

  private async run(args: Record<string, unknown>): Promise<ToolOutcome> {
    const language = this.language();
    const t = phrases(language);
    if (!this.cfg.enabled) return { text: language === 'en' ? 'Independent input is off: turn it on in the world settings.' : '独立输入关着：先在设置里把「独立输入」这个 World 打开。', failed: true };
    const action = typeof args.action === 'string' ? args.action.toLowerCase() : 'status';
    try {
      if (action === 'status') {
        const s = await this.engine.status();
        const cursorMode = s.cursorMode === 'clean'
          ? (language === 'en' ? 'clean' : '召唤')
          : s.cursorMode === 'hidden'
            ? (language === 'en' ? 'hidden' : '隐藏')
            : (language === 'en' ? 'companion' : '陪伴');
        const styleNames = Array.isArray(s.styles) && s.styles.length > 0 ? s.styles : this.stylesNow();
        const perm = this.cfg.allowCursorControl
          ? (language === 'en' ? 'cursor control allowed' : '修改光标：允许')
          : (language === 'en' ? 'cursor control NOT allowed' : '修改光标：不允许（光标不会出现）');
        const op = this.cfg.operateCursor === 'real'
          ? (language === 'en' ? 'real cursor' : '真光标（走真实鼠标）')
          : (language === 'en' ? 'AI cursor' : 'AI 光标');
        const cursor = language === 'en'
          ? `AI cursor: ${s.overlay ? 'shown' : 'hidden'} · ${cursorMode} · ${s.cursorSize}px · style ${s.cursorState} · ${op} · ${perm}\nStyles: ${styleNames.join(' / ')}`
          : `AI 光标：${s.overlay ? '显示' : '隐藏'} · ${cursorMode} · ${s.cursorSize}px · 当前样式 ${s.cursorState} · 操作光标 ${op} · ${perm}\n可选样式：${styleNames.join(' / ')}`;
        return { text: language === 'en'
          ? `Independent input ${s.paused ? 'paused' : 'running'}; UI Automation ${s.uia ? 'available' : 'unavailable'}; person idle ${Math.round(s.lastUserInputAgeMs)} ms; foreground 「${s.foreground?.title ?? ''}」.\n${cursor}`
          : `独立输入${s.paused ? '已暂停' : '运行中'}；UIA ${s.uia ? '可用' : '不可用'}；主人最近输入 ${Math.round(s.lastUserInputAgeMs)} ms 前；前台「${s.foreground?.title ?? ''}」。\n${cursor}` };
      }
      if (action === 'windows') {
        const list = await this.engine.windows();
        return { text: list.slice(0, 30).map((w) => `- 0x${w.hwnd.toString(16)} 「${w.title}」 ${w.iconic ? '(minimized)' : ''}${w.foreground ? ' [foreground]' : ''}`).join('\n') || (language === 'en' ? 'No visible windows.' : '没有可见窗口。') };
      }
      if (action === 'pause' || action === 'resume') {
        const s = action === 'pause' ? await this.engine.pause() : await this.engine.resume();
        return { text: language === 'en' ? `Independent input ${s.paused ? 'paused' : 'running'}.` : `独立输入${s.paused ? '已暂停' : '已恢复'}。` };
      }
      if (action === 'overlay') {
        // 光标的显示/收起不碰任何窗口，所以放在解析 window 之前。
        if (args.show === false) {
          await this.engine.hideOverlay();
          return { text: t.overlayHidden };
        }
        if (this.cfg.operateCursor === 'real') {
          return {
            text: language === 'en'
              ? 'The person chose the real cursor: the AI overlay stays off and actions use the real mouse. Switch it in Settings → Independent input → Permission.'
              : '主人选的是「真光标」：AI 光标不显示，动作走真实鼠标。要改用 AI 光标，请在 设置 → 独立输入 → 权限 里切换。',
            failed: true,
          };
        }
        if (!this.cfg.allowCursorControl) {
          return {
            text: language === 'en'
              ? 'The person turned off "allow the assistant to change the cursor": the AI cursor stays hidden. Clicking, typing and keys still work.'
              : '主人在设置里关了「允许助手修改用户光标」：AI 光标不会显示。点击 / 打字 / 按键照常可用。',
            failed: true,
          };
        }
        const available = this.stylesNow();
        const asked = typeof args.cursorStyle === 'string' ? args.cursorStyle.trim().toLowerCase() : '';
        const style = asked !== '' ? asked : this.cfg.cursorStyle;
        if (!available.includes(style)) {
          return {
            text: language === 'en'
              ? `Unknown cursorStyle "${style}". Pick one of: ${available.join(' / ')}.`
              : `不认识的 cursorStyle「${style}」。可选：${available.join(' / ')}。`,
            failed: true,
          };
        }
        const mode = args.cursorMode === 'clean' || args.cursorMode === 'companion' || args.cursorMode === 'hidden' ? args.cursorMode : undefined;
        const wanted = typeof args.cursorSize === 'number' && Number.isFinite(args.cursorSize) ? Math.round(args.cursorSize) : undefined;
        const size = wanted === undefined ? undefined : Math.min(192, Math.max(24, wanted));
        if (mode !== undefined) await this.engine.setCursorMode(mode, this.cfg.cursorHoldMs);
        if (size !== undefined) await this.engine.setCursorSize(size);
        // 样式随 overlay 一起下发：sidecar 用传进来的样式显示，不传才用它自己的当前值。
        const r = await this.engine.showOverlay(undefined, undefined, style);
        const text = asked !== ''
          ? (language === 'en'
            ? `AI cursor shown with style "${style}"; the person's real pointer did not move.`
            : `AI 光标已显示，样式「${style}」；主人的真实光标没有动。`)
          : mode !== undefined || size !== undefined
            ? t.overlayChanged(mode ?? this.cfg.cursorMode, size ?? this.cfg.cursorSize)
            : t.overlayShown;
        return { text, failed: r.ok === false ? true : undefined };
      }
      const key = typeof args.window === 'string' ? args.window : '';
      const win = await resolveWindow(this.engine, key, language);
      if (typeof win === 'string') return { text: win, failed: true };
      if (win.iconic) return { text: language === 'en' ? `「${win.title}」 is minimized; restore it first.` : `「${win.title}」最小化了，先恢复窗口。`, failed: true };

      if (action === 'capture') {
        const includeFrame = args.fullWindow === true;
        const path = join(tmpdir(), `ii-window-${Date.now()}.png`);
        const shot = await this.engine.captureWindow({ hwnd: win.hwnd, path, maxWidth: this.cfg.maxWidth, maxHeight: this.cfg.maxHeight, includeFrame });
        if (shot.ok === false) return { text: t.failed('capture', shot.reason ?? 'capture failed'), failed: true };
        this.last = { hwnd: win.hwnd, scale: shot.scale, offX: shot.clientOffsetX, offY: shot.clientOffsetY };
        const bytes = await readFile(path).finally(() => { void unlink(path).catch(() => {}); });
        const seen = this.host?.modelFacts?.accepts?.('image/png') ?? true;
        return {
          text: language === 'en'
            ? `Captured 「${win.title}」 (${shot.includeFrame ? 'whole window, title bar included' : 'client area'}): image ${shot.width}×${shot.height}, client ${shot.clientWidth}×${shot.clientHeight}, scale ${shot.scale}. Coordinates for click/type are pixels of this image.`
            : `已截「${win.title}」（${shot.includeFrame ? '整个窗口，含标题栏' : '客户区'}）：图 ${shot.width}×${shot.height}，客户区 ${shot.clientWidth}×${shot.clientHeight}，缩放 ${shot.scale}；click/type 的坐标用这张图的像素。` + (seen ? '' : '\n当前模型不接收图片，只能看这段文字。'),
          blobs: [{ bytes, mime: 'image/png', name: 'window.png', fallbackText: language === 'en' ? `Window screenshot ${shot.width}×${shot.height}` : `窗口截图 ${shot.width}×${shot.height}` }],
        };
      }

      const toClient = (v: unknown, axis: 'x' | 'y'): number | undefined => {
        if (typeof v !== 'number' || !Number.isFinite(v)) return undefined;
        const last = this.last && this.last.hwnd === win.hwnd ? this.last : null;
        const scale = last ? last.scale : 1;
        return Math.round(v * scale - (axis === 'x' ? (last?.offX ?? 0) : (last?.offY ?? 0)));
      };
      const x = toClient(args.x, 'x');
      const y = toClient(args.y, 'y');
      if (action === 'move') {
        if (this.cfg.operateCursor === 'real') return { text: language === 'en' ? 'The real cursor is selected: no AI overlay to move.' : '当前是「真光标」模式：没有 AI 光标可移动。', failed: true };
        if (!this.cfg.allowCursorControl) return { text: language === 'en' ? 'The person turned off cursor control: cannot move the AI cursor.' : '主人在设置里关了「允许助手修改用户光标」：不能移动 AI 光标。', failed: true };
        if (x === undefined || y === undefined) return { text: language === 'en' ? 'move needs x and y from a capture.' : 'move 需要 capture 出来的 x、y。', failed: true };
        const r = await this.engine.moveToClient(win.hwnd, x, y);
        return { text: r.ok === false ? t.failed('move', r.reason ?? '') : t.moved(x, y), failed: r.ok === false ? true : undefined };
      }
      if (action === 'click') {
        const blocked = this.realBlocked(language);
        if (blocked) return { text: blocked, failed: true };
        if (x === undefined || y === undefined) return { text: language === 'en' ? 'click needs x and y from a capture.' : 'click 需要 capture 出来的 x、y。', failed: true };
        const r = await this.engine.click({ x, y, hwnd: win.hwnd, button: (args.button === 'right' || args.button === 'middle' ? args.button : 'left'), count: args.clicks === 2 || args.clicks === 3 ? args.clicks : 1, client: true });
        return { text: receipt(language, 'click', win.title, r) + this.realNote(language), failed: r.ok === false || r.paused ? true : undefined };
      }
      if (action === 'type') {
        const blocked = this.realBlocked(language);
        if (blocked) return { text: blocked, failed: true };
        const text = typeof args.text === 'string' ? args.text : '';
        if (!text) return { text: t.emptyText, failed: true };
        const r = await this.engine.type({ hwnd: win.hwnd, text, replace: args.replace === true, ...(x !== undefined && y !== undefined ? { x, y } : {}), client: true, ...(args.mode === 'physical' ? { mode: 'physical' as const } : {}) });
        return { text: receipt(language, 'type', win.title, r) + this.realNote(language), failed: r.ok === false || r.paused ? true : undefined };
      }
      if (action === 'key') {
        const blocked = this.realBlocked(language);
        if (blocked) return { text: blocked, failed: true };
        const keys = typeof args.keys === 'string' ? args.keys.trim() : '';
        if (!keys) return { text: t.emptyKeys, failed: true };
        // sidecar 自己解析 "ctrl+s" 这种写法；这里只支持单个组合键。
        const r = await this.engine.key({ hwnd: win.hwnd, keys, ...(x !== undefined && y !== undefined ? { x, y } : {}), client: true, ...(args.mode === 'physical' ? { mode: 'physical' as const } : {}) });
        return { text: receipt(language, 'key', win.title, r) + this.realNote(language), failed: r.ok === false || r.paused ? true : undefined };
      }
      return { text: language === 'en' ? `Unknown action "${action}".` : `不认识的 action「${action}」。`, failed: true };
    } catch (error) {
      return { text: t.failed(action, (error as Error)?.message ?? String(error)), failed: true };
    }
  }

  webUi(): WorldWebUiDecl {
    return {
      label: '独立输入',
      promptDocs: [{
        key: 'worlds.independent-input.envPrompt',
        title: '独立输入环境',
        description: '按窗口标题后台操作，不动真实鼠标。',
        role: 'envPrompt',
        path: ENV_PROMPT,
        vars: [
          { name: 'ii.enabled', description: '这个 World 是否打开。' },
          { name: 'ii.max', description: '窗口截图的最大尺寸。' },
          { name: 'ii.coords', description: '坐标的含义。' },
          { name: 'ii.cursor', description: 'AI 光标的样式、显示方式和大小。' },
          { name: 'ii.permission', description: '是否允许助手修改光标。' },
          { name: 'ii.operate', description: '助手操作时用真实鼠标/键盘还是只做后台输入。' },
          { name: 'ii.fallback', description: '后台投递无效时（终端这类窗口）是否回退到前台键盘。' },
        ],
      }],
      config: [PERMISSION_CONFIG_GROUP, FALLBACK_CONFIG_GROUP, cursorConfigGroup(this.stylesNow())],
    };
  }
}

export const definition: WorldDefinition<IndependentConfig> = {
  id: 'independent-input',
  label: '独立输入',
  defaults: () => ({ ...DEFAULTS }),
  create(ctx) {
    const merged = { ...DEFAULTS, ...(ctx.cfg ?? {}) };
    const cfg = { ...merged, ...normalizeCursorConfig(merged) };
    // 写回归一化后的值：设置页的「显示方式」下拉存的是中文标签，只有写回去才能显示出当前选项。
    if (ctx.cfg && typeof ctx.cfg === 'object') {
      Object.assign(ctx.cfg, cfg, {
        cursorMode: CURSOR_MODE_LABELS[cfg.cursorMode],
        operateCursor: OPERATE_LABELS[cfg.operateCursor],
      });
    }
    return new IndependentWorld(cfg, () => 'zh');
  },
  describe: {
    tools: [{
      name: 'independent_input',
      tags: ['act'],
      description: 'Locate a window by title and operate it with UI Automation / window messages without moving the real pointer. The AI cursor marks where the action lands.',
      parameters: {
        type: 'object',
        properties: {
          action: { type: 'string', enum: ['windows', 'capture', 'click', 'type', 'key', 'move', 'overlay', 'status', 'pause', 'resume'] },
          window: { type: 'string' },
          x: { type: 'integer' },
          y: { type: 'integer' },
          button: { type: 'string', enum: ['left', 'right', 'middle'] },
          clicks: { type: 'integer' },
          text: { type: 'string' },
          replace: { type: 'boolean' },
          mode: { type: 'string', enum: ['auto', 'physical'] },
          keys: { type: 'string' },
          fullWindow: { type: 'boolean' },
          show: { type: 'boolean' },
          cursorMode: { type: 'string', enum: ['companion', 'clean', 'hidden'] },
          cursorSize: { type: 'integer' },
          cursorStyle: { type: 'string', enum: CURSOR_STYLES },
        },
        required: ['action'],
      },
      summary: { zh: '按窗口标题后台点击/打字/按键，不动真实鼠标；AI 光标标出动作位置。', en: 'Operates a window by title with background clicks, typing and keys; the AI cursor marks where it acts.' },
    }],
    events: [],
  },
};
