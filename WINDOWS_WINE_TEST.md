# Windows CLAP Real-Conditions Test Environment (Wine64)

This guide sets up a **dedicated wine64 (WoW64) prefix** that approximates a real
64-bit Windows DAW host for validating the Zoom ZFX Windows CLAP build:

```
REAPER x64 (Windows PE)
   └─ loads C:\Program Files\Common Files\CLAP\<Plugin>.clap   (64-bit PE DLL)
         ├─ CreateFileMappingA / MapViewOfFile   (Local\ZfxBridge_*)
         ├─ WaitOnAddress / WakeByAddressSingle
         ├─ Job Object (KILL_ON_JOB_CLOSE)
         └─ CreateProcessA → %TEMP%\ZoomZFX\zfx-worker32.exe   (32-bit PE)
                   └─ in-memory Zoom DSP DLL + native Win32 TEB (FS)
```

Wine WoW64 is required: the host plugin is **64-bit**, the worker is **32-bit**.

> The legacy asset prefix `wine_prefix/` (ZOOM ZFX installer) is separate.
> The CLAP test prefix is `wine_clap/` and is gitignored.

---

## 1. One-shot setup

```bash
# From repo root, with Wine on PATH (nix develop provides wineWow64Packages.stable)
nix develop --command bash -lc './tools/wine_clap_env.sh all'
```

What `all` does:

1. Creates `wine_clap/` as **win64 / Windows 10**
2. Installs **vcrun2022** + **corefonts** (winetricks)
3. Drops MinGW runtimes into `system32` / `syswow64` (worker needs i686 `libmcfgthread-2.dll`)
4. Creates `C:\Program Files\Common Files\CLAP`
5. Syncs `clap_dist_windows/standalone/*.clap` into that path
6. Silently installs REAPER x64 if `~/Downloads/reaper*_x64-install.exe` exists
7. Registers WineASIO when available in the Nix store

Individual steps:

```bash
./tools/wine_clap_env.sh setup
./tools/wine_clap_env.sh install-claps
./tools/wine_clap_env.sh install-reaper          # needs installer on disk
./tools/wine_clap_env.sh install-wineasio        # optional JACK path
./tools/wine_clap_env.sh status
```

Environment overrides:

| Variable | Default | Purpose |
| :--- | :--- | :--- |
| `ZFX_WINE_PREFIX` | `$ROOT/wine_clap` | Prefix location |
| `ZFX_CLAP_SRC` | `$ROOT/clap_dist_windows/standalone` | Plugin source dir |
| `ZFX_REAPER_INSTALLER` | auto-detect `~/Downloads/reaper*x64*` | REAPER setup exe |
| `ZFX_WINEDEBUG` | `-all` | Wine logging channels (use `+tid,+seh,+loaddll` when debugging IPC) |

---

## 2. Build Windows plugins (if needed)

```bash
# 32-bit worker (embedded into each .clap at link time)
nix develop .#win32 --command cargo build --release \
  --target i686-pc-windows-gnu \
  --manifest-path zfx-worker32/Cargo.toml

# All 64-bit CLAP hosts
nix develop .#win64 --command python3 tools/build_all_plugins.py \
  --os windows \
  --target-triple x86_64-pc-windows-gnu

# Sync into the Wine prefix
./tools/wine_clap_env.sh install-claps
```

---

## 3. Real-conditions host test (REAPER)

```bash
./tools/wine_clap_env.sh reaper
```

In REAPER (Windows UI under Wine):

1. **Options → Preferences → Plug-ins → CLAP**  
   Confirm scan path includes `C:\Program Files\Common Files\CLAP`  
   (also mapped: `R:\clap_dist_windows\standalone` → repo via dosdevices)
2. **Clear cache / Re-scan**
3. Insert a track → **Add FX** → filter `ZFX` or a known name (`Cry`, `Tangerine`, …)
4. Verify:
   - GUI opens (egui / Win32 HWND embedding via OpenGL)
   - Audio processes without dropouts
   - Closing the FX kills `zfx-worker32.exe` (Job Object)
   - Re-opening respawns a fresh worker

### Audio backends (pick one)

| Backend | Latency | Notes |
| :--- | :--- | :--- |
| **Wine pulse** (default) | Higher | Zero setup; good for load/GUI smoke |
| **WineASIO → JACK / PipeWire-JACK** | Low | `./tools/wine_clap_env.sh install-wineasio` then select ASIO → WineASIO in REAPER |

WineASIO on Nix/Wine 11 needs three things (handled by `install-wineasio`):

1. `regsvr32` the **unix** `wineasio64.dll.so` (not the PE stub)
2. Stage `wineasio.dll.so` (alias without `64`) on `WINEDLLPATH` — Wine’s builtin loader searches that exact name
3. Point `InprocServer32` at the absolute `.so` path so REAPER’s CoCreateInstance succeeds

`./tools/wine_clap_env.sh reaper` auto-wraps with `pw-jack` (WineASIO dlopens `libjack.so.0`).

```bash
nix develop --command ./tools/wine_clap_env.sh install-wineasio
nix develop --command ./tools/wine_clap_env.sh status
nix develop --command ./tools/wine_clap_env.sh reaper
# In REAPER: Audio system → ASIO → WineASIO → enable inputs/outputs
```

If ASIO appears but “failed to load” / empty I/O: re-run `install-wineasio`, then launch only via `reaper` (so `pw-jack` + `WINEDLLPATH` apply).

### Audio glitches / `live_block=1024` / `[zfx ipc] misses≈hits`

Native wait budget is ~10% of the device block (~2.1 ms at 1024/48 kHz). Under Wine, WoW64 worker wake + `WaitOnAddress` often exceeds that, so every callback **misses**, PDC sticks at one full block, and output sounds crunchy/glitchy.

Windows builds auto-detect Wine and:

- spin 800 µs before sleeping (vs 30 µs on Linux)
- raise wait-fill asymptote to **0.65** under Wine (override with `ZFX_WAIT_FILL_L=0.8`)
- spawn `zfx-worker32.exe` at `HIGH_PRIORITY_CLASS`

Rebuild Windows plugins after pulling these changes, then:

```bash
nix develop .#win64 --command python3 tools/build_all_plugins.py \
  --os windows --target-triple x86_64-pc-windows-gnu --plugin Cry
./tools/wine_clap_env.sh install-claps
nix develop --command ./tools/wine_clap_env.sh reaper
```

Still expect worse RT than native Linux/Windows. Prefer **oversampling = 1×** and a single plugin while validating under Wine. Healthy logs look like rising `hits` and `mean_wait_us` well below the block period (not pinned to ~2140 µs with `hit=0`).

---

## 4. Automated / headless smoke

### clap-validator (Windows PE) under Wine

Cross-build once:

```bash
nix develop .#win64 --command cargo build --release \
  --target x86_64-pc-windows-gnu \
  --manifest-path clap-validator/Cargo.toml
```

Then:

```bash
./tools/wine_clap_env.sh validate Cry
./tools/wine_clap_env.sh smoke Tangerine
```

`--in-process` exercises the same CreateProcess / shared-memory / WaitOnAddress path
the DAW uses, without needing a GUI session.

### Manual process inspection

While a plugin is loaded:

```bash
WINEPREFIX=$PWD/wine_clap winedbg --command "info proc"
# Expect: reaper.exe (64) + zfx-worker32.exe (32)
```

Worker binary on disk (extracted by the host plugin):

```text
C:\windows\temp\ZoomZFX\zfx-worker32.exe
# or %TEMP%\ZoomZFX\ under the Wine user profile
```

---

## 5. What “real conditions” this exercises

| Windows mechanism | Why it matters for ZFX |
| :--- | :--- |
| 64-bit CLAP DLL load in a real host | PE entry points, OpenGL GUI, CLAP factory |
| `CreateProcess` of 32-bit child | WoW64 process creation, cmdline map name |
| `CreateFileMappingA` (`Local\…`) | Cross-bitness shared memory |
| `WaitOnAddress` / `WakeByAddressSingle` | Audio-thread IPC (not Linux futex) |
| Job Object `KILL_ON_JOB_CLOSE` | Worker lifetime tied to host |
| Native FS TEB in worker | No custom LDT; true Windows TLS |
| `%TEMP%` write of embedded worker | Payload extraction / update path |
| MinGW i686 runtimes in `SysWOW64` | `libmcfgthread` for the worker CRT |

This is still Wine, not bare metal Windows. Treat pass results as strong confidence;
confirm on a native Windows box before release.

---

## 6. Troubleshooting

| Symptom | Likely cause | Fix |
| :--- | :--- | :--- |
| Plugin missing in REAPER | Not scanned / wrong arch | `install-claps`, clear CLAP cache, confirm `.clap` is PE32+ |
| Instant crash on insert | Missing MinGW DLL for worker | `./tools/wine_clap_env.sh setup` (syswow64 runtimes) |
| Hang on activate | `WaitOnAddress` / wineserver stall | `WINEDEBUG=+tid,+seh,+loaddll ./tools/wine_clap_env.sh reaper` |
| GUI black / no UI | OpenGL in Wine | Try `WINE_D3D_CONFIG=renderer=gl` or update Wine; avoid headless |
| No audio | Pulse/JACK routing | Prefer WineASIO + `pw-jack`, or check `winecfg` Audio |
| Worker lingers after close | Job Object unsupported edge case | Check with `winedbg`; file Wine bug if reproducible |

Debug one plugin with maximum signal:

```bash
ZFX_WINEDEBUG=+tid,+seh,+loaddll,+relay \
  ./tools/wine_clap_env.sh reaper 2>&1 | tee /tmp/zfx-wine.log
```

(Relay logs are huge — use only for short repros.)

---

## 7. Prefix layout (reference)

```text
wine_clap/
  zfx-env.sh                          # sourceable WINEPREFIX exports
  dosdevices/r: → <repo>              # rebuilds visible as R:\
  drive_c/
    Program Files/
      Common Files/CLAP/*.clap        # standard Windows CLAP location
      REAPER (x64)/reaper.exe
    windows/
      system32/libmcfgthread-2.dll    # x64 MinGW (if needed)
      syswow64/libmcfgthread-2.dll    # i686 MinGW for zfx-worker32.exe
      syswow64/libwinpthread-1.dll
```
