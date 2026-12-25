> Warning: Mostly vibecoded and fit to my specific use-case, so don't expect this to be usable
> This is just FOSS because I believe all software should be, especially if AI was used

# DR-S150 eSCL Bridge

[![built with nix](https://builtwithnix.org/badge.svg)](https://builtwithnix.org)

Use a Canon imageFORMULA DR-S150 over USB on macOS from any AirScan client (Image Capture, NAPS2,
sane-airscan). macOS dropped the TWAIN plugin API and Canon's driver is TWAIN-only, so this daemon
advertises a virtual eSCL scanner over Bonjour and drives the real driver headlessly.

```
Image Capture / NAPS2  ──eSCL/HTTP──►  escl-server (Rust)  ──TWAIN──►  DRS150.ds  ──►  DR-S150 USB
```

## Requirements

- macOS (tested on 27/Tahoe, Apple Silicon under Rosetta)
- Canon DR-S150 driver, installing `/Library/Image Capture/TWAIN Data Sources/DRS150.ds`
- CaptureOnTouch installed — it provides `ApTWAIN.framework`, the only working source manager
- Xcode command line tools, Nix with flakes
- Scanner on USB, panel set to USB connection mode

## Build and deploy

```sh
nix build .#default   # result/bin/{escl-server,drs150scan} + result/lib/libdsmshim2.dylib
```

Three packages: `drs150scan` (Objective-C, x86_64 — Canon's driver is x86_64-only, so it runs under
Rosetta), `dsmshim` (Rust cdylib, x86_64 — the driver's `DSM_Entry` import points at it),
`escl-server` (Rust, native — eSCL/HTTP + Bonjour).

```nix
{
  imports = [ inputs.drs150-bridge.homeModules.default ];
  services.drs150-bridge.enable = true;
  # bind = "127.0.0.1";   # default
  # port = 8632;
}
```

That installs a launchd user agent (`gui/$UID/drs150-bridge`) running `bin/escl-server`, restarting
it on failure. The system driver is never modified: at startup the server copies it to
`$XDG_DATA_HOME/drs150-bridge/driver/`, repoints `DSM_Entry` with `install_name_tool`, signs the
copy ad-hoc, and reuses it until the driver or the shim path changes.

Open Image Capture and pick **“Canon DR-S150 (bridge)”**.

## Configuration

| Variable                           | Default                  | Meaning                          |
| ---------------------------------- | ------------------------ | -------------------------------- |
| `ESCL_BIND`                        | `127.0.0.1`              | listen address                   |
| `ESCL_PORT`                        | `8632`                   | HTTP port                        |
| `ESCL_NAME`                        | `Canon DR-S150 (bridge)` | Bonjour service name             |
| `ESCL_MDNS_HOST`                   | `drs150-bridge.local.`   | SRV target published             |
| `ESCL_UUID`                        | fixed UUID               | must stay stable across restarts |
| `ESCL_DATA_DIR` / `ESCL_STATE_DIR` | XDG defaults             | spool / log locations            |

Logs are in `~/.local/state/drs150-bridge/` (`server.log`, `scan-engine.log`, `shim.log`); spool and
patched driver in `~/.local/share/drs150-bridge/`. Colour is per job, from the posted
`<scan:ColorMode>`. The daemon binds loopback only and registers `_uscan._tcp` itself; set
`bind = "0.0.0.0"` to share it, then allow `result/bin/escl-server` through the macOS firewall. Note
that Bonjour is link-local, and that there is no authentication: any client that can reach the port
pulls real paper through the ADF. An unplugged scanner keeps the service up: `ScannerStatus` reports
`Stopped` / `ScannerAdfEmpty` and `POST /eSCL/ScanJobs` answers `503`.

## Verify

```sh
scripts/smoke-test.sh          # status, capabilities, Bonjour, job creation
scripts/smoke-test.sh --scan   # drains the ADF, saves the JPEGs
```

Or by hand:

```sh
curl http://127.0.0.1:8632/eSCL/ScannerStatus
curl http://127.0.0.1:8632/eSCL/ScannerCapabilities
# Swap Grayscale8 for RGB24 for a colour scan:
LOC=$(curl -si -X POST -H 'Content-Type: text/xml' \
  --data '<scan:ScanSettings xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03"><scan:InputSource>Feeder</scan:InputSource><scan:XResolution>200</scan:XResolution><scan:ColorMode>Grayscale8</scan:ColorMode></scan:ScanSettings>' \
  http://127.0.0.1:8632/eSCL/ScanJobs | awk '/^Location:/{print $2}' | tr -d '\r')
curl -o page.jpg "$LOC/NextDocument"
```

## Troubleshooting

- `ScannerStatus` says `Stopped`, jobs get `503`: scanner unplugged, off, or in LAN mode. The probe
  re-checks every 20 s, no restart needed.
- `OPENDS=1` in `scan-engine.log`: scanner busy or showing a dialog — clear the panel or power-cycle.
  `ENABLEDS=3`: still finishing a pass. `ENABLEDS=1`: no device, or empty ADF (the driver refuses a
  session with no paper).
- Not listed in Image Capture: `launchctl print gui/$(id -u)/drs150-bridge`, `dns-sd -B _uscan._tcp`.
- Feeder runs but the client gets no image: engine and driver loaded two copies of
  `libdsmshim2.dylib`, so `shim_ready` never flips (`&shim_ready=` in `shim.log` vs `ready_flag=` in
  `scan-engine.log`). Delete `~/.local/share/drs150-bridge/driver/` to force a re-patch.
- `FATAL: shim not loaded`: run `bin/escl-server` from the package, not a bare `drs150scan`.

## Limits

- ADF only (the platen is a stub), Grayscale8 or RGB24.
- One ADF pass per job: up to 100 pages, one per `NextDocument`, then `404`. Reload paper and start a
  new scan; cancelling early needs `MSG_STOPFEEDER` (see `scanjob.m`).
- CaptureOnTouch must stay installed (not running) — it is used as a shared library.

## Legal

Not affiliated with Canon. Uses Canon's own driver and CaptureOnTouch framework already on your
machine; nothing is redistributed. Use at your own risk.
