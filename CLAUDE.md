# CLAUDE.md

Guidance for Claude Code (claude.ai/code) when working in this repository.

## What this is

A single Bash wrapper, [install-fusion.sh](install-fusion.sh), that installs Autodesk
Fusion 360 on **Bazzite** (immutable/atomic Fedora) via a Distrobox container, tuned for
an **AMD RX 9070 XT (RDNA 4 / Navi 48 / GFX1201)**. It's a thin wrapper around
[cryinkfly's upstream installer](https://codeberg.org/cryinkfly/Autodesk-Fusion-360-on-Linux);
it only does what the upstream installer can't on an immutable host (mutable container,
pre-seed Vulkan/32-bit/`libunwind`/`gettext`, restore the original DLL, host launcher +
login handler).

See [README.md](README.md) for usage and the full troubleshooting record — read it
before debugging or changing the script.

## Entry point

```bash
./install-fusion.sh                  # Arch backend (default)
./install-fusion.sh --distro ubuntu  # Ubuntu 25.10 alternate
./install-fusion.sh --clean          # uninstall the active install
```

Both backends share the prefix `~/.autodesk_fusion` and one host-wide `adskidmgr:` login
handler — the install is **single-active** (the last `--distro` run owns the shared
prefix + launcher + handler).

## Two load-bearing gotchas

1. **Never re-run the cryinkfly `Qt6WebEngineCore.dll` patch step.** The bundled patched
   DLL (~140 MB) is stale and crashes current builds with `0x80000003` ~5 s after
   "Chromium Graphics". The script restores the build's own original (~154 MB,
   `154537024` bytes) from the streamer cache — STEP 3 (in-container) and STEP 5
   (host-side safety net). This was the show-stopper; GPU/Wine/distro were red herrings.
   Details in [README.md](README.md#troubleshooting).
2. **The container heredoc must stay quoted (`<<'INNER'`).** An unquoted heredoc lets
   the host shell expand backticks/`$()` in the body (including in comments/regexes)
   before it reaches the container — a past source of bugs. The two values the body
   needs (`$INSTALLER_URL`, `$INSTALL_FLAGS`) plus `$DISTRO` are passed as positional
   args via `bash -s --`.

## Notes

- Large binaries (`*.dll`, `*.7z`) are git-ignored — they exceed GitHub's 100 MB limit
  and the script restores the DLL automatically, so they should never be committed.
- The script leaves the in-app **canvas** driver unset so Fusion auto-selects DXVK
  (DirectX) for AMD — the correct choice (textured faces don't render under GL). It used
  to force OpenGL (`VirtualDeviceGLCore`) to dodge a since-resolved DX11 hang; don't
  re-add that. Override in-app via Preferences if ever needed; see README.
