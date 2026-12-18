import std/[os, tempfiles, unittest]
import files/[ignore, walk]
when defined(macosx):
  import files/bulkread

proc collect(root: string, maxDepth = -1): Node =
  let gi = newIgnoreMatcher()
  let extra = newIgnoreMatcher()
  extra.addRuleExtra(root, "*.skip")
  let opts = WalkOptions(maxDepth: maxDepth, gitignore: gi, extra: extra)
  collectNode(newWalkContext(opts, gi, extra), ActiveState(), ActiveState(),
              root, 0, false)

suite "directory traversal":
  test "wide roots preserve sorting, depth, and sibling-specific rules":
    let root = createTempDir("files-walk-", "")
    defer: removeDir(root)
    writeFile(root / ".gitignore", "*.tmp\n")
    for i in countdown(15, 0):
      let dir = root / ("dir" & $i)
      createDir(dir)
      writeFile(dir / ".gitignore", (if i mod 2 == 0: "b\n" else: "a\n"))
      for name in ["a", "b", "root.tmp", "extra.skip"]:
        writeFile(dir / name, "ok")
    for pass in 1 .. 3:
      let tree = collect(root)
      require tree.children.len == 16
      for i, dir in tree.children:
        check dir.name == "dir" & $i
        require dir.children.len == 1
        check dir.children[0].name == (if i mod 2 == 0: "a" else: "b")
        check dir.children[0].size == 2
    let shallow = collect(root, 1)
    check shallow.children.len == 16
    for dir in shallow.children:
      check dir.children.len == 0

  when defined(macosx):
    test "bulk metadata matches file sizes and executable bits and preserves links":
      let root = createTempDir("files-bulk-", "")
      defer: removeDir(root)
      writeFile(root / "empty", "")
      writeFile(root / "run", "hello")
      setFilePermissions(root / "empty", {fpUserRead, fpUserWrite})
      setFilePermissions(root / "run", {fpUserRead, fpUserWrite, fpGroupExec})
      createSymlink("run", root / "link")
      var entries: seq[BulkEntry]
      require listDirBulk(root, entries)
      for e in entries:
        case e.name
        of "empty":
          check e.size == 0
          check not e.exec
        of "run":
          check e.size == 5
          check e.exec
        of "link":
          check e.kind == okLink
          check e.size < 0
        else: discard
      let tree = collect(root)
      require tree.children.len == 3
      check tree.children[0].size == 0
      check tree.children[1].kind == kLink
      check tree.children[1].linkTarget == "run"
      check tree.children[1].size == 5
      check tree.children[2].exec
