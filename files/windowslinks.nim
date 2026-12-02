import std/[widestrs, winlean]

const
  FsctlGetReparsePoint = 0x000900A8'i32
  SymlinkTag = 0xA000000C'u32
  MountPointTag = 0xA0000003'u32
  ReparseHeaderSize = 8
  MaxReparseSize = 16 * 1024

# The binding is absent from winlean in Nim 2.2.8.
proc readReparseData(handle: Handle, controlCode: DWORD, input: pointer,
                     inputSize: DWORD, output: pointer, outputSize: DWORD,
                     received: var DWORD, overlapped: pointer): WINBOOL {.
  stdcall, dynlib: "kernel32", importc: "DeviceIoControl".}

proc readLinkTarget*(path: string): string =
  let widePath = newWideCString(path)
  let handle = createFileW(widePath, 0,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil, OPEN_EXISTING,
    FILE_FLAG_OPEN_REPARSE_POINT or FILE_FLAG_BACKUP_SEMANTICS, 0)
  if handle == INVALID_HANDLE_VALUE: return
  defer: discard closeHandle(handle)

  var data {.noinit.}: array[MaxReparseSize, byte]
  var received: DWORD
  if readReparseData(handle, FsctlGetReparsePoint, nil, 0, addr data[0],
                     data.len.DWORD, received, nil) == 0:
    return
  if received < ReparseHeaderSize or received > data.len: return

  template wordAt(i: int): int =
    int(data[i]) or (int(data[i + 1]) shl 8)

  let dataEnd = ReparseHeaderSize + wordAt(4)
  if dataEnd > received: return
  let tag = wordAt(0).uint32 or (wordAt(2).uint32 shl 16)
  let pathStart = case tag
    of SymlinkTag: 20
    of MountPointTag: 16
    else: return
  if dataEnd < pathStart: return

  # Prefer the display name. Some reparse points only have a substitute name.
  let hasPrintName = wordAt(14) != 0
  let offset = wordAt(if hasPrintName: 12 else: 8)
  let length = wordAt(if hasPrintName: 14 else: 10)
  if length == 0 or offset mod 2 != 0 or length mod 2 != 0 or
      pathStart + offset + length > dataEnd:
    return

  let target = newWideCString(length div 2)
  copyMem(addr target[0], addr data[pathStart + offset], length)
  target[length div 2] = Utf16Char(0)
  result = $target
  if not hasPrintName:
    const NativePrefix = "\\??\\"
    if result.len >= NativePrefix.len and result[0 ..< NativePrefix.len] == NativePrefix:
      result = "\\\\?\\" & result[NativePrefix.len .. ^1]
