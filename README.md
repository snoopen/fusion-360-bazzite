# Autodesk Fusion 360 on Bazzite (immutable Fedora)

<img width="640" height="400" alt="image" src="https://github.com/user-attachments/assets/a310f2be-1889-409f-ad4a-d777d4553095" />

A single Bash wrapper that installs **Autodesk Fusion 360** on
[Bazzite](https://bazzite.gg/) (and other immutable/atomic Fedora variants) via a
[Distrobox](https://distrobox.it/) container. It's tuned for an **AMD Radeon RX 9070 XT
(RDNA 4 / Navi 48 / GFX1201)** on Wayland, but the install path and the troubleshooting
below apply to other GPUs and ordinary (non-immutable) distros too.

It is a **thin wrapper around [cryinkfly's upstream installer](https://codeberg.org/cryinkfly/Autodesk-Fusion-360-on-Linux)**,
which does all the heavy lifting (downloading Fusion, building the Wine prefix, deps).
This wrapper only adds the things the upstream installer can't do for itself on an
immutable host: it creates a *mutable* container, pre-seeds the Vulkan/32-bit userspace
a minimal container image lacks, and applies a couple of post-install fixes — most
importantly restoring the build's **original `Qt6WebEngineCore.dll`** (see
[Troubleshooting](#troubleshooting)).

> **Status:** working — Fusion launches, signs in, and the 3D workspace is interactive.
> Verified on Fusion **2703.1.20** (2026; webdeploy build `441fa886…`), Bazzite KDE /
> Wayland, RX 9070 XT. Fusion auto-updates itself and installs original DLLs, so newer
> builds should keep working — just never re-apply the cryinkfly DLL patch (see below).

---

## Requirements

- **Distrobox** + a container backend (**podman**). Both ship by default on Bazzite —
  the script aborts early if `distrobox` isn't found (`ujust update` if so).
- An **immutable/atomic Fedora host** (Bazzite, Bluefin, Aurora, Silverblue…) — or any
  Linux host with Distrobox; the immutable case is just what this wrapper exists for.
- A **Wayland session**. The script bind-mounts the host's Wayland socket
  (`/run/user/$UID/wayland-0`) into the container, then runs Wine under XWayland. Bazzite
  KDE/GNOME default to Wayland.
- A **desktop environment with an app menu** (KDE on Bazzite) for the `.desktop` launcher
  and the `adskidmgr:` login handler, plus a **host web browser** (e.g. Firefox) for
  Sign In.
- A **reasonably modern GPU with a current Mesa**. For AMD RDNA 4 (RX 9070 XT / GFX1201)
  that means **Mesa ≥ 25.1** — the Arch backend guarantees it; the script's `vulkaninfo`
  check will flag a too-old Mesa. The GPU (`/dev/dri`) is shared into the container
  automatically by Distrobox.
- **~10 GB free disk space** (Fusion + the prebuilt Wine runtime + container image) and
  an **internet connection** for the download.
- A **free Autodesk account** (personal/hobbyist) or a paid Fusion subscription to sign
  in.

No host changes are needed beyond the above — all packages are installed *inside* the
container (Distrobox grants passwordless `sudo` there by default), so the host stays
immutable/untouched.

---

## Quick start

Run from the **host** (not inside a container):

```bash
./install-fusion.sh                  # Arch backend (recommended default)
./install-fusion.sh --distro ubuntu  # Ubuntu 25.10 alternate
./install-fusion.sh --clean          # uninstall the active install
```

Then launch **Autodesk Fusion** from your app grid (or run the host launcher the
installer drops). On first **Sign In**, the host browser opens; an `adskidmgr:` handler
feeds the login token back to the container automatically.

**Why Arch is the default:** Fusion's DXVK rendering path needs Mesa ≥ 25.1 for RDNA 4,
and Arch's rolling `vulkan-radeon` always provides it — no version gamble. Ubuntu 25.10
works too (Mesa 25.2.x sees the card) and is the alternate, but its stock Mesa is the
make-or-break point on newer GPUs, so check the `vulkaninfo` output the script prints.

The install is **single-active**: both backends install into the shared prefix
`~/.autodesk_fusion` and register one host-wide login handler, so only one is "live" at
a time. Each `--distro` gets its own container; re-running with the other distro hands
the shared prefix + launcher + login handler to that one.

---

## What the wrapper does

1. Creates a mutable Distrobox container (Bazzite's root is read-only, so all package
   installs must happen inside a container).
2. Pre-installs the userspace the upstream installer assumes is already present on a
   full desktop but is absent in a minimal container image: the 64/32-bit Mesa + RADV
   (Vulkan) stack, plus `libunwind`, `gettext`, and `pciutils`. `libunwind` is critical
   — the prebuilt Wine runtime's `ntdll.so` links `libunwind.so.8`, and without it every
   `wine` command fails.
3. Runs a `vulkaninfo` sanity check so a too-old Mesa fails loudly instead of silently
   dropping Fusion to software rendering.
4. Hands the whole Fusion install to the upstream Setup Wizard with
   `--install-fix --default` — a self-contained prebuilt Wine runtime that needs no
   `pkexec` (there's no polkit agent in a container) and is identical on both distros.
5. **Restores the build's original `Qt6WebEngineCore.dll`**, undoing the stale upstream
   DLL patch that crashes current builds (the show-stopper — see below).
6. Applies the login/canvas fixes and drops a host `.desktop` launcher + the
   `adskidmgr:` login handler.

---

## Sign-in / SSO

The `adskidmgr:` handler usually completes login automatically. If the redirect ever
dangles, complete your credentials until you see the **Go to Product** button,
right-click → **Copy Link**, and feed it to the Identity Manager by hand:

```bash
distrobox enter fusion-arch -- bash      # or fusion-ubuntu for the Ubuntu backend
PFX="$HOME/.autodesk_fusion/wineprefixes/default"
IDMGR="$(find "$PFX" -name AdskIdentityManager.exe | head -1)"
env WINEPREFIX="$PFX" wine "$IDMGR" "PASTE_THE_GO_TO_PRODUCT_URL_HERE"
```

---

## Troubleshooting

### The DLL show-stopper — `Qt6WebEngineCore.dll` `0x80000003` BREAKPOINT

**Symptom:** Fusion shows the splash/UI, then vanishes ~5 s after the
`Chromium Graphics: …` line in `AppLogFile*.log`; the CER report names
`Qt6WebEngineCore.dll`, exception `0x80000003` (BREAKPOINT).

**Cause:** the upstream installer's patch step swaps the build's own
`Qt6WebEngineCore.dll` (~154 MB, `154537024` bytes,
md5 `11e42a8a5c79b39eda6b8642b47c2704`) for the bundled patched copy
`Qt6WebEngineCore-06-2025` (~140 MB, `140062216` bytes). That patch was built against an
**older** Fusion build; on a current build the version mismatch crashes Chromium. This
is **not** GPU/Wine/distro-specific — it reproduces across GPUs (an Intel Iris Xe user
hit the identical crash) and across Wine 10/11 and both distros.

**Fix:** use the build's **original** DLL instead of the patch. `install-fusion.sh` does
this automatically. The original is cached in the streamer payload (no re-download
needed); to restore it by hand:

```bash
PROD="$HOME/.autodesk_fusion/wineprefixes/default/drive_c/Program Files/Autodesk/webdeploy/production"/*/
for f in "$HOME/.autodesk_fusion/wineprefixes/default/drive_c/Program Files/Autodesk/webdeploy/meta/streamer/"*/_payload/packages/*.tar.xz; do
  tar tf "$f" 2>/dev/null | grep -qi '^Qt6WebEngineCore\.dll$' && tar xf "$f" -C $PROD Qt6WebEngineCore.dll && break
done
```

**Never re-run the cryinkfly DLL-patch step.** Fusion's own self-updates install
original DLLs, so updates are safe. The "use the original DLL" insight comes from the
[marcluerssen wiki](https://wiki.marcluerssen.de/index.php/Fusion_360_on_linux) — it's
the single thing that unblocked this whole effort.

### Canvas: use the DirectX (DXVK) driver, not OpenGL

Switch in-app: **Preferences → General → Graphics driver → DirectX**.

With the OpenGL canvas, faces carrying a texture/appearance fail to render — most
visibly the hatch fill in **Section Analysis** — while plain faces are fine. This is a
bug in Fusion's own GL texture-upload path, not a driver issue: it persists even under
Zink (GL-over-RADV), so no env var / flag / backend swap fixes it. DXVK
(DirectX → DXVK → Vulkan/RADV) renders these correctly.

> Note: `install-fusion.sh` no longer forces a canvas driver — it leaves the setting
> unset so Fusion auto-selects DXVK (DirectX) for AMD, which is what you want. (It used to
> force OpenGL to dodge an old DX11 hang that's since resolved.) If you ever need to
> override, switch in-app via Preferences — don't hand-edit `NMachineSpecificOptions.xml`,
> it's UTF-16 and easy to corrupt.

### Black/white frame flicker or a disappearing NavBar

Hide the NavBar in-app with **`Alt+Ctrl+N`**. The NavBar composites to a black frame;
most machines flicker through to the rendered frame, but some latch on it.

### Stale menus / panels / dialogs don't repaint until forced

**Symptom:** some dialogs, dropdown menus, and side panels show stale or blank
content after a state change — they don't repaint until something forces a relayout.

**Mitigation:** toggle a side panel with **`Ctrl+Alt+P`**; its relayout invalidates
the region and forces the repaint. This is **separate** from the DXVK NavBar
black-frame flicker above (`Alt+Ctrl+N`) — menus/panels are GDI/Qt surfaces, not the
DXVK canvas.

**Cause:** Fusion-side, *above* the windowing layer — in Fusion's own Qt/Chromium
compositing under Wine. Same "it's Fusion-side, no driver/flag fixes it" class as the
OpenGL texture bug above. Ruled out:

- **Not the Wine graphics driver.** It happens on `Graphics=x11` (XWayland) with the
  `X11 Driver` Managed/Decorated settings at their defaults. (When querying the value,
  **export** `WINEPREFIX` first — `WINEPREFIX=… wine reg query …` without `export`
  silently reads the default `~/.wine` prefix and reports it unset.)
- **Not the host compositor.** Confining Fusion to a Wine virtual desktop
  (`HKCU\Software\Wine\Explorer` `Desktop` + a `Desktops\<name>` size) made the redraw
  *worse*, not better — which rules the host compositor out. Don't re-walk the
  virtual-desktop path; revert it with
  `wine reg delete "HKCU\Software\Wine\Explorer" /v Desktop /f`.

**No clean global fix found.** The one remaining untested structural lever is an
Xorg/X11 login session instead of Wayland — though the virtual-desktop result makes a
host-side fix less likely.

### Software rendering / no Vulkan device

RDNA 4 (and other recent GPUs) need **Mesa ≥ 25.1**. If Fusion falls back to software
rendering, re-check inside the container:

```bash
distrobox enter fusion-arch -- vulkaninfo | grep -iE 'deviceName|driverInfo'
```

Your AMD card must appear. If it doesn't, your Mesa is too old (use the Arch backend for
rolling Mesa), or `/dev/dri` isn't shared (Distrobox shares it automatically — confirm
the device exists on the host).

### Wine graphics driver (X11 vs Wayland)

The installer sets the Wine X11/XWayland driver, which is generally steadier than Wine's
native Wayland driver. To change it (quit Fusion first — Wine must not be running):

```bash
distrobox enter fusion-arch -- bash -c '
  WINEPREFIX="$HOME/.autodesk_fusion/wineprefixes/default"
  wineserver -k 2>/dev/null
  wine reg add "HKCU\\Software\\Wine\\Drivers" /v Graphics /t REG_SZ /d x11 /f'   # or: wayland
```

### Install aborts immediately — `mokutil command not found`

**Symptom:** the upstream installer dies right after `Selected extensions:` with
`mokutil command not found. Please install it to check Secure Boot status.`, and the
wrapper reports `Upstream installer exited non-zero`.

**Cause:** upstream added a Secure Boot check that hard-`exit 1`s if `mokutil` is missing,
and that check runs **before** upstream's own dependency step would install it. Upstream's
Ubuntu package list also just omits `mokutil` (the Arch list includes it) — so on Ubuntu
it can never self-heal. A minimal container ships no `mokutil`.

**Fix:** `install-fusion.sh` pre-seeds `mokutil` on both backends. In a container
`mokutil --sb-state` finds no EFI variables, upstream falls through to "Secure Boot is not
enabled," and the install proceeds. (If you hit this on an older copy of the script, just
add `mokutil` to the package list.)

### Sign In freezes the window and no browser opens

**Symptom:** clicking **Sign In** hangs the Fusion window and never opens your host
browser (or opens it but the login never completes).

**Cause:** the `adskidmgr:` URL scheme got hijacked. During install, Wine's
`winemenubuilder` registers its own `adskidmgr-opener.desktop` as the default handler —
that opener runs Wine on the **host**, where it can't forward the login redirect into the
container, so SSO dead-ends. Confirm with:

```bash
xdg-mime query default x-scheme-handler/adskidmgr   # should be fusion-adskidmgr-handler.desktop
```

**Fix:** `install-fusion.sh` installs our own `fusion-adskidmgr-handler.desktop` and the
host launcher now **re-asserts it on every launch**, so a hijack self-heals next start. To
reclaim it by hand:

```bash
xdg-mime default fusion-adskidmgr-handler.desktop x-scheme-handler/adskidmgr
```

If our handler file is missing entirely (`~/.local/share/applications/fusion-adskidmgr-handler.desktop`),
the install stopped before its host-side steps — see the next entry; re-running the
installer recreates it.

### Fusion launches mid-install + `node … EBADF` spam in the log

**Symptom:** during install you see repeated `Error: open EBADF … node:net:442` and Fusion
pops up before the script finishes.

**Cause:** upstream's installer ends with a hardcoded `run_wine_autodesk_fusion`, so it
auto-launches Fusion the moment install completes (there's no flag to disable it). Under
the wrapper's `</dev/null`, Fusion's bundled Node has no stderr to open → `EBADF`. Worse,
the launcher runs Fusion as `wine Fusion360.exe & wait`, so that final step **blocks until
you close Fusion** — and it happens before our DLL verify and `adskidmgr`-handler reclaim
(killing it afterwards is impossible, since the installer call never returns while Fusion
is open). **It's otherwise harmless**, but the wrapper now patches the downloaded installer
*before* running it — commenting out the `run_wine_autodesk_fusion` call (and the
contributors browser tab) — so control returns cleanly, the DLL restore isn't racing a
running process, and your first real launch goes through our host launcher (handler set,
DLL verified). If a future upstream rename ever defeats the patch, the wrapper warns and
you just close the Fusion window to let the install finish.

> Related robustness fix: the in-container setup is wrapped so a non-zero exit no longer
> aborts the host script under `set -e`. Previously a tripped `set -e` in the container
> could skip the host-side steps, leaving Fusion installed but with **no launcher and no
> login handler** (a frozen Sign In with nothing to fix it). The wrapper now always reaches
> the launcher/handler/DLL-safety-net steps.

---

## Credits & references

- **[cryinkfly — Autodesk-Fusion-360-on-Linux](https://codeberg.org/cryinkfly/Autodesk-Fusion-360-on-Linux)**
  — the upstream installer this repo wraps. It does the real work; this is just the
  immutable-host glue. **Primary credit.**
- **[marcluerssen wiki — Fusion 360 on linux](https://wiki.marcluerssen.de/index.php/Fusion_360_on_linux)**
  — source of the DLL fix (use the build's original `Qt6WebEngineCore.dll` rather than
  the bundled patch), the single insight that made this work.
- **[Reddit — Guide to running Autodesk Fusion 360 on Linux](https://www.reddit.com/r/Fusion360/comments/1s70czn/guide_guide_to_running_autodesk_fusion_360_on/)**
  — useful leads on Wine/Proton + AMD setup.

---

## License

Released into the public domain under [The Unlicense](LICENSE) — use it however you
like. This covers only the wrapper script and docs in this repo; Autodesk Fusion 360 and
cryinkfly's upstream installer carry their own separate licenses.
