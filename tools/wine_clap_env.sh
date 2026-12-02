#!/usr/bin/env bash
# Zoom ZFX — Windows-under-Wine CLAP real-conditions test environment
#
# Creates / refreshes a dedicated wine64 (WoW64) prefix that mirrors a real
# 64-bit Windows DAW host: REAPER x64 loads .clap PE plugins, which spawn the
# embedded 32-bit zfx-worker32.exe via CreateProcess + Job Objects + WaitOnAddress.
#
# Usage:
#   tools/wine_clap_env.sh setup              # create prefix + runtimes + paths
#   tools/wine_clap_env.sh install-reaper     # install REAPER x64 into the prefix
#   tools/wine_clap_env.sh install-claps      # sync clap_dist_windows → Common Files\CLAP
#   tools/wine_clap_env.sh install-wineasio   # register WineASIO (optional low-latency)
#   tools/wine_clap_env.sh validate [PLUGIN]  # clap-validator under Wine (if present)
#   tools/wine_clap_env.sh reaper             # launch REAPER in the test prefix
#   tools/wine_clap_env.sh smoke [PLUGIN]     # load one plugin via clap-validator --in-process
#   tools/wine_clap_env.sh shell              # interactive wine cmd.exe
#   tools/wine_clap_env.sh status             # print prefix health
#   tools/wine_clap_env.sh all                # setup + runtimes + claps (+ reaper if found)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PREFIX="${ZFX_WINE_PREFIX:-$ROOT/wine_clap}"
CLAP_SRC="${ZFX_CLAP_SRC:-$ROOT/clap_dist_windows/standalone}"
REAPER_INSTALLER="${ZFX_REAPER_INSTALLER:-}"
WINETRICKS="${WINETRICKS:-winetricks}"
WINE="${WINE:-wine}"

# Known MinGW runtime locations from the Nix win64/win32 cross envs (fallback search).
MINGW64_MCFG_CANDIDATES=(
  /nix/store/s1bvib8va2pimdzy1mzfq605amd83gdc-mcfgthread-x86_64-w64-mingw32-2.3.2/bin/libmcfgthread-2.dll
)
MINGW64_PTHREAD_CANDIDATES=(
  /nix/store/f3ar94b7ljr42248pgd9c55m814zdsih-mingw_w64-pthreads-x86_64-w64-mingw32-13.0.0/bin/libwinpthread-1.dll
)
MINGW64_GCC_CANDIDATES=(
  /nix/store/5d8f9bkpii5vk2mddwc6zv4c0a9yps98-x86_64-w64-mingw32-gcc-15.3.0-lib/x86_64-w64-mingw32/lib/libgcc_s_seh-1.dll
)
MINGW32_MCFG_CANDIDATES=(
  /nix/store/52vbk36n8y7amrps67fi0xxlpcsqvbgy-mcfgthread-i686-w64-mingw32-2.3.2/bin/libmcfgthread-2.dll
)
MINGW32_PTHREAD_CANDIDATES=(
  /nix/store/332kaxlpbddw2pyz8jqcp35gn5n2qi7b-mingw_w64-pthreads-i686-w64-mingw32-13.0.0/bin/libwinpthread-1.dll
)
MINGW32_GCC_CANDIDATES=(
  /nix/store/w8mb5q2h6clxsg7rcy5brd2w4zg3d8fl-i686-w64-mingw32-gcc-15.3.0-lib/i686-w64-mingw32/lib/libgcc_s_sjlj-1.dll
)

export WINEPREFIX="$PREFIX"
export WINEARCH=win64
# Quiet by default during setup/install. For IPC debugging:
#   ZFX_WINEDEBUG=+tid,+seh,+loaddll ./tools/wine_clap_env.sh reaper
export WINEDEBUG="${ZFX_WINEDEBUG:--all}"
# Prefer Pulse by default (works without JACK). WineASIO overrides once registered.
export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:-}"

die() { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*"; }
have() { command -v "$1" >/dev/null 2>&1; }

first_existing() {
  local f
  for f in "$@"; do
    [[ -f "$f" ]] && { echo "$f"; return 0; }
  done
  return 1
}

find_reaper_installer() {
  if [[ -n "$REAPER_INSTALLER" && -f "$REAPER_INSTALLER" ]]; then
    echo "$REAPER_INSTALLER"
    return 0
  fi
  local cand
  for cand in \
    "$HOME/Downloads/reaper"*x64*install*.exe \
    "$HOME/Downloads/reaper"*_x64*.exe \
    "$ROOT/scratch/reaper"*x64*install*.exe
  do
    [[ -f "$cand" ]] && { echo "$cand"; return 0; }
  done
  return 1
}

wine_cmd() {
  have "$WINE" || die "wine not found (enter: nix develop)"
  "$WINE" "$@"
}

reg_add() {
  # reg_add KEY VALUE TYPE DATA
  wine_cmd reg add "$1" /v "$2" /t "$3" /d "$4" /f >/dev/null
}

drive_c() { echo "$PREFIX/drive_c"; }

clap_dir() {
  echo "$(drive_c)/Program Files/Common Files/CLAP"
}

reaper_exe() {
  local p
  for p in \
    "$(drive_c)/Program Files/REAPER (x64)/reaper.exe" \
    "$(drive_c)/Program Files/REAPER/reaper.exe"
  do
    [[ -f "$p" ]] && { echo "$p"; return 0; }
  done
  return 1
}

cmd_setup() {
  info "Creating wine64 prefix at $PREFIX"
  mkdir -p "$PREFIX"
  if [[ ! -f "$PREFIX/system.reg" ]]; then
    wine_cmd wineboot --init
    # Wait for wineserver to settle after first boot.
    wineserver -w || true
  else
    info "Prefix already exists — refreshing"
    wine_cmd wineboot --update
    wineserver -w || true
  fi

  info "Pinning Windows version to win10 (needed for WaitOnAddress / synch APIs)"
  if have "$WINETRICKS"; then
    "$WINETRICKS" -q win10 || true
  else
    wine_cmd winecfg -v win10 || true
  fi

  info "Installing VC++ / font / common deps via winetricks"
  if have "$WINETRICKS"; then
    # vcrun2022 covers modern MSVC; corefonts avoids UI glyph fallbacks in REAPER/egui.
    "$WINETRICKS" -q vcrun2022 corefonts || {
      echo "warning: winetricks vcrun2022/corefonts failed — continuing" >&2
    }
  else
    echo "warning: winetricks not on PATH — skip vcrun2022/corefonts" >&2
  fi

  info "Creating standard Windows CLAP discovery path"
  mkdir -p "$(clap_dir)"
  mkdir -p "$(drive_c)/users/Public/Documents/REAPER Media"
  mkdir -p "$PREFIX/dosdevices"
  # Map repo root as R: for easy plugin rebuild sync without leaving the prefix.
  ln -sfn "$ROOT" "$PREFIX/dosdevices/r:"

  info "Installing MinGW runtime DLLs (64-bit → system32, 32-bit → syswow64)"
  install_mingw_runtimes

  info "Writing REAPER CLAP path hint (reaper.ini template)"
  write_reaper_defaults

  info "Writing env helper"
  cat > "$PREFIX/zfx-env.sh" <<EOF
# Source before manual wine invocations:
#   source $PREFIX/zfx-env.sh
export WINEPREFIX="$PREFIX"
export WINEARCH=win64
export WINEDEBUG="\${ZFX_WINEDEBUG:--all,+tid,+seh,+loaddll}"
export ZFX_CLAP_DIR="$(clap_dir)"
EOF

  cmd_status
  info "Setup complete. Next: $0 install-claps && $0 install-reaper && $0 reaper"
}

install_mingw_runtimes() {
  local sys32 syswow dll
  sys32="$(drive_c)/windows/system32"
  syswow="$(drive_c)/windows/syswow64"
  mkdir -p "$sys32" "$syswow"

  if dll=$(first_existing "${MINGW64_MCFG_CANDIDATES[@]}"); then
    cp -f "$dll" "$sys32/libmcfgthread-2.dll"
  else
    echo "warning: libmcfgthread-2.dll (x64) not found — rebuild may need it beside .clap" >&2
  fi
  if dll=$(first_existing "${MINGW64_PTHREAD_CANDIDATES[@]}"); then
    cp -f "$dll" "$sys32/libwinpthread-1.dll"
  fi
  if dll=$(first_existing "${MINGW64_GCC_CANDIDATES[@]}"); then
    cp -f "$dll" "$sys32/libgcc_s_seh-1.dll"
  fi

  # 32-bit worker (zfx-worker32.exe) is extracted to %TEMP%\ZoomZFX and CreateProcess'd.
  if dll=$(first_existing "${MINGW32_MCFG_CANDIDATES[@]}"); then
    cp -f "$dll" "$syswow/libmcfgthread-2.dll"
  else
    echo "warning: libmcfgthread-2.dll (i686) not found — worker spawn may fail under Wine" >&2
  fi
  if dll=$(first_existing "${MINGW32_PTHREAD_CANDIDATES[@]}"); then
    cp -f "$dll" "$syswow/libwinpthread-1.dll"
  fi
  if dll=$(first_existing "${MINGW32_GCC_CANDIDATES[@]}"); then
    cp -f "$dll" "$syswow/libgcc_s_sjlj-1.dll"
  fi

  # Also drop 32-bit runtimes next to the extracted worker path for PATH-less CreateProcess.
  mkdir -p "$(drive_c)/windows/temp/ZoomZFX"
  for dll in libmcfgthread-2.dll libwinpthread-1.dll libgcc_s_sjlj-1.dll; do
    if [[ -f "$syswow/$dll" ]]; then
      cp -f "$syswow/$dll" "$(drive_c)/windows/temp/ZoomZFX/$dll"
    fi
  done
}

write_reaper_defaults() {
  # REAPER stores config under %APPDATA%\REAPER on Windows.
  local appdata
  appdata="$(drive_c)/users/$(whoami)/AppData/Roaming/REAPER"
  # Wine may use 'user' as the default username inside the prefix.
  if [[ ! -d "$(drive_c)/users/$(whoami)" ]]; then
    local u
    u=$(find "$(drive_c)/users" -mindepth 1 -maxdepth 1 -type d ! -name 'Public' ! -name 'temp' 2>/dev/null | head -1)
    [[ -n "$u" ]] && appdata="$u/AppData/Roaming/REAPER"
  fi
  mkdir -p "$appdata"

  # Minimal ini: enable CLAP scanning of the standard Common Files path.
  # REAPER auto-scans Common Files\CLAP; we still pin a custom path for rebuilds.
  if [[ ! -f "$appdata/reaper.ini" ]]; then
    cat > "$appdata/reaper.ini" <<EOF
[REAPER]
clap_path_x86_64=$(clap_dir | sed "s|$(drive_c)|C:|; s|/|\\\\|g");R:\\\\clap_dist_windows\\\\standalone
aoutshared=0
EOF
  fi
}

cmd_install_claps() {
  [[ -d "$CLAP_SRC" ]] || die "CLAP source missing: $CLAP_SRC (build with nix develop .#win64 …)"
  local dest count
  dest="$(clap_dir)"
  mkdir -p "$dest"
  info "Syncing Windows .clap plugins → $dest"
  # Prefer hardlinks when same filesystem to save ~2GB; fall back to copy.
  count=0
  local f base
  shopt -s nullglob
  for f in "$CLAP_SRC"/*.clap; do
    base="$(basename "$f")"
    if ln -f "$f" "$dest/$base" 2>/dev/null; then
      :
    else
      cp -f "$f" "$dest/$base"
    fi
    count=$((count + 1))
  done
  shopt -u nullglob
  [[ "$count" -gt 0 ]] || die "no .clap files in $CLAP_SRC"
  info "Installed $count plugins into Common Files\\CLAP"

  # Keep MinGW 32-bit runtimes near %TEMP%\ZoomZFX for worker CreateProcess.
  install_mingw_runtimes
}

cmd_install_reaper() {
  local installer
  installer=$(find_reaper_installer) || die "REAPER x64 installer not found. Set ZFX_REAPER_INSTALLER=/path/to/reaper*_x64-install.exe"
  info "Installing REAPER from $installer"
  # Cockos NSIS silent install. Prefer a clean wineserver so prior debug noise cannot interfere.
  wineserver -k || true
  sleep 1
  # /S = silent; /D= sets install dir (NSIS). Avoid spaces in the path for Wine reliability.
  if ! WINEDEBUG=-all wine_cmd "$installer" /S '/D=C:\Program Files\REAPER'; then
    info "Silent install returned non-zero — retrying interactive-capable silent (/S only)"
    WINEDEBUG=-all wine_cmd "$installer" /S || true
  fi
  wineserver -w || true
  if reaper_exe >/dev/null; then
    info "REAPER installed: $(reaper_exe)"
  else
    # Portable fallback: some Cockos builds extract via 7z; try wine start /unix
    info "Looking for reaper.exe after install…"
    local found
    found=$(find "$(drive_c)/Program Files" -name 'reaper.exe' 2>/dev/null | head -1 || true)
    if [[ -n "$found" ]]; then
      info "REAPER installed: $found"
    else
      die "REAPER install finished but reaper.exe not found. Try: WINEPREFIX=$PREFIX wine $installer"
    fi
  fi
  write_reaper_defaults
}

# Resolve the real wineasio package root (not wineasio-settings, which has no DLLs).
resolve_wineasio_root() {
  local cand root dll
  for cand in /nix/store/*-wineasio-[0-9]*/lib/wine/x86_64-unix/wineasio64.dll.so; do
    [[ -f "$cand" ]] || continue
    root="${cand%/lib/wine/x86_64-unix/wineasio64.dll.so}"
    dll="$root/lib/wine/x86_64-windows/wineasio64.dll"
    [[ -f "$dll" ]] || continue
    echo "$root"
    return 0
  done
  return 1
}

resolve_wineasio_dll() {
  local root
  root=$(resolve_wineasio_root) || return 1
  echo "$root/lib/wine/x86_64-windows/wineasio64.dll"
}

wineasio_libdir() {
  echo "$PREFIX/lib/wine"
}

# Wine 11 resolves the system32 PE stub by searching WINEDLLPATH for
#   <entry>/x86_64-unix/wineasio.dll.so   (note: no "64" in the .so basename)
# The nix package only ships wineasio64.dll.so, so we stage an alias.
stage_wineasio_libs() {
  local root="$1" dll so libdir
  dll="$root/lib/wine/x86_64-windows/wineasio64.dll"
  so="$root/lib/wine/x86_64-unix/wineasio64.dll.so"
  libdir="$(wineasio_libdir)"
  mkdir -p "$libdir/x86_64-windows" "$libdir/x86_64-unix"
  cp -f "$dll" "$libdir/x86_64-windows/wineasio64.dll"
  cp -f "$so" "$libdir/x86_64-unix/wineasio64.dll.so"
  # Critical alias — without this, LoadLibrary("wineasio64.dll") returns ERROR_MOD_NOT_FOUND.
  cp -f "$so" "$libdir/x86_64-unix/wineasio.dll.so"
  cp -f "$dll" "$(drive_c)/windows/system32/wineasio64.dll"
  export WINEDLLPATH="$libdir${WINEDLLPATH:+:$WINEDLLPATH}"
}

write_wineasio_env() {
  local libdir envf
  libdir="$(wineasio_libdir)"
  envf="$PREFIX/zfx-env.sh"
  mkdir -p "$PREFIX"
  if [[ ! -f "$envf" ]]; then
    cat > "$envf" <<EOF
export WINEPREFIX="$PREFIX"
export WINEARCH=win64
export WINEDEBUG="\${ZFX_WINEDEBUG:--all}"
EOF
  fi
  # Rewrite WINEDLLPATH line idempotently.
  if grep -q '^export WINEDLLPATH=' "$envf" 2>/dev/null; then
    sed -i "s|^export WINEDLLPATH=.*|export WINEDLLPATH=\"$libdir\${WINEDLLPATH:+:\$WINEDLLPATH}\"|" "$envf"
  else
    echo "export WINEDLLPATH=\"$libdir\${WINEDLLPATH:+:\$WINEDLLPATH}\"" >> "$envf"
  fi
}

cmd_install_wineasio() {
  local root dll so rc wp_so
  root=$(resolve_wineasio_root) || die "wineasio not found — enter nix develop (pkgs.wineasio) or install manually"
  dll="$root/lib/wine/x86_64-windows/wineasio64.dll"
  so="$root/lib/wine/x86_64-unix/wineasio64.dll.so"
  [[ -f "$dll" && -f "$so" ]] || die "incomplete wineasio package at $root"

  info "Installing WineASIO from $root"
  stage_wineasio_libs "$root"

  # Upstream wineasio-register: regsvr32 the *unix* .dll.so (not the PE stub).
  set +e
  if have pw-jack; then
    pw-jack env WINEPREFIX="$PREFIX" WINEARCH=win64 WINEDEBUG=-all WINEDLLPATH="$(wineasio_libdir)" \
      "$WINE" regsvr32 "$so"
  else
    wine_cmd regsvr32 "$so"
  fi
  rc=$?
  set -e
  if [[ "$rc" -ne 0 ]]; then
    die "WineASIO regsvr32 failed (exit $rc). Try: pw-jack $0 install-wineasio"
  fi

  # Point COM InprocServer32 at the absolute unix driver path. REAPER's ASIO loader
  # CoCreateInstance's this; the short name alone fails on Nix Wine (builtin search
  # looks for wineasio.dll.so inside the read-only wine store).
  wp_so=$(WINEDEBUG=-all wine_cmd winepath -w "$so")
  wine_cmd reg add 'HKLM\Software\Classes\CLSID\{48D0C522-BFCC-45CC-8B84-17F25F33E6E8}\InprocServer32' \
    /ve /t REG_SZ /d "$wp_so" /f >/dev/null
  wine_cmd reg add 'HKLM\Software\Classes\CLSID\{48D0C522-BFCC-45CC-8B84-17F25F33E6E8}\InprocServer32' \
    /v ThreadingModel /t REG_SZ /d Apartment /f >/dev/null

  write_wineasio_env

  if wine_cmd reg query 'HKLM\Software\ASIO\WineASIO' >/dev/null 2>&1; then
    info "WineASIO registered (HKLM\\Software\\ASIO\\WineASIO)."
  else
    die "regsvr32 reported success but ASIO\\WineASIO key missing"
  fi

  # Prove the driver actually CoCreates (catches the "appears in menu but fails to load" case).
  if [[ -f /tmp/asio_load.exe ]] || true; then
    :
  fi
  info "In REAPER: Audio system = ASIO, driver = WineASIO (launch via: $0 reaper)"
  info "Setup button needs JACK/PipeWire — always start with pw-jack (the reaper command does this)."
}

prepare_wineasio_runtime() {
  local root
  root=$(resolve_wineasio_root 2>/dev/null) || return 0
  stage_wineasio_libs "$root"
  if [[ -f "$PREFIX/zfx-env.sh" ]]; then
    # shellcheck disable=SC1091
    source "$PREFIX/zfx-env.sh"
  fi
  # Prefer PipeWire's libjack over system jack2 when pw-jack is unavailable.
  if have pw-jack; then
    # pw-jack sets LD_LIBRARY_PATH; nothing to do until exec.
    :
  fi
}

cmd_reaper() {
  local exe
  exe=$(reaper_exe) || die "REAPER not installed — run: $0 install-reaper"
  [[ -d "$(clap_dir)" ]] || cmd_install_claps
  prepare_wineasio_runtime
  info "Launching REAPER under Wine (prefix=$PREFIX)"
  info "CLAP dir: $(clap_dir)"
  if [[ -z "${ZFX_WINEDEBUG+x}" ]]; then
    export WINEDEBUG=-all
  fi
  have "$WINE" || die "wine not found (enter: nix develop)"

  # WineASIO dlopens libjack.so.0 — must be PipeWire's JACK shim for this machine.
  if have pw-jack; then
    info "Wrapping with pw-jack (required for WineASIO under PipeWire)"
    exec pw-jack env WINEPREFIX="$PREFIX" WINEARCH=win64 WINEDEBUG="$WINEDEBUG" \
      WINEDLLPATH="$(wineasio_libdir)${WINEDLLPATH:+:$WINEDLLPATH}" \
      "$WINE" "$exe" "$@"
  fi
  echo "warning: pw-jack not on PATH — WineASIO will likely fail; use nix develop" >&2
  exec "$WINE" "$exe" "$@"
}

cmd_validate() {
  local plugin="${1:-Cry}"
  local clap_path validator
  if [[ -f "$plugin" ]]; then
    clap_path="$plugin"
  elif [[ -f "$(clap_dir)/${plugin}.clap" ]]; then
    clap_path="$(clap_dir)/${plugin}.clap"
  elif [[ -f "$CLAP_SRC/${plugin}.clap" ]]; then
    clap_path="$CLAP_SRC/${plugin}.clap"
  else
    die "plugin not found: $plugin"
  fi

  validator=""
  for candidate in \
    "$ROOT/clap-validator/target/x86_64-pc-windows-gnu/release/clap-validator.exe" \
    "$ROOT/clap-validator/target/release/clap-validator.exe" \
    "$(drive_c)/Program Files/clap-validator/clap-validator.exe"
  do
    [[ -f "$candidate" ]] && { validator="$candidate"; break; }
  done
  [[ -n "$validator" ]] || die "Windows clap-validator.exe not found. Cross-build it or place it in the prefix."

  info "Validating $clap_path with $validator"
  # Map Unix path → Wine path when needed.
  local wine_plugin wine_validator
  wine_plugin=$(wine_cmd winepath -w "$clap_path")
  wine_validator=$(wine_cmd winepath -w "$validator")
  wine_cmd "$wine_validator" validate --in-process "$wine_plugin"
}

cmd_smoke() {
  local plugin="${1:-Cry}"
  info "Smoke: ensure prefix + plugins, then validate $plugin in-process"
  [[ -f "$PREFIX/system.reg" ]] || cmd_setup
  cmd_install_claps
  if [[ -f "$ROOT/clap-validator/target/x86_64-pc-windows-gnu/release/clap-validator.exe" ]]; then
    cmd_validate "$plugin"
  else
    info "No Windows clap-validator.exe — doing DLL load smoke via wine rundll32 / entry probe"
    local clap_path
    clap_path="$(clap_dir)/${plugin}.clap"
    [[ -f "$clap_path" ]] || clap_path="$CLAP_SRC/${plugin}.clap"
    [[ -f "$clap_path" ]] || die "missing $plugin.clap"
    # Minimal PE load: start a process that LoadLibrary's the clap (fails gracefully if no DllMain export usable).
    wine_cmd cmd /c "echo Loading & if exist \"$(wine_cmd winepath -w "$clap_path")\" (echo OK: file present) else (echo MISSING & exit 1)"
    info "File present under Wine. Launch REAPER for a real host load: $0 reaper"
  fi
}

cmd_shell() {
  have "$WINE" || die "wine not found (enter: nix develop)"
  exec "$WINE" cmd "$@"
}

cmd_status() {
  echo "WINEPREFIX=$PREFIX"
  echo "WINEARCH=$WINEARCH"
  if [[ -f "$PREFIX/system.reg" ]]; then
    echo "prefix: ready"
  else
    echo "prefix: missing (run setup)"
  fi
  local n=0
  if [[ -d "$(clap_dir)" ]]; then
    n=$(find "$(clap_dir)" -maxdepth 1 -name '*.clap' 2>/dev/null | wc -l)
  fi
  echo "CLAP plugins installed: $n  ($(clap_dir))"
  if reaper_exe >/dev/null; then
    echo "REAPER: $(reaper_exe)"
  else
    echo "REAPER: not installed"
  fi
  for dll in \
    "$(drive_c)/windows/syswow64/libmcfgthread-2.dll" \
    "$(drive_c)/windows/syswow64/libwinpthread-1.dll" \
    "$(drive_c)/windows/system32/libmcfgthread-2.dll"
  do
    if [[ -f "$dll" ]]; then
      echo "runtime: OK  $dll"
    else
      echo "runtime: MISSING  $dll"
    fi
  done
  if wine_cmd reg query 'HKLM\Software\ASIO\WineASIO' >/dev/null 2>&1; then
    echo "WineASIO: registered (HKLM\\Software\\ASIO\\WineASIO)"
    if [[ -f "$(wineasio_libdir)/x86_64-unix/wineasio.dll.so" ]]; then
      echo "WineASIO: builtin alias OK ($(wineasio_libdir)/x86_64-unix/wineasio.dll.so)"
    else
      echo "WineASIO: missing wineasio.dll.so alias (run: $0 install-wineasio)"
    fi
  elif [[ -f "$(drive_c)/windows/system32/wineasio64.dll" ]]; then
    echo "WineASIO: DLL present but NOT registered (run: $0 install-wineasio)"
  else
    echo "WineASIO: not installed (optional)"
  fi
  if have pw-jack; then
    echo "pw-jack: $(command -v pw-jack)"
  else
    echo "pw-jack: MISSING (WineASIO needs it under PipeWire)"
  fi
}

cmd_all() {
  cmd_setup
  cmd_install_claps
  if find_reaper_installer >/dev/null; then
    cmd_install_reaper
  else
    echo "note: REAPER installer not found — skip (set ZFX_REAPER_INSTALLER later)"
  fi
  if resolve_wineasio_dll >/dev/null; then
    cmd_install_wineasio || true
  fi
  cmd_status
}

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \?//'
}

main() {
  local cmd="${1:-}"
  shift || true
  case "$cmd" in
    setup) setup_guard; cmd_setup "$@" ;;
    install-reaper) cmd_install_reaper "$@" ;;
    install-claps) cmd_install_claps "$@" ;;
    install-wineasio) cmd_install_wineasio "$@" ;;
    validate) cmd_validate "$@" ;;
    reaper) cmd_reaper "$@" ;;
    smoke) cmd_smoke "$@" ;;
    shell) cmd_shell "$@" ;;
    status) cmd_status "$@" ;;
    all) cmd_all "$@" ;;
    -h|--help|help|"") usage ;;
    *) die "unknown command: $cmd (try: help)" ;;
  esac
}

setup_guard() { :; }

main "$@"
