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

> Note: `install-fusion.sh` still defaults the in-app canvas to OpenGL (it predates this
> finding). After a fresh install, switch to DirectX in Preferences. Don't hand-edit
> `NMachineSpecificOptions.xml` — it's UTF-16 and easy to corrupt.

### Black/white frame flicker or a disappearing NavBar

Hide the NavBar in-app with **`Alt+Ctrl+N`**. The NavBar composites to a black frame;
most machines flicker through to the rendered frame, but some latch on it.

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
