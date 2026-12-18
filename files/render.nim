import std/[os, strutils, unicode]
import ./util
import ./walk

type
  ColorMode* = enum
    cmAuto, cmAlways, cmNever

  ColorTheme* = enum
    ctRainbow, ctBlue, ctPurple, ctGreen, ctRed, ctOrange, ctYellow

  Line* = object
    text: string
    contentLen: int
    size: int64
    color: bool
    hasSize: bool

  RenderOptions* = object
    color*: bool
    theme*: ColorTheme
    icons*: bool
    compact*: bool
    sizes*: bool
    termWidth*: int

const
  DimGray* = "\e[38;2;110;115;125m"
  Green* = "\e[38;2;85;200;120m"
  Cyan* = "\e[38;2;96;188;202m"
  Red* = "\e[38;2;255;100;95m"
  Amber* = "\e[38;2;255;180;80m"
  Magenta* = "\e[38;2;230;130;210m"

proc parseColorMode*(value: string): ColorMode =
  case value.toLowerAscii
  of "auto": cmAuto
  of "always": cmAlways
  of "never": cmNever
  else:
    raise newException(ValueError,
      "invalid color mode: " & value & " (expected auto, always, or never)")

proc colorEnabled*(mode: ColorMode, tty: bool): bool =
  case mode
  of cmAuto: tty
  of cmAlways: true
  of cmNever: false

proc parseColorTheme*(value: string): ColorTheme =
  case value.toLowerAscii
  of "", "default", "rainbow": ctRainbow
  of "blue": ctBlue
  of "purple": ctPurple
  of "green": ctGreen
  of "red": ctRed
  of "orange": ctOrange
  of "yellow": ctYellow
  else:
    raise newException(ValueError, "invalid color theme: " & value &
      " (expected blue, purple, green, red, orange, yellow, or rainbow)")

proc themeHue(theme: ColorTheme, depth: int): float =
  let d = min(depth, 12)
  let base = case theme
    of ctRainbow, ctBlue: 215
    of ctPurple: 275
    of ctGreen: 135
    of ctRed: 355
    of ctOrange: 25
    of ctYellow: 50
  float((base + d * 32) mod 360)

proc connectorColor(theme: ColorTheme, depth: int): string =
  let d = min(depth, 12)
  let (r, g, b) = hslToRgb(theme.themeHue(d), 0.55, 0.62)
  rgb(r, g, b)

proc dirColor(theme: ColorTheme, depth: int): string =
  let d = min(depth, 12)
  let (r, g, b) = hslToRgb(theme.themeHue(d), 0.5, 0.72)
  rgb(r, g, b)

proc addChunk(l: var Line, txt: string, fg = "", dim = false, bold = false) =
  if txt.len == 0: return
  # Only the size column depends on later lines. Encode the rest now, keeping
  # its display width separate from the UTF-8 bytes and ANSI escapes.
  let styled = l.color and (fg.len > 0 or bold or dim)
  if styled:
    l.text.add fg
    if bold: l.text.add "\e[1m"
    if dim: l.text.add "\e[2m"
  l.text.add txt
  if styled: l.text.add AnsiReset
  l.contentLen += displayWidth(txt)

proc truncateRun(s: string, maxW: int): (string, int) =
  if maxW <= 0: return ("", 0)
  var w = 0
  var i = 0
  while i < s.len:
    let l = runeLenAt(s, i)
    if l <= 0: inc i; continue
    let cw = runeWidth(runeAt(s, i))
    if w + cw > maxW:
      if w > 0:
        let cut = s[0 ..< i]
        if w + 1 <= maxW: return (cut & "…", w + 1)
        return (cut, w)
      return ("…", 1)
    inc w, cw
    inc i, l
  (s, w)

proc iconFor(n: Node): string =
  case n.kind
  of kDir: return "\u{F07B}"
  of kLink: return "\u{F0C1}"
  of kFile: discard
  let name = n.name
  let upper = name.toUpperAscii
  if upper.startsWith("README"): return "\u{F02D}"
  if upper == "MAKEFILE": return "\u{F013}"
  if upper == "DOCKERFILE": return "\u{F0B0}"
  if name.startsWith(".") and name.len > 1: return "\u{F023}"
  let ext = name.splitFile.ext.toLowerAscii
  case ext
  of ".fs", ".fsx", ".fsi", ".nim", ".rs", ".go", ".c", ".h", ".cpp", ".hpp",
     ".cc", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".py", ".pyw", ".rb",
     ".php", ".java", ".kt", ".scala", ".clj", ".lua", ".hs", ".erl", ".ex",
     ".exs", ".pl", ".sh", ".bash", ".zsh", ".fish", ".ps1", ".sql", ".zig",
     ".odin", ".v", ".vue", ".svelte", ".elm", ".dart", ".swift", ".ml",
     ".asm", ".s", ".nix": return "\u{F1C8}"
  of ".md", ".markdown", ".rst", ".txt", ".log", ".adoc": return "\u{F15C}"
  of ".json", ".yaml", ".yml", ".toml", ".ini", ".conf", ".cfg",
     ".env", ".properties": return "\u{F1C8}"
  of ".html", ".htm", ".css", ".scss", ".sass", ".less", ".xml": return "\u{F13B}"
  of ".png", ".jpg", ".jpeg", ".gif", ".svg", ".webp", ".ico", ".bmp",
     ".tiff": return "\u{F1C4}"
  of ".mp3", ".wav", ".flac", ".ogg", ".aac", ".m4a": return "\u{F1C7}"
  of ".mp4", ".mkv", ".mov", ".avi", ".webm", ".flv": return "\u{F1C6}"
  of ".zip", ".tar", ".gz", ".tgz", ".bz2", ".xz", ".7z", ".rar", ".zst":
    return "\u{F1C5}"
  of ".pdf": return "\u{F1C9}"
  of ".doc", ".docx", ".odt", ".rtf": return "\u{F1C1}"
  of ".xls", ".xlsx", ".csv", ".ods": return "\u{F1C2}"
  of ".ppt", ".pptx", ".odp": return "\u{F1C3}"
  of ".db", ".sqlite", ".sqlite3", ".mdb": return "\u{F1C0}"
  of ".lock": return "\u{F023}"
  of ".app", ".dmg", ".exe", ".deb", ".rpm": return "\u{F085}"
  else: return "\u{F016}"

proc badge(xy: string): (string, string) =
  if xy.len < 2: return ("", "")
  let x = xy[0]
  let y = xy[1]
  if x == '?' and y == '?': return ("??", Amber)
  if x == 'U' or y == 'U' or (x == 'D' and y == 'D') or (x == 'A' and y == 'A'):
    return ("!", Magenta)
  if x in {'M', 'A', 'R', 'C'} and y == ' ':
    return ($x, Green)
  if x == ' ' and y in {'M', 'A', 'D', 'R', 'C'}:
    return ($y, Red)
  if x in {'M', 'A', 'R', 'C', 'D'} and y in {'M', 'A', 'R', 'C', 'D'}:
    return ($x & $y, Red)
  ("", "")

proc emitNode(n: Node, prefix: Line, isLast: bool, opts: RenderOptions,
              lines: var seq[Line], budget: int) =
  var line = prefix
  let depth = n.depth
  let connector = if opts.color: connectorColor(opts.theme, depth) else: ""
  addChunk(line, if isLast: "└── " else: "├── ", connector)
  let isGhost = n.ignored or n.hidden
  let nameCol = if opts.color and n.kind == kDir: dirColor(opts.theme, depth) else: ""
  if opts.icons:
    addChunk(line, iconFor(n), nameCol, dim = isGhost, bold = n.kind == kDir)
    addChunk(line, " ", nameCol)
  # Compact only the presentation; nodes retain their real paths and depths.
  # Keep visibility boundaries separate so hidden/ignored styling stays clear.
  var tail = n
  var segments: seq[Node]
  if opts.compact and n.kind == kDir:
    segments.add n
    while tail.kind == kDir and tail.children.len == 1:
      let child = tail.children[0]
      if child.kind != kDir or child.hidden != tail.hidden or
          child.ignored != tail.ignored:
        break
      segments.add child
      tail = child
  var remaining = budget - line.contentLen
  if segments.len > 1:
    for segment in segments:
      let (text, width) = truncateRun(segment.name & "/", remaining)
      addChunk(line, text, dirColor(opts.theme, segment.depth),
               dim = isGhost, bold = true)
      remaining -= width
      if width < displayWidth(segment.name & "/"): break
  var name = if segments.len > 1: "" else: n.name
  if n.kind == kDir and segments.len <= 1: name.add "/"
  let (tn, _) = truncateRun(name, remaining)
  addChunk(line, tn, nameCol, dim = isGhost, bold = n.kind == kDir)
  if n.kind == kLink and n.linkTarget.len > 0:
    addChunk(line, " → " & n.linkTarget, Cyan, dim = isGhost)
  if n.kind == kFile and n.exec:
    addChunk(line, "*", Green, bold = true)
  if n.status.len > 0:
    let (b, col) = badge(n.status)
    if b.len > 0:
      addChunk(line, " [" & b & "]", col, bold = true)
  if opts.sizes and n.kind == kFile:
    line.size = n.size
    line.hasSize = true
  lines.add line
  if tail.kind == kDir and tail.children.len > 0:
    var cp = prefix
    if depth > 0:
      if isLast:
        cp.addChunk("    ")
      else:
        cp.addChunk("│   ", connector)
    for i, c in tail.children:
      emitNode(c, cp, i == tail.children.len - 1, opts, lines, budget)

proc renderTree*(root: Node, opts: RenderOptions, lines: var seq[Line]) =
  let reserved = if opts.sizes: 14 else: 0
  let budget = max(opts.termWidth - reserved, 8)
  var line = Line(color: opts.color)
  let rootCol = dirColor(opts.theme, 0)
  if opts.icons:
    addChunk(line, "\u{F07B}", rootCol, bold = true)
    addChunk(line, " ", rootCol)
  let (rn, _) = truncateRun(root.name, budget)
  addChunk(line, rn, rootCol, bold = true)
  addChunk(line, "/", rootCol, bold = true)
  lines.add line
  let prefix = Line(color: opts.color)
  for i, c in root.children:
    emitNode(c, prefix, i == root.children.len - 1, opts, lines, budget)

iterator outputChunks*(lines: seq[Line], opts: RenderOptions): string =
  ## Align sizes across the whole tree, but buffer only a batch of complete
  ## lines at a time for stdout.
  const BatchSize = 64 * 1024
  var contentMax = 0
  if opts.sizes:
    for l in lines:
      if l.contentLen > contentMax: contentMax = l.contentLen
  let sizeCol = contentMax + 4
  var batch = newStringOfCap(BatchSize)
  for l in lines:
    batch.add l.text
    if opts.sizes and l.hasSize:
      let sizeStr = humanSize(l.size)
      let pad = sizeCol - l.contentLen
      if pad > 0: batch.add spaces(pad)
      if opts.color: batch.add "\e[2m"
      batch.add sizeStr
      if opts.color: batch.add AnsiReset
    batch.add '\n'
    if batch.len >= BatchSize:
      yield batch
      batch.setLen(0)
  if batch.len > 0: yield batch

proc renderOutput*(lines: seq[Line], opts: RenderOptions): string =
  for batch in outputChunks(lines, opts):
    result.add batch
