import std/[os, osproc, strtabs, strutils, tempfiles, unittest]
when defined(windows):
  import std/[widestrs, winlean]

suite "compact CLI integration":
  test "filtering, depth, environment, and statistics use real filesystem paths":
    let root = createTempDir("files-compact-", "")
    defer: removeDir(root)
    createDir(root / "src" / "main" / "kotlin")
    writeFile(root / "src" / "main" / "kotlin" / "Model.kt", "hello")
    writeFile(root / "src" / "main" / "notes.txt", "side file")
    let binary = getCurrentDir() / "bin" / "files"
    if not fileExists(binary):
      let (buildOutput, buildCode) = execCmdEx(
        "nim c -d:release --opt:speed -o:" & quoteShell(binary) & " files.nim")
      doAssert buildCode == 0, buildOutput
    let cmd = quoteShell(binary) & " --no-git --no-icons --no-color --no-sizes " & quoteShell(root)
    when defined(windows):
      let env = newStringTable(modeCaseInsensitive)
    else:
      let env = newStringTable(modeCaseSensitive)
    for name, value in envPairs(): env[name] = value
    for name in ["FILES_COMPACT", "FILES_DEPTH", "FILES_ALL", "FILES_DEFAULTS",
                 "FILES_COLOR_THEME"]:
      env[name] = ""
    env["FILES_COMPACT"] = "1"
    let (normal, code) = execCmdEx(cmd, env = env)
    check code == 0
    check "└── src/main/\n" in normal
    check "4 dirs · 2 files" in normal
    let (filtered, filteredCode) = execCmdEx(cmd & " --ignore=notes.txt", env = env)
    check filteredCode == 0
    check "└── src/main/kotlin/\n    └── Model.kt" in filtered
    check "4 dirs · 1 files" in filtered
    let (limited, limitedCode) = execCmdEx(cmd & " --depth=2", env = env)
    check limitedCode == 0
    check "└── src/main/\n" in limited
    check "kotlin" notin limited
    check "3 dirs · 0 files" in limited
    let (expanded, expandedCode) = execCmdEx(cmd & " --no-compact", env = env)
    check expandedCode == 0
    check "└── src/\n    └── main/" in expanded
    env["FILES_COMPACT"] = "0"
    let (explicit, explicitCode) = execCmdEx(cmd & " --compact", env = env)
    check explicitCode == 0
    check explicit == normal
    when defined(windows):
      check "Model.kt*" notin normal
      check "notes.txt*" notin normal

      # Unprivileged creation works with Developer Mode. Elevated runs also
      # exercise this fixture, even when Developer Mode is disabled.
      let directoryLink = newWideCString(root / "directory-link")
      let directoryTarget = newWideCString("src")
      let created = createSymbolicLinkW(directoryLink, directoryTarget, 3)
      let creationError = getLastError()
      if created != 0:
        defer: check removeDirectoryW(directoryLink) != 0
        let danglingLink = newWideCString(root / "dangling-link")
        let danglingTarget = newWideCString("missing-é.txt")
        require createSymbolicLinkW(danglingLink, danglingTarget, 2) != 0
        let (links, linksCode) = execCmdEx(cmd & " --no-compact", env = env)
        check linksCode == 0
        check "directory-link → src\n" in links
        check "dangling-link → missing-é.txt\n" in links
        check links.count("Model.kt") == 1
      else:
        check creationError == 1314 # ERROR_PRIVILEGE_NOT_HELD
