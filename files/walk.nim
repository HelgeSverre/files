import std/[algorithm, os, sets, strutils, tables]
import ./ignore
import ./util
when defined(windows):
  import ./windowslinks
when defined(macosx):
  import std/[atomics, typedthreads]
  import ./bulkread

type
  Kind* = enum kDir, kFile, kLink

  # Children never point to their parents. Keep worker-built trees out of
  # ORC's thread-local cycle tracking when ownership passes to the caller.
  Node* {.acyclic.} = ref object
    name*: string
    kind*: Kind
    size*: int64
    exec*: bool
    linkTarget*: string
    ignored*: bool
    hidden*: bool
    status*: string
    depth*: int
    children*: seq[Node]

  WalkOptions* = object
    maxDepth*: int
    showAll*: bool
    gitignore*: IgnoreMatcher
    extra*: IgnoreMatcher

  WalkContext* = object
    ## Invariants shared by every node in a walk.
    opts: WalkOptions
    gi: IgnoreMatcher
    ex: IgnoreMatcher

  DirWalk = object
    ## Per-directory state threaded through entry handling.
    ctx: WalkContext
    dir: string
    depth: int
    fullCheck: bool
    giState: ActiveState
    exState: ActiveState
    entries: seq[Node]

proc baseName(p: string): string =
  var p = p
  while p.len > 1 and (p[^1] == '/' or p[^1] == '\\'):
    p = p[0 .. ^2]
  extractFilename(p)

proc relFromRepo(root, absPath: string): string =
  if root == "": return ""
  if not absPath.startsWith(root): return ""
  var rel = absPath.substr(root.len)
  if rel.len > 0 and (rel[0] == '/' or rel[0] == '\\'): rel = rel[1 .. ^1]
  rel

when not defined(windows):
  proc isExec(perms: set[FilePermission]): bool =
    fpUserExec in perms or fpGroupExec in perms or fpOthersExec in perms

proc newWalkContext*(opts: WalkOptions, gi, ex: IgnoreMatcher): WalkContext =
  WalkContext(opts: opts, gi: gi, ex: ex)

proc collectNode*(ctx: WalkContext, parentGi, parentEx: ActiveState,
                  dir: string, depth: int, fullCheck: bool): Node {.gcsafe.}

proc handleEntry(w: var DirWalk, name: string, isDir, isLink: bool,
                 size: int64 = -1, exec = false) =
  ## Inspect one directory entry: decide if it is hidden/ignored, build its
  ## node, and recurse into subdirectories.
  let ctx = w.ctx
  let gi = ctx.gi
  let ex = ctx.ex
  if w.depth == 0 and name == ".git": return
  let isHidden = name.startsWith(".")
  if isHidden and not ctx.opts.showAll: return
  let giHit = gi != nil and name in w.giState.literals
  let exHit = ex != nil and name in w.exState.literals
  let needFull = w.fullCheck or giHit or exHit
  var path: string
  var isIgn: bool
  if needFull:
    path = w.dir / name
    isIgn = (gi != nil and gi.isIgnoredActive(w.giState.active, path, isDir)) or
            (ex != nil and ex.isIgnoredActive(w.exState.active, path, isDir))
  else:
    isIgn = (gi != nil and gi.entryIgnored(w.giState.alwaysRules, name, isDir)) or
            (ex != nil and ex.entryIgnored(w.exState.alwaysRules, name, isDir))
  if isIgn and not ctx.opts.showAll: return
  if not needFull and (isDir or isLink or size < 0): path = w.dir / name
  if isLink:
    var n = Node(name: name, kind: kLink, depth: w.depth + 1,
                 hidden: isHidden, ignored: isIgn)
    try:
      when defined(windows):
        n.linkTarget = readLinkTarget(path)
      else:
        n.linkTarget = expandSymlink(path)
    except CatchableError:
      discard
    try:
      let fi = getFileInfo(path, followSymlink = true)
      n.size = fi.size
      when not defined(windows):
        n.exec = isExec(fi.permissions)
    except CatchableError:
      discard
    w.entries.add n
  elif isDir:
    var child = collectNode(ctx, w.giState, w.exState, path, w.depth + 1,
                            w.fullCheck or giHit or exHit)
    child.hidden = isHidden
    child.ignored = isIgn
    child.depth = w.depth + 1
    w.entries.add child
  else:
    var n = Node(name: name, kind: kFile, depth: w.depth + 1,
                 hidden: isHidden, ignored: isIgn)
    if size >= 0:
      n.size = size
      n.exec = exec
    else:
      try:
        let li = getFileInfo(path, followSymlink = false)
        n.size = li.size
        when not defined(windows):
          n.exec = isExec(li.permissions)
      except CatchableError:
        discard
    w.entries.add n

when defined(macosx):
  # Parallelize only at the root to bound threads and open descriptors.
  const WalkWorkers = 8
  type
    RootQueue = ref object
      entries: seq[BulkEntry]
      next: Atomic[int]

    RootWorker = ref object
      queue: RootQueue
      walk: DirWalk

  proc handleBulk(w: var DirWalk, e: BulkEntry) =
    handleEntry(w, e.name, e.kind == okDir, e.kind == okLink, e.size, e.exec)

  proc hasGitignore(raw: seq[BulkEntry]): bool =
    # Let loadGitignore resolve case sensitivity on the actual filesystem.
    for e in raw:
      if e.name.len == ".gitignore".len and cmpIgnoreCase(e.name, ".gitignore") == 0:
        return true

  proc drain(w: var DirWalk, queue: RootQueue) =
    while true:
      let i = queue.next.fetchAdd(1, moRelaxed)
      if i >= queue.entries.len: break
      w.handleBulk(queue.entries[i])

  proc runWorker(worker: RootWorker) {.thread.} =
    worker.walk.drain(worker.queue)

  proc copyMatcher(m: IgnoreMatcher): IgnoreMatcher =
    if m != nil:
      new(result)
      result[] = m[]

  proc walkInParallel(w: var DirWalk, raw: sink seq[BulkEntry]) =
    # Workers share the immutable root listing. Each owns its matcher so
    # loading nested ignore files cannot affect a sibling's rules.
    let queue = RootQueue(entries: move(raw))
    var workers: array[WalkWorkers - 1, RootWorker]
    var threads: array[WalkWorkers - 1, Thread[RootWorker]]
    var started = 0
    for i in 0 ..< workers.len:
      var opts = w.ctx.opts
      opts.gitignore = copyMatcher(w.ctx.gi)
      opts.extra = copyMatcher(w.ctx.ex)
      let ctx = newWalkContext(opts, opts.gitignore, opts.extra)
      workers[i] = RootWorker(queue: queue, walk: DirWalk(ctx: ctx, dir: w.dir,
        giState: w.giState, exState: w.exState, fullCheck: w.fullCheck))
      try:
        createThread(threads[i], runWorker, workers[i])
        inc started
      except ResourceExhaustedError:
        break
    try:
      w.drain(queue)
    finally:
      for i in 0 ..< started:
        joinThread(threads[i])
    for i in 0 ..< started:
      w.entries.add workers[i].walk.entries

  proc shouldParallelize(w: DirWalk, raw: seq[BulkEntry]): bool =
    if w.depth != 0 or w.ctx.opts.maxDepth == 1: return false
    var dirs = 0
    for e in raw:
      if e.kind == okDir and (w.ctx.opts.showAll or not e.name.startsWith(".")):
        inc dirs
        if dirs >= WalkWorkers: return true

proc walkDirEnum(w: var DirWalk) =
  ## Portable fallback enumeration for platforms without getattrlistbulk.
  try:
    for kind, path in walkDir(w.dir):
      let name = baseName(path)
      let isDir = kind == pcDir
      let isLink = kind == pcLinkToDir or kind == pcLinkToFile
      try:
        handleEntry(w, name, isDir, isLink)
      except CatchableError:
        # Skip a single problematic entry rather than dropping the rest of the
        # directory (walkDir can raise mid-iteration on Windows).
        discard
  except CatchableError:
    discard

proc finishDir(w: var DirWalk, result: Node) =
  ## Sort a directory's children (dirs first, natural name order) and attach
  ## them to the result node.
  proc byName(a, b: Node): int =
    let ad = a.kind == kDir
    let bd = b.kind == kDir
    if ad != bd: return (if ad: -1 else: 1)
    let ag = a.ignored or a.hidden
    let bg = b.ignored or b.hidden
    if ag != bg: return (if ag: 1 else: -1)
    naturalCompare(a.name, b.name)
  w.entries.sort(byName)
  result.children = w.entries

proc collectNode*(ctx: WalkContext, parentGi, parentEx: ActiveState,
                  dir: string, depth: int, fullCheck: bool): Node =
  ## Recursively collect `dir` into a Node tree, honoring .gitignore rules.
  ## `parentGi`/`parentEx` are the active rules for the parent directory; the
  ## child's rules extend them. `fullCheck` marks subtrees that need
  ## full-precision matching (an ancestor was a rule literal, or a complex
  ## rule applies).
  result = Node(name: baseName(dir), kind: kDir, depth: depth)
  let gi = ctx.gi
  let ex = ctx.ex
  if ctx.opts.maxDepth >= 0 and depth >= ctx.opts.maxDepth:
    return
  when defined(macosx):
    var raw: seq[BulkEntry]
    let useBulk = listDirBulk(dir, raw)
    let checkIgnore = not useBulk or raw.hasGitignore()
  else:
    const checkIgnore = true
  if gi != nil and checkIgnore: gi.loadGitignore(dir)
  var w = DirWalk(ctx: ctx, dir: dir, depth: depth)
  w.giState = if gi != nil:
                (if depth == 0: gi.initialState(dir)
                 else: gi.activeForState(parentGi.active, dir))
              else: ActiveState()
  w.exState = if ex != nil:
                (if depth == 0: ex.initialState(dir)
                 else: ex.activeForState(parentEx.active, dir))
              else: ActiveState()
  w.fullCheck = fullCheck or w.giState.complex or w.exState.complex
  when defined(macosx):
    if useBulk:
      if w.shouldParallelize(raw):
        w.walkInParallel(move(raw))
      else:
        for e in raw: w.handleBulk(e)
      finishDir(w, result)
      return
  walkDirEnum(w)
  finishDir(w, result)

proc assignStatuses*(root: Node, repoRoot, absRoot: string,
                     statuses: Table[string, string]): int =
  ## Stamp git status badges onto the tree after the walk, once git has
  ## finished on its background thread. Tree nodes don't carry their paths, so
  ## reconstruct them as we descend. Returns how many nodes were stamped, which
  ## scopes the footer's change count to the walked subtree.
  if statuses.len == 0: return 0
  var stamped = 0
  proc go(n: Node, path: string) =
    if n.kind != kDir:
      let rel = relFromRepo(repoRoot, path)
      if rel in statuses:
        n.status = statuses[rel]
        inc stamped
    for c in n.children:
      go(c, path / c.name)
  go(root, absRoot)
  stamped

proc summarize*(n: Node, dirs, files: var int, bytes: var int64) =
  case n.kind
  of kDir: inc dirs
  else:
    inc files
    bytes += n.size
  for c in n.children:
    summarize(c, dirs, files, bytes)
