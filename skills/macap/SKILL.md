---
name: macap
description: Installs Macap (real-time 30 to 60 fps PS5 frame interpolation on an Apple Silicon Mac through an HDMI capture card) from the latest GitHub release, then tunes its mode, resolution and upscaling from its stats log, and diagnoses black pictures, dropped frames and slowdowns. Use when the user wants to install, update, set up, configure, tune or troubleshoot Macap, or asks why Macap shows no picture, stutters or misses 60 fps.
---

# Macap

Macap reads a PS5 picture from a UVC HDMI capture card and generates an in-between picture for each pair, so a 30 fps game plays at 60 fps. Repo: https://github.com/M2cha4l/Macap

## Rules

- Never use `sudo`. Never run `tools/install_uvc_helper.sh` (the optional raw USB helper) unless the user asks for it; the user then runs it.
- The user clicks every macOS prompt (camera, microphone, Screen Recording, "Open Anyway"). Tell them what to click; never approve a prompt for them.
- Changes on the PS5 and on cables are the user's. Give them as numbered steps.
- Quit Macap before you change its settings with `defaults`; it writes them back when it quits.

## Scripts

`scripts/install.sh`, `scripts/stats.sh` and `REFERENCE.md` sit next to this file. If you read this file from the web, fetch them first:

```bash
mkdir -p ~/macap-skill/scripts && cd ~/macap-skill
base=https://raw.githubusercontent.com/M2cha4l/Macap/main/skills/macap
curl -fsSL $base/REFERENCE.md -o REFERENCE.md
curl -fsSL $base/scripts/install.sh -o scripts/install.sh
curl -fsSL $base/scripts/stats.sh -o scripts/stats.sh
```

Then run them with `bash scripts/install.sh` and `bash scripts/stats.sh`.

## Install or update

1. Run `scripts/install.sh`. It checks for Apple Silicon and macOS 14+, downloads the latest `.dmg`, verifies the SHA-256 from the release notes, and copies Macap.app to `/Applications` (or `~/Applications`). It quits a running Macap first.
2. If the checksum does not match, stop and tell the user. Do not install the file.
3. Tell the user to open Macap and allow camera and microphone access. If macOS says it cannot verify the developer: System Settings › Privacy & Security › Open Anyway.
4. Give the user the PS5 checklist in [REFERENCE.md](REFERENCE.md#ps5-and-cables) (HDCP off, HDR/VRR/120 Hz off, 60 Hz, linear PCM).

## Tune

1. Ask the user to play for 2 minutes in a scene with camera movement, with the stats bar on (`H`).
2. Run `scripts/stats.sh`. It summarizes the current log `~/Library/Logs/Macap/stats.log` in 5-minute bins.
3. Read the verdict against [REFERENCE.md](REFERENCE.md#tuning-table) and pick one change:
   - macOS 26+ (system modes): if `skipped while busy` grows, one step faster (Quality → Sharp → Balanced → Fast). If it stays 0 and `out` is about 2 × `in`, the setting holds; a low `in` is the game.
   - macOS 14–25 (RIFE): engine p50 over 25.5 ms, or `out` under 58 fps with `in` near 30: one step faster (Quality → Balanced → Fast) or one step lower in resolution (4K → 2K → 1080p). Engine p50 under about 15 ms: there is headroom; try one step better.
4. Apply it. Either tell the user the key (macOS 26+: `2` Fast, `3` Balanced, `4` Sharp, `5` Quality; macOS 14–25: `2` Fast, `3` Balanced, `4` Quality; `X` MetalFX), or quit Macap and write the setting (see [REFERENCE.md](REFERENCE.md#settings)), then reopen it.
5. Repeat from step 1 until the verdict is clean. On macOS 14–25 the built-in benchmark (`B`) gives a starting point in about 3 s.

## Troubleshoot

Run `scripts/stats.sh` first, then match the symptom in [REFERENCE.md](REFERENCE.md#troubleshooting): BLACK PICTURE bins, "no matching video device", "capture device lost", engine time that climbs over hours, Passthrough that looks like 60 fps.

## Example

User: "Install Macap and make it run smooth on my M1 Pro."
1. `scripts/install.sh` → "Installed 1.0.5 to /Applications/Macap.app".
2. User allows the camera, sets up the PS5, plays 2 minutes.
3. `scripts/stats.sh` → `in 29.4 out 58.8 engine p50 23.0 … skipped 0` at 2K Balanced on macOS 26: within budget, keep it. If `skipped` kept growing: switch to Fast (`2`).
