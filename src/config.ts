/**
 * AI 光标的配置：显示方式、默认样式、大小、自定义素材目录、移动动画。
 *
 * 值是 World 配置（settings → 独立输入 → AI 光标），create() 归一化后交给引擎，
 * 引擎再通过 COOPANION_INPUT_CURSOR_* 环境变量交给 sidecar。素材在
 * src/assets/cursors/*.png（15 只内置）；也可以用「自定义素材目录」追加。
 */
import type { ConfigGroup } from 'cortico/core/config-schema.ts';

/** companion = 陪伴（一直显示）；clean = 召唤（出现后自动收起）；hidden = 隐藏（只有显式 move/overlay 才出现）。 */
export type CursorMode = 'companion' | 'clean' | 'hidden';

export interface CursorConfig {
  /** 显示方式。 */
  cursorMode: CursorMode;
  /** clean（召唤）模式下动作后停留多少毫秒再收起。 */
  cursorHoldMs: number;
  /** AI 光标边长（像素），24–192。 */
  cursorSize: number;
  /** 默认样式（overlay 不传 cursorStyle 时用它），内置 15 个或自定义目录里的名字。 */
  cursorStyle: string;
  /** 自定义素材目录（*.png，512×192，8 列×3 行，一格 64px）；空 = 只用内置。 */
  cursorAssetDir: string;
  /** 光标移动是否滑过去（关掉 = 瞬移）。 */
  cursorMoveAnim: boolean;
  /** 滑动时长（毫秒）。 */
  cursorMoveMs: number;
  /** 允许助手修改用户光标（显示/移动/改样式）；关 = 光标不出现，输入照常。 */
  allowCursorControl: boolean;
  /** 助手操作时用哪种光标：ai = 覆盖层（不碰真实鼠标）；real = 真实鼠标/键盘。 */
  operateCursor: 'ai' | 'real';
}

/** 内置样式名：与 sidecar 的 StyleNames / src/assets/cursors/*.png 一一对应（unavailiable 是上游拼写，别改）。 */
export const BUILTIN_CURSOR_STYLES: string[] = [
  'pointer', 'work', 'unavailiable', 'link', 'text',
  'cross', 'busy', 'move', 'vert', 'horz',
  'help', 'handwriting', 'dgn1', 'dgn2', 'alternate',
];

export const CURSOR_DEFAULTS: CursorConfig = {
  cursorMode: 'companion',
  cursorHoldMs: 2600,
  cursorSize: 64,
  cursorStyle: 'pointer',
  cursorAssetDir: '',
  cursorMoveAnim: true,
  cursorMoveMs: 200,
  allowCursorControl: true,
  operateCursor: 'ai',
};

/** 显示方式在设置页里用中文，存的是归一化后的英文值。 */
export const CURSOR_MODE_LABELS: Record<CursorMode, string> = {
  companion: '陪伴',
  clean: '召唤',
  hidden: '隐藏',
};

const LABEL_TO_MODE: Record<string, CursorMode> = {
  陪伴: 'companion',
  召唤: 'clean',
  隐藏: 'hidden',
};

/** 「助手操作时用哪种光标」在设置页里也用中文，存的是中文标签，内部用 ai/real。 */
export type OperateCursor = 'ai' | 'real';

export const OPERATE_LABELS: Record<OperateCursor, string> = {
  ai: 'AI 光标',
  real: '真光标',
};

const LABEL_TO_OPERATE: Record<string, OperateCursor> = {
  'AI 光标': 'ai',
  真光标: 'real',
};

/**
 * 设置页的「AI 光标」配置组。`styles` 是当前可选项（内置 15 个 + 自定义目录扫到的），
 * 因此样式是下拉而不是让人手打名字。
 */
export function cursorConfigGroup(styles: string[]): ConfigGroup {
  const options = styles.length > 0 ? styles : BUILTIN_CURSOR_STYLES;
  return {
    id: 'world:independent-input.cursor',
    owner: 'world:independent-input',
    schema: {
      type: 'object',
      title: 'AI 光标',
      description: '操作时出现的那只小人光标。样式默认 pointer；动作本身仍会按操作自动切换（点击 link、输入 text、失败 help…），只有 overlay 不指定样式时才用这里选的。',
      properties: {
        'worlds.independent-input.cursorStyle': {
          type: 'string',
          title: '光标样式',
          enum: options,
          'x-hot': false,
          description: '默认样式（pointer 是普通箭头）。自定义素材目录里的文件名会并列出现在这个下拉里。改完下一次会话生效。',
        },
        'worlds.independent-input.cursorMode': {
          type: 'string',
          title: '显示方式',
          enum: ['陪伴', '召唤', '隐藏'],
          'x-hot': false,
          description: '陪伴 = 一直显示到收起；召唤 = 出现后按下面的停留时间自动收起；隐藏 = 动作时不自动出现，只有 move / overlay 显式召唤才显示。改完下一次会话生效。',
        },
        'worlds.independent-input.cursorHoldMs': {
          type: 'integer',
          title: '召唤停留（毫秒）',
          minimum: 300,
          maximum: 10000,
          'x-hot': false,
          description: '只在「召唤」模式下有效：动作后停留这么久再收起。',
        },
        'worlds.independent-input.cursorSize': {
          type: 'integer',
          title: '光标大小（像素）',
          minimum: 24,
          maximum: 192,
          'x-hot': false,
          description: 'AI 光标的边长（素材一格是 64×64，放大按最近邻，像素风不糊）。',
        },
        'worlds.independent-input.cursorAssetDir': {
          type: 'string',
          title: '自定义素材目录',
          'x-path': { kind: 'directory' },
          'x-hot': false,
          description: '留空 = 只用内置 15 个样式。填目录后扫描其中 *.png（512×192，8 列×3 行，每帧 64px），文件名（去扩展名）就是样式名，并列进上面的下拉。尺寸不对或读不出的文件会被跳过。',
        },
        'worlds.independent-input.cursorMoveAnim': {
          type: 'boolean',
          title: '光标移动动画',
          'x-hot': false,
          description: '开 = 光标从当前位置滑到目标点再落下；关 = 瞬移。',
        },
        'worlds.independent-input.cursorMoveMs': {
          type: 'integer',
          title: '滑动时长（毫秒）',
          minimum: 20,
          maximum: 1000,
          'x-hot': false,
          description: '只在开了移动动画时有效，默认 200ms。',
        },
      },
    },
  };
}

/**
 * 「权限」配置组：单独一组，跟 AI 光标的外观设置分开放。
 * 关掉后助手不能显示/移动/改样式，点击打字等输入照常（这个扩展本来也不动真实指针）。
 */
export const PERMISSION_CONFIG_GROUP: ConfigGroup = {
  id: 'world:independent-input.permission',
  owner: 'world:independent-input',
  schema: {
    type: 'object',
    title: '权限',
    description: '助手能对这个 World 做什么。这里的开关不影响截图和输入，只决定光标能不能被助手动。',
    properties: {
      'worlds.independent-input.allowCursorControl': {
        type: 'boolean',
        title: '允许助手修改用户光标',
        'x-hot': false,
        'x-warning': true,
        description: '开 = 助手可以显示 / 移动 / 改 AI 光标（当前状态就是这个勾）；关 = 光标完全不出现，move 和 overlay 会被明确拒绝，点击、打字、按键照常。改完下一次会话生效。',
      },
      'worlds.independent-input.operateCursor': {
        type: 'string',
        title: '助手操作时使用的光标',
        enum: ['AI 光标', '真光标'],
        'x-hot': false,
        'x-warning': true,
        description: 'AI 光标 = 用覆盖层标出动作位置，全程不碰真实鼠标（默认）；真光标 = 走原来的真实鼠标 / 键盘：会移动你的指针、抢键盘焦点，动作完把指针放回原处。选真光标时「允许助手修改用户光标」必须同时打开。改完下一次会话生效。',
      },
    },
  },
};

/** 「回退」配置组：后台投递对终端、自绘界面无效时怎么办。 */
export const FALLBACK_CONFIG_GROUP: ConfigGroup = {
  id: 'world:independent-input.fallback',
  owner: 'world:independent-input',
  schema: {
    type: 'object',
    title: '回退',
    description: '有些窗口（终端、自绘界面）根本不看投递过去的窗口消息，后台打字、按键会悄无声息地失败。这里决定遇到它们怎么办。',
    properties: {
      'worlds.independent-input.frontFallback': {
        type: 'boolean',
        title: '后台无效时回退前台键盘',
        'x-hot': false,
        'x-warning': true,
        description: '开 = 认出终端这类窗口后，自动把目标窗口切到前台、用真实键盘打字 / 按键，打完把焦点切回原来的窗口；会短暂抢一下焦点，真实鼠标指针不动。关 = 不抢焦点，直接回报「这个窗口不认后台输入」，由助手来问你。选了「真光标」时不受这个开关影响。改完下一次会话生效。',
      },
    },
  },
};

/** 兼容旧值（companion/clean）和中文标签，统一成内部值。 */
function modeOf(raw: unknown): CursorMode | undefined {
  if (typeof raw !== 'string') return undefined;
  if (raw === 'companion' || raw === 'clean' || raw === 'hidden') return raw;
  return LABEL_TO_MODE[raw];
}

/** 把部署配置折成光标配置；没声明的字段一律用默认值。 */
export function normalizeCursorConfig(raw: unknown): CursorConfig {
  const c = { ...CURSOR_DEFAULTS };
  if (raw && typeof raw === 'object') {
    const r = raw as Record<string, unknown>;
    const mode = modeOf(r.cursorMode);
    if (mode) c.cursorMode = mode;
    if (typeof r.cursorHoldMs === 'number' && Number.isFinite(r.cursorHoldMs)) {
      c.cursorHoldMs = Math.min(10000, Math.max(300, Math.round(r.cursorHoldMs)));
    }
    if (typeof r.cursorSize === 'number' && Number.isFinite(r.cursorSize)) {
      c.cursorSize = Math.min(192, Math.max(24, Math.round(r.cursorSize)));
    }
    if (typeof r.cursorStyle === 'string' && r.cursorStyle.trim() !== '') {
      c.cursorStyle = r.cursorStyle.trim().toLowerCase();
    }
    if (typeof r.cursorAssetDir === 'string') c.cursorAssetDir = r.cursorAssetDir.trim();
    if (typeof r.cursorMoveAnim === 'boolean') c.cursorMoveAnim = r.cursorMoveAnim;
    if (typeof r.cursorMoveMs === 'number' && Number.isFinite(r.cursorMoveMs)) {
      c.cursorMoveMs = Math.min(1000, Math.max(20, Math.round(r.cursorMoveMs)));
    }
    if (typeof r.allowCursorControl === 'boolean') c.allowCursorControl = r.allowCursorControl;
    if (r.operateCursor === 'ai' || r.operateCursor === 'real') c.operateCursor = r.operateCursor;
    else if (typeof r.operateCursor === 'string' && LABEL_TO_OPERATE[r.operateCursor] !== undefined) c.operateCursor = LABEL_TO_OPERATE[r.operateCursor];
  }
  return c;
}
