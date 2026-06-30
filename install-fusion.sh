#!/usr/bin/env bash
#
# Autodesk Fusion 360 on Bazzite (immutable) via Distrobox — UNIFIED wrapper
# Tailored for AMD Radeon RX 9070 XT (RDNA 4) + Wayland.
#
#   ./install-fusion.sh                  # Arch backend (default)
#   ./install-fusion.sh --distro arch    # explicit Arch
#   ./install-fusion.sh --distro ubuntu  # Ubuntu backend
#   ./install-fusion.sh --clean          # remove the ACTIVE install (container,
#                                        #   shared prefix, prebuilt wine, shortcuts)
#
# This is a THIN WRAPPER around cryinkfly's upstream installer. It only does the
# things the upstream installer cannot do for itself on an immutable host:
#   1. Creates a mutable Distrobox container (Bazzite's root is read-only, so all
#      package installs must happen inside it).
#   2. Pre-installs the Vulkan/32-bit/libunwind/gettext userspace the upstream
#      installer assumes is present on a full desktop but is absent in a minimal
#      container image — the ONLY distro-specific code in this script.
#   3. Runs a vulkaninfo sanity check so a too-old Mesa fails loudly instead of
#      silently dropping Fusion to software rendering.
#   4. Hands the ENTIRE Fusion install to the upstream Setup Wizard with
#      --install-fix --default (prebuilt, self-contained "fusion-wine-build"
#      runtime — no pkexec, no system Wine, identical on BOTH distros, which is
#      why a single wrapper works).
#   5. Restores the build's ORIGINAL Qt6WebEngineCore.dll (the upstream installer
#      swaps in a stale patched copy that crashes current builds — see README.md Troubleshooting).
#   6. Applies the canvas + login fixes and drops a HOST .desktop launcher +
#      adskidmgr login handler.
#
# SINGLE-ACTIVE MODEL: cryinkfly --default always installs into ~/.autodesk_fusion,
# and the adskidmgr: login handler is a single host-wide mime default. So only ONE
# install is "live" at a time. Each distro gets its own container so installs don't
# physically clobber each other, but the shared prefix + host launcher + login
# handler are owned by whichever distro you installed LAST. Re-running with the
# other --distro switches ownership.
#
# Upstream project: https://codeberg.org/cryinkfly/Autodesk-Fusion-360-on-Linux
# Run from the HOST (not inside a container).
#
set -euo pipefail

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
DISTRO="arch"
ACTION="install"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --distro) DISTRO="${2:-}"; shift 2 ;;
    --distro=*) DISTRO="${1#*=}"; shift ;;
    --clean|clean) ACTION="clean"; shift ;;
    -h|--help)
      sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

case "$DISTRO" in
  arch)   IMAGE="archlinux:latest"; CONTAINER="fusion-arch" ;;
  ubuntu) IMAGE="ubuntu:25.10";     CONTAINER="fusion-ubuntu" ;;
  *) echo "unsupported --distro '$DISTRO' (use: arch | ubuntu)" >&2; exit 2 ;;
esac

# ---------------------------------------------------------------------------
# Config — shared, single-active (cryinkfly --default hard-codes these paths)
# ---------------------------------------------------------------------------
INSTALL_DIR="$HOME/.autodesk_fusion"
WINE_PFX="$INSTALL_DIR/wineprefixes/default"
LAUNCHER="$INSTALL_DIR/bin/autodesk_fusion_launcher.sh"
APPDIR="$HOME/.local/share/applications"
HOST_LAUNCH="$INSTALL_DIR/bin/fusion-host-launch.sh"   # our self-healing wrapper

INSTALLER_URL="https://codeberg.org/cryinkfly/Autodesk-Fusion-360-on-Linux/raw/branch/main/files/setup/autodesk_fusion_installer_x86-64.sh"
INSTALL_FLAGS="--install-fix --default"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
say()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\n\033[1;33m[!] %s\033[0m\n' "$*"; }
die()  { printf '\n\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }

command -v distrobox >/dev/null 2>&1 || die "distrobox not found on the host. On Bazzite it ships by default; try 'ujust update'."

# ===========================================================================
# CLEAN — remove the active install (container, prefix, prebuilt wine, shortcuts)
# ===========================================================================
if [[ "$ACTION" == "clean" ]]; then
  say "CLEAN: remove the '$CONTAINER' container, shared prefix $INSTALL_DIR, prebuilt wine, launcher, handler, icon."
  read -rp "This deletes the '$CONTAINER' container AND ~/.autodesk_fusion. Type 'yes': " a
  [[ "$a" == "yes" ]] || die "aborted."
  distrobox rm -f "$CONTAINER" >/dev/null 2>&1 || true
  rm -rf "$INSTALL_DIR" "$HOME/fusion-wine-build" "$HOME/autodesk_fusion_installer_x86-64.sh"
  rm -f "$APPDIR/Autodesk_Fusion.desktop" "$APPDIR/fusion-adskidmgr-handler.desktop" \
        "$HOME/.local/share/icons/fusion360.ico"
  # Sweep up the shortcuts the upstream installer leaks onto the host menu/Desktop.
  rm -rf "$APPDIR/wine/Programs/Autodesk" "$APPDIR/wine/Programs/7-Zip"
  rm -f "$HOME/Desktop/Autodesk Fusion.desktop" "$APPDIR/wine/Programs/Autodesk Fusion.desktop"
  # winemenubuilder ALSO registers XDG menu entries (via xdg-desktop-menu) outside
  # ~/.local/share/applications — the .menu/.directory pair the rm's above miss.
  # These are what leave stale Wine/7-Zip/Autodesk items in the app grid after clean.
  rm -f "$HOME/.config/menus/applications-merged/"wine-Programs-Autodesk-*.menu \
        "$HOME/.config/menus/applications-merged/"wine-Programs-7-Zip-*.menu
  rm -f "$HOME/.local/share/desktop-directories/"wine-Programs-Autodesk.directory \
        "$HOME/.local/share/desktop-directories/"wine-Programs-7-Zip.directory
  for ml in "$HOME/.config/mimeapps.list" "$APPDIR/mimeapps.list"; do
    [[ -f "$ml" ]] && sed -i '/adskidmgr/d' "$ml"
  done
  update-desktop-database "$APPDIR" 2>/dev/null || true
  (kbuildsycoca6 2>/dev/null || kbuildsycoca5 2>/dev/null) || true
  say "Clean done — container and install removed."
  exit 0
fi

# ===========================================================================
# STEP 1 — Create the Distrobox container
# ===========================================================================
say "Creating Distrobox container '$CONTAINER' ($IMAGE)…"
# --volume shares the Wayland socket so Wine renders natively under Wayland.
# /dev/dri (your AMD GPU) is shared by Distrobox automatically.
# --init lets the installer enable spacenavd (3D mouse) via systemctl.
if distrobox list | grep -q "\b${CONTAINER}\b"; then
  # Guard: refuse to reuse a container of this name built on a DIFFERENT image
  # (e.g. an old attempt), which would reinstall onto the wrong base.
  if ! distrobox list | grep "\b${CONTAINER}\b" | grep -qiE "$(echo "$IMAGE" | cut -d: -f1)"; then
    die "A container named '$CONTAINER' exists but is NOT the $DISTRO image.
      Remove it and re-run:  distrobox rm -f $CONTAINER"
  fi
  warn "Container '$CONTAINER' already exists ($DISTRO) — reusing it."
else
  # Ubuntu's minimal image lacks systemd; add it so the installer's systemctl
  # calls (spacenavd) don't error. Arch's base already ships systemd.
  EXTRA=()
  [[ "$DISTRO" == "ubuntu" ]] && EXTRA=(--additional-packages "systemd")
  distrobox create \
    --name "$CONTAINER" \
    --init \
    --image "$IMAGE" \
    --yes \
    --volume "/run/user/$(id -u)/wayland-0:/run/user/$(id -u)/wayland-0" \
    "${EXTRA[@]}"
fi

if [[ "$(distrobox list | grep "\b${CONTAINER}\b" | wc -l)" -gt 0 ]]; then
  OTHER=$([[ "$DISTRO" == "arch" ]] && echo fusion-ubuntu || echo fusion-arch)
  if distrobox list | grep -q "\b${OTHER}\b"; then
    warn "Note: the other backend ('$OTHER') is also present. The shared prefix
       ($INSTALL_DIR) and login handler are SINGLE-ACTIVE — this run hands them to '$DISTRO'."
  fi
fi

# Everything from here runs INSIDE the container via a single heredoc.
# DISTRO is passed as $3 so the quoted heredoc body can branch without the HOST
# shell expanding anything in it (see the heredoc-quoting note in CLAUDE.md).
# NOTE: wrapped in `if` so a non-zero exit from the in-container setup does NOT
# abort the host script under `set -e`. Otherwise a tripped `set -e` inside the
# heredoc skips STEP 4/5, leaving Fusion installed but with NO host launcher and
# NO adskidmgr handler — a broken sign-in (frozen window, no browser). Always
# reach the host-side launcher/handler/DLL-safety-net steps below.
if distrobox enter "$CONTAINER" -- bash -euo pipefail -s -- \
  "$INSTALLER_URL" "$INSTALL_FLAGS" "$DISTRO" <<'INNER'
# Quoted heredoc ('INNER') so the HOST shell performs NO expansion on this body —
# backticks/$()/$ in comments and regexes pass through verbatim and only the
# container's bash interprets them. The host-side values are positional args.
INSTALLER_URL="$1"
INSTALL_FLAGS="$2"
DISTRO="$3"
say()  { printf '\n\033[1;36m    -> %s\033[0m\n' "$*"; }
warn() { printf '\n\033[1;33m    [!] %s\033[0m\n' "$*"; }

# =========================================================================
# STEP 2 — Vulkan + runtime libs — the bit the upstream installer skips
# =========================================================================
# The --install-fix prebuilt "fusion-wine-build" runtime links against system
# libs (incl. 32-bit), and the upstream dependency step installs neither the
# 32-bit Vulkan stack nor libunwind/gettext/pciutils. libunwind is CRITICAL:
# the runtime's ntdll.so links libunwind.so.8 — without it EVERY wine command
# fails ("could not load ntdll.so: libunwind.so.8").
case "$DISTRO" in
  arch)
    say "Arch: enabling multilib + installing RADV (64/32-bit) + runtime libs…"
    # Current archlinux:latest ships NO [multilib] section, so a sed-uncomment
    # matches nothing → lib32-* become "target not found". Append it if absent.
    if ! grep -q '^\[multilib\]' /etc/pacman.conf; then
      printf '\n[multilib]\nInclude = /etc/pacman.d/mirrorlist\n' | sudo tee -a /etc/pacman.conf >/dev/null
    fi
    sudo pacman -Sy --noconfirm archlinux-keyring
    sudo pacman -Syu --noconfirm --needed
    sudo pacman -S --noconfirm --needed \
      mesa lib32-mesa \
      vulkan-radeon lib32-vulkan-radeon \
      vulkan-icd-loader lib32-vulkan-icd-loader \
      vulkan-tools mesa-utils \
      gettext pciutils libunwind mokutil \
      curl wget yad || \
      warn "Some packages failed — continuing, but the install may break."
    # libunwind on its own so a failed batch above can't silently drop it.
    pacman -Q libunwind >/dev/null 2>&1 || sudo pacman -S --noconfirm --needed libunwind || \
      warn "libunwind STILL not installed — wine will not run. Check multilib/keyring."
    ;;
  ubuntu)
    say "Ubuntu: adding i386 + installing RADV (64/32-bit) + runtime libs…"
    sudo dpkg --add-architecture i386
    sudo apt-get update -qq
    # Mirror the Arch set: GL (mesa) + RADV (vulkan drivers) + loader, 64/32-bit,
    # plus libunwind/gettext/pciutils. cryinkfly's own apt step adds the rest.
    # mokutil: upstream's Secure Boot check exit 1's if it's missing, and that
    # check runs BEFORE upstream installs its own deps — so we must pre-seed it.
    sudo apt-get install -y --no-install-recommends \
      libgl1-mesa-dri libgl1-mesa-dri:i386 \
      mesa-vulkan-drivers mesa-vulkan-drivers:i386 \
      libvulkan1 libvulkan1:i386 \
      vulkan-tools mesa-utils \
      libunwind8 libunwind8:i386 \
      gettext pciutils mokutil \
      curl wget ca-certificates || \
      warn "Some packages failed — continuing, but the install may break."
    ;;
esac

say "Vulkan device + Mesa version check (want your AMD card on Mesa >= 25.1):"
# RDNA 4 / Navi 48 (GFX1201) needs Mesa >= 25.1; older Mesa crashes RADV during
# Vulkan device creation for this GPU. Arch's rolling vulkan-radeon provides it.
# On Ubuntu this is the make-or-break check — if no AMD device appears here, the
# stock Mesa is too old and Fusion will fall back to software rendering.
if ! vulkaninfo 2>/dev/null | grep -iE "deviceName|driverInfo" | head -4; then
  warn "vulkaninfo reported no device — DXVK may fall back to software. Check /dev/dri is shared and Mesa is current enough for RDNA 4."
fi

# =========================================================================
# STEP 3 — Hand the whole install to the upstream Setup Wizard
# =========================================================================
say "Downloading and running the upstream Autodesk Fusion installer…"
cd "$HOME"
curl -L "$INSTALLER_URL" -o autodesk_fusion_installer_x86-64.sh
chmod +x autodesk_fusion_installer_x86-64.sh

# The installer's LAST hardcoded step (no flag to disable) is
# `run_wine_autodesk_fusion`, which sources the launcher and does
# `wine Fusion360.exe & wait` — so it BLOCKS until you close Fusion, spews
# `node ... EBADF` (Fusion's bundled node has no stderr under </dev/null), and runs
# BEFORE our DLL verify + adskidmgr-handler reclaim. We can't kill it afterwards
# (the call never returns while Fusion is open), so neuter the auto-launch IN the
# downloaded installer before running it — comment out the bare `run_wine_autodesk_fusion`
# CALL (the `()` in the function definition keeps it from matching) plus the
# contributors browser tab. Best-effort: if the line ever stops matching upstream,
# we warn and fall back to the old behavior (just close the Fusion window).
if grep -qE '^[[:space:]]*run_wine_autodesk_fusion[[:space:]]*$' autodesk_fusion_installer_x86-64.sh; then
  sed -i -E 's/^([[:space:]]*)run_wine_autodesk_fusion[[:space:]]*$/\1: # auto-launch disabled by install-fusion.sh/' autodesk_fusion_installer_x86-64.sh
  sed -i '\#xdg-open "https://cryinkfly.com/contributors/"#d' autodesk_fusion_installer_x86-64.sh
  say "Disabled the installer's auto-launch of Fusion (control returns to this script)."
else
  warn "Couldn't find the auto-launch line to disable — Fusion may launch and block the install. If so, just CLOSE the Fusion window and the install will finish (it relaunches later via our host launcher)."
fi

# </dev/null is CRITICAL: this block is fed to `bash -s` on stdin via <<'INNER'.
# The upstream installer also reads stdin, so without redirecting it would consume
# the rest of this heredoc and misparse everything below.
if ./autodesk_fusion_installer_x86-64.sh $INSTALL_FLAGS </dev/null; then
  say "Upstream install finished inside the container."
else
  warn "Upstream installer exited non-zero — check ~/.autodesk_fusion/logs/. Continuing."
fi

# -------------------------------------------------------------------------
# Restore the build's ORIGINAL Qt6WebEngineCore.dll (undo the stale upstream
# patch). The installer overwrites the ~154 MB original with a ~134/140 MB
# patched copy targeting an OLDER build; on current builds that mismatch crashes
# Chromium with 0x80000003 ~5 s after "Chromium Graphics". See README.md Troubleshooting.
# -------------------------------------------------------------------------
say "Restoring the original Qt6WebEngineCore.dll (undoing the stale upstream patch)…"
PROD_DIR="$(ls -d "$HOME/.autodesk_fusion/wineprefixes/default/drive_c/Program Files/Autodesk/webdeploy/production/"*/ 2>/dev/null | head -1)"
if [ -n "$PROD_DIR" ]; then
  PKG=""
  for f in "$HOME/.autodesk_fusion/wineprefixes/default/drive_c/Program Files/Autodesk/webdeploy/meta/streamer/"*/_payload/packages/*.tar.xz; do
    [ -e "$f" ] || continue
    if tar tf "$f" 2>/dev/null | grep -qi '^Qt6WebEngineCore\.dll$'; then PKG="$f"; break; fi
  done
  if [ -n "$PKG" ]; then
    tar xf "$PKG" -C "$PROD_DIR" Qt6WebEngineCore.dll \
      && say "Original Qt6WebEngineCore.dll restored ($(stat -c%s "${PROD_DIR}Qt6WebEngineCore.dll") bytes — want ~154537024, NOT ~140062216)."
  else
    warn "Couldn't find the original DLL in the streamer cache — if Fusion crashes ~5 s after 'Chromium Graphics', restore it manually (see README.md Troubleshooting)."
  fi
fi

# -------------------------------------------------------------------------
# Canvas + login fixes (confirmed-working set; see README Troubleshooting)
#   * 3D canvas driver left UNSET → Fusion auto-selects DXVK (DirectX) for AMD,
#     which is the correct choice. We used to force OpenGL (VirtualDeviceGLCore)
#     to dodge an old DX11 canvas hang, but that hang is resolved and the OpenGL
#     canvas has its own bug (textured faces don't render). Switch in-app via
#     Preferences > General > Graphics driver if you ever need to override.
#   * ANGLE 'gl' backend + GPU-workaround override for embedded browser frames
#   * bcp47langs disabled (login redirect fix) — set defensively on BOTH distros
#   * X11/XWayland wine driver (steadier than wine's Wayland driver)
#   * winemenubuilder off, so wine stops leaking duplicate menu shortcuts
#   * xdg-open -> host browser, so "Sign In" opens your real browser
# -------------------------------------------------------------------------
say "Applying canvas + login fixes…"
PFX="$HOME/.autodesk_fusion/wineprefixes/default"
WINE_FIX="$HOME/fusion-wine-build/bin/wine"; [ -x "$WINE_FIX" ] || WINE_FIX="$(command -v wine || echo wine)"
# Warm up wine first — the installer's last step kills the wineserver, so the very
# first reg add below would otherwise race a cold start and silently no-op.
WINEPREFIX="$PFX" "$WINE_FIX" wineboot -u </dev/null >/dev/null 2>&1 || true
WINEPREFIX="$PFX" "$WINE_FIX" reg add "HKCU\\Software\\Wine\\Drivers"       /v Graphics             /t REG_SZ /d x11 /f </dev/null 2>/dev/null || true
WINEPREFIX="$PFX" "$WINE_FIX" reg add "HKCU\\Software\\Wine\\DllOverrides"  /v winemenubuilder.exe  /t REG_SZ /d ""  /f </dev/null 2>/dev/null || true
WINEPREFIX="$PFX" "$WINE_FIX" reg add "HKCU\\Software\\Wine\\DllOverrides"  /v bcp47langs           /t REG_SZ /d ""  /f </dev/null 2>/dev/null || true
if command -v distrobox-host-exec >/dev/null 2>&1; then
  sudo tee /usr/local/bin/xdg-open >/dev/null <<'EOX'
#!/bin/sh
exec distrobox-host-exec xdg-open "$@"
EOX
  sudo chmod +x /usr/local/bin/xdg-open
fi
for d in "AppData/Roaming" "AppData/Local" "Application Data"; do
  od="$PFX/drive_c/users/$USER/$d/Autodesk/Neutron Platform/Options"
  mkdir -p "$od"
  cat > "$od/NMachineSpecificOptions.xml" <<'XMLEOF'
<?xml version="1.0" encoding="UTF-16" standalone="no" ?>
<OptionGroups>
  <BootstrapOptionsGroup SchemaVersion="2" ToolTip="Special preferences that require the application to be restarted after a change." UserName="Bootstrap">
    <WeaveTheme ToolTip="Changes the active theme used by Fusion UI." UserName="Theme" Value="weave-dark-blue"/>
  </BootstrapOptionsGroup>
  <CompatibilityGroup SchemaVersion="2" ToolTip="Miscellaneous options which may enable Fusion to perform better on certain hardware or network configurations.">
    <graphicsApiOptionId ToolTip="Controls the graphics API used to render the User Interface. This has no effect on the 3D modeling canvas." UserName="Qt Rendering Hardware Interface API" Value="OpenGL"/>
    <ChromiumGraphicsBackend ToolTip="Override the ANGLE backend used by embedded browser frames" UserName="Chromium Graphics Backend" Value="gl"/>
    <OverrideChromiumGPUWorkarounds ToolTip="Disable Chromium's default graphics workarounds for various GPU driver bugs in embedded browser frames." UserName="Override Chromium GPU Workarounds" Value="1"/>
    <DisableTransferAccelerationId ToolTip="Disable the use of regional Content Delivery Networks for cloud data." UserName="Disable data transfer acceleration" Value="1"/>
  </CompatibilityGroup>
</OptionGroups>
XMLEOF
done
say "Canvas + login fixes applied."
INNER
then :; else
  warn "In-container setup (STEP 2/3) exited non-zero — continuing to the host launcher/handler/DLL safety net so the install is at least usable."
fi

# ===========================================================================
# STEP 4 — Host launcher + login handler (single-active, fixed names)
# ===========================================================================
say "Creating host launcher + adskidmgr login handler…"
if [[ ! -f "$LAUNCHER" ]]; then
  warn "Expected upstream launcher at $LAUNCHER but it's missing — the install may have failed."
fi

mkdir -p "$APPDIR" "$HOME/.local/share/icons" "$INSTALL_DIR/bin"

# Self-healing host launcher: clears a previous unclean exit (else Fusion says
# "already running"), then enters the container and runs the upstream launcher.
cat > "$HOST_LAUNCH" <<EOF
#!/usr/bin/env bash
set -uo pipefail
CONTAINER="${CONTAINER}"
PFX="${WINE_PFX}"
LAUNCHER="${LAUNCHER}"
if distrobox enter "\$CONTAINER" -- bash -lc 'ps -eo args 2>/dev/null | grep -qiE "Fusion360.exe|AdskIdentityManager.exe"' 2>/dev/null; then
  distrobox enter "\$CONTAINER" -- bash -lc '
    WINEPREFIX="'"\$PFX"'" wineserver -k 2>/dev/null
    for p in Fusion360 AdskIdentityManager msedgewebview2 MicrosoftEdgeUpdate; do pkill -9 -f "\$p" 2>/dev/null; done; true' >/dev/null 2>&1
fi
# Re-assert OUR adskidmgr: handler. wine's menubuilder registers its own
# 'adskidmgr-opener.desktop' during the Fusion install (and can re-register it),
# but that opener runs wine on the HOST and can't forward the login redirect into
# the container — sign-in then freezes with no browser. Reclaim it every launch
# (idempotent) so a hijacked scheme self-heals.
xdg-mime default fusion-adskidmgr-handler.desktop x-scheme-handler/adskidmgr 2>/dev/null || true
exec distrobox enter "\$CONTAINER" -- env QTWEBENGINE_DISABLE_SANDBOX=1 WINEDEBUG=-all "\$LAUNCHER"
EOF
chmod +x "$HOST_LAUNCH"

# Menu icon: copy the build's Fusion360.ico to a stable host path.
ICONLINE=""
ICO="$(find "$WINE_PFX/drive_c/Program Files/Autodesk/webdeploy/production/" -maxdepth 2 -name 'Fusion360.ico' 2>/dev/null | head -1)"
if [[ -n "$ICO" ]]; then cp -f "$ICO" "$HOME/.local/share/icons/fusion360.ico"; ICONLINE="Icon=$HOME/.local/share/icons/fusion360.ico"; fi

cat > "$APPDIR/Autodesk_Fusion.desktop" <<EOL
[Desktop Entry]
Name=Autodesk Fusion
GenericName=CAD Application
Comment=Cloud-based 3D CAD/CAM/PCB platform (Distrobox/Wine — ${DISTRO})
Exec=${HOST_LAUNCH}
${ICONLINE}
Type=Application
Categories=Education;Graphics;Engineering;
StartupNotify=true
StartupWMClass=fusion360.exe
Terminal=false
EOL

# Host-side adskidmgr: scheme handler — forwards the browser login redirect into
# the ACTIVE container so SSO completes without manual token copying.
cat > "$APPDIR/fusion-adskidmgr-handler.desktop" <<EOL
[Desktop Entry]
Type=Application
Name=Fusion 360 Identity Manager Handler
Comment=Forwards adskidmgr: login redirects into the ${CONTAINER} distrobox
Exec=sh -c 'P="${WINE_PFX}"; I="\$(find "\$P" -name AdskIdentityManager.exe | head -1)"; W="\$HOME/fusion-wine-build/bin/wine"; [ -x "\$W" ] || W=wine; distrobox enter ${CONTAINER} -- env WINEPREFIX="\$P" WINEDEBUG=-all "\$W" "\$I" "\$1"' _ %u
MimeType=x-scheme-handler/adskidmgr;
NoDisplay=true
Terminal=false
EOL

# The upstream installer leaks Start-Menu shortcuts onto the host menu (a DUPLICATE
# "Autodesk Fusion" launcher whose Exec runs wine directly — only valid inside the
# container — plus 7-Zip entries). Created before our winemenubuilder-disable, so
# remove them, leaving only our launcher + (hidden) adskidmgr handler.
rm -rf "$APPDIR/wine/Programs/Autodesk" "$APPDIR/wine/Programs/7-Zip"
rm -f "$HOME/Desktop/Autodesk Fusion.desktop" \
      "$APPDIR/wine/Programs/Autodesk Fusion.desktop"
# winemenubuilder ALSO registers the entry as an XDG .menu/.directory pair outside
# ~/.local/share/applications; the rm's above miss those, leaving a stale duplicate
# "Autodesk Fusion" (and 7-Zip) in the app grid. Remove them too (see --clean).
rm -f "$HOME/.config/menus/applications-merged/"wine-Programs-Autodesk-*.menu \
      "$HOME/.config/menus/applications-merged/"wine-Programs-7-Zip-*.menu
rm -f "$HOME/.local/share/desktop-directories/"wine-Programs-Autodesk.directory \
      "$HOME/.local/share/desktop-directories/"wine-Programs-7-Zip.directory

update-desktop-database "$APPDIR" 2>/dev/null || true
xdg-mime default fusion-adskidmgr-handler.desktop x-scheme-handler/adskidmgr 2>/dev/null || true
(kbuildsycoca6 2>/dev/null || kbuildsycoca5 2>/dev/null) || true

# ===========================================================================
# STEP 5 — Final safety net: ensure the ORIGINAL Qt6WebEngineCore.dll is in place
# ===========================================================================
# The in-container restore can race the installer's first Fusion launch/streamer,
# occasionally leaving the stale PATCHED dll. Re-verify on the host, after settling.
say "Verifying Qt6WebEngineCore.dll is the build's original (not the stale patch)…"
PROD_DIR="$(ls -d "$WINE_PFX/drive_c/Program Files/Autodesk/webdeploy/production/"*/ 2>/dev/null | head -1)"
if [[ -n "$PROD_DIR" ]]; then
  sz="$(stat -c%s "${PROD_DIR}Qt6WebEngineCore.dll" 2>/dev/null || echo 0)"
  if [[ "$sz" != "154537024" ]]; then
    warn "DLL is $sz bytes (patched) — restoring the original from the streamer cache…"
    for f in "$WINE_PFX/drive_c/Program Files/Autodesk/webdeploy/meta/streamer/"*/_payload/packages/*.tar.xz; do
      [[ -e "$f" ]] || continue
      if tar tf "$f" 2>/dev/null | grep -qi '^Qt6WebEngineCore\.dll$'; then
        tar xf "$f" -C "$PROD_DIR" Qt6WebEngineCore.dll && break
      fi
    done
    sz="$(stat -c%s "${PROD_DIR}Qt6WebEngineCore.dll" 2>/dev/null || echo 0)"
  fi
  if [[ "$sz" == "154537024" ]]; then
    say "Qt6WebEngineCore.dll OK — original ($sz bytes)."
  else
    warn "Qt6WebEngineCore.dll is still $sz bytes (expected 154537024). Fusion will crash ~5 s after 'Chromium Graphics' — restore the original manually (see README.md Troubleshooting)."
  fi
fi

# ===========================================================================
# Done — login instructions
# ===========================================================================
cat <<EOF

$(say "Setup finished ($DISTRO backend, container '$CONTAINER').")

FIRST LAUNCH / LOGIN
  1. Launch "Autodesk Fusion" from your app grid (runs ${HOST_LAUNCH}).
  2. Click Sign in. Complete credentials until you see the "Go to Product" button.
  3. If sign-in completes in the embedded view, you're done.

  If the SSO redirect dangles (the known Distrobox/SSO quirk), RIGHT-CLICK
  "Go to Product", copy the URL, then feed it to the Identity Manager by hand:

       distrobox enter ${CONTAINER} -- bash
       IDMGR="\$(find "${WINE_PFX}" -name AdskIdentityManager.exe | head -1)"
       env WINEPREFIX="${WINE_PFX}" wine "\$IDMGR" "PASTE_THE_GO_TO_PRODUCT_URL_HERE"

AMD RX 9070 XT NOTES
  * Rendering goes DirectX -> DXVK -> Vulkan (RADV). RDNA 4 / Navi 48 (GFX1201)
    needs Mesa >= 25.1. If you only get software rendering, re-run vulkaninfo
    inside the container — the AMD card must appear. (This is the make-or-break
    point for the Ubuntu backend; Arch's rolling vulkan-radeon always provides it.)
  * White/black flickering or a disappearing navbar (a common Wine-on-AMD glitch):
    hide the NavBar in-app with Alt+Ctrl+N. See README.md (Troubleshooting).

RE-RUN / SWITCH / UNINSTALL
  * Re-run upstream steps:  distrobox enter ${CONTAINER} -- ~/autodesk_fusion_installer_x86-64.sh ${INSTALL_FLAGS}
  * Switch backend:         ./install-fusion.sh --distro $([[ "$DISTRO" == arch ]] && echo ubuntu || echo arch)
                            (single-active: hands the shared prefix + login handler to that distro)
  * Uninstall everything:   ./install-fusion.sh --distro ${DISTRO} --clean

EOF
