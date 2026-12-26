// What a Diri plugin can use, for completion and checks in an editor (jsconfig.json beside it turns
// them on). Plugins are plain JavaScript, not a web page: there is no document and no fetch.

/** `globalThis.plugin = { … }` is what Diri runs. Only `render` is required. */
interface DiriPlugin {
  /** Once, before the first `render`. What it awaits may arrive later: a frame is drawn after it does. */
  init?(): void | Promise<void>;
  /** Draws the whole tab. Called after a click, a key, an answer, an event, a timer or a change of size. */
  render(view: DiriView): void;
  /** Keys that no text field took. A plugin without it scrolls with the arrows, Page Up, Page Down, Home and End. */
  key?(event: DiriKey): void;
  /**
   * A press, and then where it is dragged until it ends, also outside the tab. Not for presses on buttons,
   * text fields, tabs, rows, checkboxes and pictures.
   */
  pointer?(event: DiriPointer): void;
  /** Two fingers on the trackpad, the mouse wheel and a pinch, outside `ui.scroll` areas. At most once a frame. */
  wheel?(event: DiriWheel): void;
  /** Tells an agent in the pane beside this tab what is on screen. 1024 characters at most. */
  paneContext?(): string;
}

declare var plugin: DiriPlugin;

interface DiriView {
  /** The tab's size, in points. */
  readonly w: number;
  readonly h: number;
  readonly dark: boolean;
  /** Where the pointer is, -1 outside the tab. A plugin that reads these is drawn again as it moves. */
  readonly mx: number;
  readonly my: number;
}

interface DiriKey {
  key: "Escape" | "Enter" | "Tab" | "Backspace" | "Delete" | "ArrowLeft" | "ArrowRight" | "ArrowUp" | "ArrowDown" | "Home" | "End" | "PageUp" | "PageDown";
  shift: boolean;
  ctrl: boolean;
  alt: boolean;
}

interface DiriPointer {
  /** "move" comes at most once a frame. */
  type: "down" | "move" | "up";
  x: number;
  y: number;
  /** The `diri.ui.hit` id under the pointer on "down", or "". */
  hit: string;
  shift: boolean;
  ctrl: boolean;
  alt: boolean;
  /** ⌘. */
  meta: boolean;
}

interface DiriWheel {
  /** Where the pointer is. */
  x: number;
  y: number;
  /** How far what you draw moves with the fingers. 0 while zooming. */
  dx: number;
  dy: number;
  /** From a pinch, or the wheel with ⌘ or Ctrl: above 0 zooms in. Multiply your scale by `Math.exp(zoom)`. */
  zoom: number;
  shift: boolean;
  ctrl: boolean;
  alt: boolean;
  meta: boolean;
}

/** Colours of the person's theme. `series-*` are for charts and tell eight things apart. */
type DiriThemeColor =
  | "bg" | "surface" | "elevated" | "border" | "border-strong" | "text" | "secondary" | "muted" | "accent"
  | "good" | "warn" | "bad" | "hover" | "active" | "primary-bg" | "primary-fg"
  | "series-0" | "series-1" | "series-2" | "series-3" | "series-4" | "series-5" | "series-6" | "series-7";
/** A theme colour, "#rrggbb", "#rrggbbaa", or 0xrrggbbaa. */
type DiriColor = DiriThemeColor | (string & {}) | number;
type DiriTextStyle = "regular" | "medium" | "semibold" | "mono" | "tabular";
type DiriTone = "neutral" | "info" | "good" | "warn" | "bad";

type DiriIcon =
  | "search-md" | "plus" | "x-close" | "settings-01" | "moon-01" | "sun" | "layout-left" | "layout-right"
  | "chevron-down" | "chevron-up" | "chevron-selector-vertical" | "arrow-up" | "copy-01" | "check" | "bell-01"
  | "palette" | "info-circle" | "columns-02" | "terminal-square" | "message-chat-circle" | "file-06" | "globe-02"
  | "folder" | "dots-horizontal" | "git-branch-02" | "switch-horizontal-01" | "pin-02" | "archive" | "arrow-left"
  | "arrow-right" | "refresh-cw-01" | "link-external-01" | "chevron-right" | "edit-03" | "lightbulb-02"
  | "alert-circle" | "microphone-01" | "volume-max" | "arrow-down" | "bar-chart-01" | "chevron-left" | "calendar"
  | "clock" | "alarm-clock" | "alarm-clock-off" | "undo-2" | "filter-lines" | "text-quote" | "list-plus"
  | "corner-up-right" | "server" | "hexagon" | "code-brackets" | "package" | "activity" | "book-open" | "laptop"
  | "mouse-pointer" | "window-close" | "keyboard" | "grid-01" | "pick-element" | "annotate-region" | "viewport-fill"
  | "viewport-mobile" | "viewport-tablet" | "rotate-cw" | "stop-square" | "layout-top" | "layout-bottom" | "cloud"
  | "puzzle" | "key" | "lock" | "eye" | "eye-off" | "pen" | "shape-box" | "shape-arrow" | "text-tool" | "trash"
  | "maximize-01" | "volume-x";

interface DiriThread {
  id: string;
  title: string;
  /** The folder its agent works in. */
  cwd: string;
  /** Its agent is working now. */
  running: boolean;
  /** Milliseconds, like every time here: `new Date(thread.updated)`. */
  updated: number;
  messages: number;
  /** The start of the last message. */
  preview: string;
}

interface DiriEvent {
  id: string;
  /** Where it came from, such as "github". */
  source: string;
  type: string;
  summary: string;
  time: number;
  /** The chat it started or went to, or "". */
  threadId: string;
}

interface DiriNote {
  id: string;
  title: string;
  updated: number;
}

interface DiriSchedule {
  id: string;
  name: string;
  on: boolean;
  /** When it runs next. */
  next: number;
}

/** A picture from `fs.image`, with its size in pixels. */
interface DiriImage {
  readonly id: number;
  readonly w: number;
  readonly h: number;
}

interface DiriCommit {
  sha: string;
  short: string;
  parents: string[];
  /** Such as "HEAD -> main" and "tag: v1.2.0". */
  refs: string[];
  author: string;
  time: number;
  subject: string;
}

interface DiriBranch {
  name: string;
  sha: string;
  current: boolean;
}

/** Keeps the same keys apart, for example by project: pass its folder. Without it there is one place for all. */
type DiriScope = string;

declare const diri: {
  /** Draws. Positions and sizes are in points from the tab's top left, only inside `render`. */
  readonly draw: {
    rect(x: number, y: number, w: number, h: number, fill: DiriColor, radius?: number, border?: DiriColor, borderWidth?: number): void;
    line(x1: number, y1: number, x2: number, y2: number, width: number, color: DiriColor): void;
    /** From the first point to the last, pulled towards the two between. */
    curve(x1: number, y1: number, cx1: number, cy1: number, cx2: number, cy2: number, x2: number, y2: number, width: number, color: DiriColor): void;
    /** One line, cut with "…" at `maxWidth`. 0: not cut. `size` is 9 to 32 and 13 when left out. */
    text(text: string, x: number, y: number, maxWidth?: number, size?: number, color?: DiriColor, style?: DiriTextStyle, align?: "left" | "center" | "right"): void;
    textMeasure(text: string, size?: number, style?: DiriTextStyle): number;
    icon(x: number, y: number, size: number, name: DiriIcon, color?: DiriColor): void;
    /**
     * All of a picture, as large as fits. Without `h` it is as high as its proportions make it. A click on it
     * opens it over the window, unless you put something there that can be clicked. About six large ones fit in view.
     */
    image(image: DiriImage, x: number, y: number, w: number, h?: number, radius?: number): void;
    /** What is drawn until `clipPop` shows only inside this. */
    clipPush(x: number, y: number, w: number, h: number): void;
    clipPop(): void;
  };

  /**
   * Controls that look like Diri's. Draw them in every `render`: each says what happened to it since the last one.
   * `id` is a name of your own, different for each thing on screen.
   */
  readonly ui: {
    /** True in the `render` after a click. */
    button(id: string, label: string, x: number, y: number, w: number, h: number, variant?: "primary" | "secondary" | "outline" | "ghost", disabled?: boolean): boolean;
    tab(id: string, label: string, x: number, y: number, w: number, h: number, active?: boolean): boolean;
    /** A line of a list. 1: clicked, 2: the pointer is on it, 3: both. */
    row(id: string, x: number, y: number, w: number, h: number, selected?: boolean): number;
    /** A clickable area with no look of its own. */
    hit(id: string, x: number, y: number, w: number, h: number): boolean;
    hovered(id: string): boolean;
    checkbox(id: string, label: string, x: number, y: number, checked: boolean): boolean;
    /** A text field. Diri keeps what is typed. `submitted`: Enter was pressed. */
    input(id: string, placeholder: string, x: number, y: number, w: number, h: number): { value: string; changed: boolean; submitted: boolean };
    setInput(id: string, value: string): void;
    /** Returns its width. */
    pill(text: string, x: number, y: number, h?: number, tone?: DiriTone): number;
    metric(label: string, value: string, delta: string, x: number, y: number, w: number, h: number, tone?: DiriTone): void;
    /** A panel. From level 3 on, nothing shows through: use those for a menu over other things. */
    surface(x: number, y: number, w: number, h: number, level?: 0 | 1 | 2 | 3 | 4 | 5, radius?: number): void;
    divider(x: number, y: number, w: number): void;
    /**
     * An area that scrolls, up to 4 in a tab. Returns how far it is scrolled: subtract it from what you draw in it.
     * @example
     * const top = 60 - diri.ui.scroll(0, 60, w, h - 60, rows.length * 34);
     */
    scroll(x: number, y: number, w: number, h: number, contentHeight: number): number;
    /** `area` counts the `scroll` calls of a `render` from 0. */
    scrollTo(offset: number, area?: number): void;
    setCursor(cursor: "arrow" | "pointer" | "text" | "ew-resize" | "ns-resize"): void;
    themeColor(name: DiriThemeColor): number;
  };

  /** Kept on this computer, for this plugin alone. A value is anything JSON holds, 64 KB at most. */
  readonly storage: {
    /** null when there is none. */
    get(key: string, scope?: DiriScope): Promise<any>;
    set(key: string, value: any, scope?: DiriScope): Promise<void>;
    del(key: string, scope?: DiriScope): Promise<void>;
    /** Keys that start with `prefix`, the last changed first. */
    list(prefix?: string, scope?: DiriScope): Promise<{ key: string; value: any }[]>;
  };

  /**
   * Runs `fn` when something changed, and gives back a function that stops it. Read what you need again in it.
   * "threads", "events", "notes", "schedules" and "git" need the permission that reads them.
   * "files": something changed in a folder it may read, "fs:read:~/…". "project": the tab is in another project.
   * "shown": the tab came into view, or the person came back to Diri with it open.
   */
  on(name: "threads" | "events" | "notes" | "schedules" | "git" | "files" | "project" | "shown", fn: () => void): () => void;

  /** Needs "threads:read", and `send` needs "threads:send" and a click just before. */
  readonly threads: {
    list(): Promise<DiriThread[]>;
    /** The chat beside this tab, or the last one. */
    active(): Promise<DiriThread | null>;
    /**
     * Sends an agent a message, marked as from this plugin. Three a minute at most, 16 KB each.
     * `images` go with it, 8 at most: "[Image 1]" in the message is the first of them.
     */
    send(threadId: string, message: string, options?: { images?: DiriImage[] }): Promise<void>;
  };
  /** The last 100 events, newest first. Needs "events:read". */
  readonly events: { list(): Promise<DiriEvent[]> };
  /** Needs "notes:read". */
  readonly notes: { list(): Promise<DiriNote[]> };
  /** Needs "schedules:read". */
  readonly schedules: { list(): Promise<DiriSchedule[]> };

  /** Opens things in Diri. Needs "nav" and a click just before. */
  readonly nav: {
    openThread(id: string): Promise<void>;
    openNote(id: string): Promise<void>;
    /** The project's changes, or those of one commit by its full id. */
    openDiff(sha?: string): Promise<void>;
    /** A file of the project, by its path in it. */
    openFile(path: string, line?: number): Promise<void>;
    /** Outside Diri. Needs "url:https", or "url:" and one of slack, linear, notion, figma, vscode, cursor, zed. */
    openUrl(url: string): Promise<void>;
  };

  /** The project the tab is in. Needs "git:read". */
  readonly git: {
    /** The newest first, of every branch. 100 commits unless you say, 1000 at most. */
    log(options?: { limit?: number }): Promise<DiriCommit[]>;
    /** null when the project isn't a git repository. `dirty` is the number of changed files. */
    status(): Promise<{ branch: string; dirty: number; cwd: string } | null>;
    branches(): Promise<DiriBranch[]>;
  };
  /**
   * Files of the project need "fs:read". Those of another folder need its own permission, such as
   * "fs:read:~/notes", and are named the same way: "~/notes/today.md". Never those that hold keys.
   */
  readonly fs: {
    /** A text file, 256 KB at most. */
    read(path: string): Promise<string>;
    /** A PNG, JPEG or GIF, and on a Mac a WebP, to draw or send. */
    image(path: string): Promise<DiriImage>;
  };
  /** Load remote assets. Needs "images:https". */
  readonly net: {
    /** Downloads an https:// PNG, JPEG or GIF (and WebP on Mac), cached locally, to draw or send. */
    image(url: string): Promise<DiriImage>;
  };
  /**
   * Runs one program in the project's folder. Needs "exec:" and its name, or "git:write" for git. Fails with
   * "gh isn't installed" when there is none.
   */
  exec(program: string, args?: string[]): Promise<{ code: number; stdout: string; stderr: string }>;
  /** Uses a tool of an MCP server that is on in Diri. Needs "mcp:" and the server's name. */
  readonly mcp: { call(server: string, tool: string, args?: object): Promise<any> };

  /** Any call by name, such as "threads.list". */
  call(name: string, args?: object): Promise<any>;
};

/** Lines go to the log of a plugin added from a folder: `diri-odin --plugin log <id>`. */
declare const console: Record<"log" | "info" | "debug" | "warn" | "error", (...parts: any[]) => void>;
declare function setTimeout(fn: (...args: any[]) => void, ms?: number, ...args: any[]): number;
declare function setInterval(fn: (...args: any[]) => void, ms?: number, ...args: any[]): number;
declare function clearTimeout(id: number | undefined): void;
declare function clearInterval(id: number | undefined): void;
/** Before the next frame. For motion: it keeps drawing for as long as it is asked for. */
declare function requestAnimationFrame(fn: (ms: number) => void): number;
declare function cancelAnimationFrame(id: number): void;
declare const performance: { now(): number };
