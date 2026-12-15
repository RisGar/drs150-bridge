# How this was reverse-engineered

Verified against **DRS150.ds v1.4.25.1015** and **CaptureOnTouch 4.18.26.0309**
(`ApTWAIN.framework`) on macOS 27 / Apple Silicon.

## Driver ABI

`DS_Entry` uses the **legacy Mac argument order** — no `pDest`:

```
TW_UINT16 DS_Entry(TW_IDENTITY *pOrigin, TW_UINT16 MSG, TW_UINT16 DAT, TW_UINT32 DG, TW_MEMREF pData)
```

`TW_IDENTITY` is **168 bytes, pointer-sized `Id`**:

| offset        | field                                                            |
| ------------- | ---------------------------------------------------------------- |
| 0             | `Id` (pointer-sized!)                                            |
| 8             | `Version` (4 × u16 + `Info[34]`)                                 |
| 50 / 52       | `ProtocolMajor` / `ProtocolMinor`                                |
| 56            | `SupportedGroups`                                                |
| 60 / 94 / 128 | `Manufacturer` / `ProductFamily` / `ProductName` (34 bytes each) |

- Exclusive lock on `/tmp/dr_s150` before opening.
- Loads USB support via `+[NSBundle bundleWithIdentifier:@"com.canonElectronics.drS150"]` →
  `Contents/Frameworks/DRUSBScanner.bundle`, so it must be loaded as a bundle.
- "Trusted client" check: caller's `Manufacturer` must be `" 1044FFCC35D84CBC86B6B0CC1B64595C"`.
- `CeiLogger::isEnabled()` gates logging on marker files (`/tmp/DRS150.log`,
  `/usr/local/etc/DRC225.log`); the default log path needs root.

## Canon's source manager (`ApDSM_Entry`)

Apple's `DSM_Entry` is a stub that enumerates nothing, so the bridge goes through CaptureOnTouch's
`ApDSM_Entry`. These are the calls that work:

| Call                 | Correct form                                                                                                                                                               |
| -------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `OPENDSM`            | `pData` **must be a `CFStringRef`** with the sources folder (`CFSTR("/Library/Image Capture/TWAIN Data Sources")`). `NULL` → no sources; a C string → crash in `CFRetain`. |
| enumeration          | `DAT_IDENTITY` with `MSG_GETFIRST` (4) / `MSG_GETNEXT` (5), not `MSG_GET` (1). Unhandled triplets return `TWRC_FAILURE` with condition code 9 = "not implemented".         |
| source identity      | `MSG_GETFIRST` writes a 168-byte `TW_IDENTITY` into `pData`; use that buffer as `pDest` for later DS calls.                                                                |
| `OPENDS` / `CLOSEDS` | `pDest = NULL`, `pData` = that identity. With `pData = NULL` the tail jump lands outside `ApTWAIN.__text` (`EXC_BAD_ACCESS` at `0x3c`).                                    |
| capability read      | `MSG_GET` returns a **handle** in `hContainer`; dereference once (`data = *(void**)handle`).                                                                               |
| capability write     | `hContainer = &ptr_to_container`, `Flags = 0`.                                                                                                                             |
| `REGISTER_CALLBACK`  | `pDest = NULL`, `DAT_CALLBACK (0x10)`, `MSG 0x0902`, `pData` = 16-byte `{proc, refCon}`; signature `(pOrigin, pDest, DG, DAT, MSG, pData)`.                                |

Capabilities: 100/150/200/240/**300 (default)**/400/600 dpi, BW/Gray/RGB, memory transfer,
`SETUPMEMXFER` min 32 KB / max 4 GB / preferred 2 MB, ADF present. `SET ICAP_PIXELTYPE = TWPT_RGB`
transfers 24 bpp interleaved RGB (`BytesPerRow = width * 3`) and needs ~26 MB per page at 300 dpi;
`SET ICAP_BITDEPTH = 24` returns `TWRC_FAILURE` and can be ignored.

## Notifications and the shim

The driver posts `MSG_XFERREADY` / device events to its source manager via
`DSM_Entry(DG_CONTROL, DAT_CALLBACK, MSG_INVOKE_CALLBACK)`, message as `uint16` at `pData+16`
(`0x0101` = XFERREADY, `0x0104` = device event). Its `DSM_Entry` import points at the dead system
stub, so the notifications vanish. The server therefore copies the driver into
`$XDG_DATA_HOME/drs150-bridge/driver/` and repoints that one import at `libdsmshim2.dylib`
(`rust/shim`), which also exports `shim_ready` / `shim_calls` / `shim_lastmsg`. The repointed path
must be the exact same file the engine loads (`DRS150_SHIM`), or dyld loads two shims with separate
`shim_ready` flags and no page is ever delivered.

## The transfer sequence

```c
OPENDSM(CFString sources folder)
GETFIRST(identity)                 // fills a TW_IDENTITY
OPENDS(identity)
DISABLEDS                          // clear any stale session
SET: CAP_XFERCOUNT=-1, CAP_FEEDERENABLED=TRUE,
     ICAP_PIXELTYPE=GRAY, ICAP_XFERMECH=MEMORY
ENABLEDS(ShowUI = FALSE)
  per page:
    wait for XFERREADY (via the shim)     // one notification per page in the feeder
    DAT_IMAGEINFO                         // mandatory: flips the transfer-ready flag
    DAT_IMAGEMEMXFER  (loop)              // Memory{Flags=0, Length, TheMem=buffer} → XFERDONE
    ENDXFER (DG_CONTROL/DAT_PENDINGXFERS) // → Count: 0xFFFF / >0 = pull again, 0 = drained
  STOPFEEDER                              // only if stopped before the ADF ran dry
DISABLEDS / CLOSEDS(identity)
```

- `MSG_ENDXFER` is answered only on `DAT_PENDINGXFERS`, not the `DAT_XFERGROUP` alias.
- `CAP_XFERCOUNT = -1` reports `Count = 0xFFFF`, so the app pulls the next page itself instead of
  waiting for a second `XFERREADY`; `0` comes only after the last sheet.
- `CAP_XFERCOUNT = 1` is a trap: one page transfers but the driver keeps scanning in its own thread,
  so `DISABLEDS`/`CLOSEDS` pull the session out from under `CCanoDR::ScanImage` — `SIGSEGV` in
  `CCanoDR::GetResponseSelf`, panel stuck on "Scanning", next `OPENDS` fails with `TWCC_SEQERROR`.
- `DAT_IMAGEINFO` must run after `XFERREADY` and before the first `IMAGEMEMXFER`: until
  `CDataSource::GetImageInfo` sets the byte flag at `this+0xD1`, `ImageMemXfer` returns
  `TWRC_CANCEL` (3) forever. Calling it before `ENABLEDS` poisons the session.
- `TW_IMAGEMEMXFER.Memory.TheMem` is used directly unless `Flags & 0x10` (TWMF_HANDLE), then
  dereferenced once.
- `ENABLEDS` returns `0` ok, `3` (`TWRC_CANCEL`) still busy, `1` (`TWRC_FAILURE`) no device or a
  dialog on the panel.

Two more findings worth keeping: the server advertises `_uscan._tcp` with `mdns-sd` on
`drs150-bridge.local.`, because an A record for the Mac's own `.local` name makes `mDNSResponder`
rename the machine; and the server must run natively (arm64), since a Rosetta process cannot load
`/usr/bin/python3` on current macOS.
