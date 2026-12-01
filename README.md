# Macap

**English** · [简体中文](README.zh-CN.md)

[![Ko-fi](https://img.shields.io/badge/Ko--fi-Buy%20me%20a%20coffee-FF5E5B?style=for-the-badge&logo=ko-fi&logoColor=white)](https://ko-fi.com/m2cha4l) [![Afdian](https://img.shields.io/badge/%E7%88%B1%E5%8F%91%E7%94%B5-Afdian-946CE6?style=for-the-badge)](https://afdian.com/item/7710bd38e87e11f1b59e5254001e7c00)

Macap turns a PS5's 30 fps picture into 60 fps in real time on an Apple Silicon Mac. It reads the picture from an HDMI capture card. It does not stream over the network and does not record the screen. The interface is in English, Simplified Chinese, Hindi, Spanish, Arabic, French and Japanese.

https://github.com/user-attachments/assets/f1690237-433f-407e-ae71-cc448c58586e

## Download and install

1. Download the `.dmg` from the [latest release](https://github.com/M2cha4l/Macap/releases/latest), open it, and drag Macap.app to Applications.
2. Open Macap. Macap is not notarized by Apple, so macOS first says it cannot verify the developer. Click Done, open System Settings › Privacy & Security, scroll to Security, click Open Anyway, and confirm. You do this once.
3. Allow camera and microphone access.
4. Quit apps that use the GPU or CPU heavily (games, video, local AI models), then press `B` to benchmark. After about 3 s, a window shows the mode and resolution this Mac can hold, and you can apply them. On an M1 Pro with macOS 26, it picks Balanced at 2K.

![Macap settings](docs/settings-en.jpg)

**Updates:** Macap checks GitHub for a new release when it starts (at most once an hour) and once a day while it runs. Each check sends one request to `api.github.com` and no data about you or your Mac. When a new version is out, Macap asks whether to update: Update downloads it, checks its signature, replaces Macap.app and opens the new version; settings and permissions stay. While you play in fullscreen, the question waits until the picture stops. Skip This Version hides that version; Help › Check for Updates… still offers it. To stop the checks, turn off Help › Check for Updates Automatically.

### Let an AI agent install and tune it

The repo includes an agent skill, [`skills/macap`](skills/macap/SKILL.md). The agent installs the latest release, verifies the download, and tunes the mode and resolution from Macap's log. It never uses admin rights. You still click the macOS permission prompts and change the PS5 settings yourself.

- Any agent (Claude Code, Codex, Cursor and others): paste this message.
  > Read https://github.com/M2cha4l/Macap/blob/main/skills/macap/SKILL.md and follow it to install Macap and tune it for my Mac.
- To keep it as a Claude Code skill, run this once, then ask Claude Code to install or tune Macap:
  ```bash
  git clone --depth 1 https://github.com/M2cha4l/Macap /tmp/Macap && mkdir -p ~/.claude/skills && cp -R /tmp/Macap/skills/macap ~/.claude/skills/
  ```

## What you need

1. A Mac with Apple Silicon (M1 to M5) and macOS 26 or later. Every Apple Silicon Mac can update to macOS 26. On macOS 14–25, use [Macap 1.0.6](https://github.com/M2cha4l/Macap/releases/tag/v1.0.6), the last version for them.
2. PS5 settings (set them once):
   - Turn off HDCP (Settings › System › HDMI). If it is on, the picture is black.
   - Turn off HDR, VRR and 120 Hz output.
   - Set the resolution to 2160p or 1080p at 60 Hz. Macap can scale 4K down to 2K itself.
   - Set the audio output to Linear PCM.
3. A driver-free UVC capture card:
   - For 4K or 2K: a USB 3.0 (5 Gbps) or USB 3.2 (10 Gbps) card with uncompressed NV12.
   - For 1080p: any USB 3.0 1080p60 card.
4. Wiring: PS5 → capture card HDMI IN; capture card USB-C → Mac (directly, not through a hub); Mac HDMI → TV or monitor.

## Away from home: PS Remote Play

Without the capture card, Macap can interpolate the PS Remote Play window instead. This input is new and has not been tested with a real Remote Play session yet.

1. Open PS Remote Play and connect to the PS5.
2. In Macap, choose Input › PS Remote Play Window. With Input set to Auto and no card connected, Macap picks the window by itself.
3. The first time, allow Screen Recording for Macap in System Settings.

Note: Remote Play streams at most 1080p and is compressed, so picture and delay are worse than with a card. The sound comes from PS Remote Play and plays about 80 ms ahead of the picture.

## Modes

Macap uses the frame interpolation built into macOS 26 (VideoToolbox). When the camera turns fast, it keeps the player's character whole and blurs the fast background a little, as motion blur does. The system engine takes at most 1280×720 at a time, so the higher modes cut the picture into tiles.

| Mode | Key | How | Interpolated at |
|---|---|---|---|
| Passthrough | `1` | No interpolation, no added delay. Use it for 60 fps games. | – |
| Fast | `2` | The whole picture in one pass. Softest. | 1280×720 |
| Balanced | `3` | 4 tiles. The default. Use it with 2K resolution. | 2496×1404 |
| Sharp | `4` | 9 small tiles. A little sharper than Balanced. | 2752×1548 |
| Quality | `5` | 9 tiles. Use it with 4K resolution. | 3200×1800 |

A steady 60 fps needs each picture in about 33 ms. Measured on an M1 Pro with 2K resolution:

| Mode | Time per picture | Result |
|---|---|---|
| Fast | about 15 ms | 60 fps |
| Balanced | 22–24 ms, up to 45 ms in busy scenes | 60 fps; a two-picture buffer absorbs the slow ones |
| Sharp | about 34 ms | too slow: about 4 pictures skipped per second |
| Quality | not measured | needs a faster Mac |

Press `B` to find the best mode for your Mac. It times each mode, about 3 s in all, and picks the highest one that needs 31 ms or less per picture. The rest of the 33 ms is for capture and display. After you apply it, watch the stats bar (`H`): the frame rate must stay near 60.

## Keys

| Key | Action |
|---|---|
| `P` | Show or hide Settings. Settings stay open while there is no picture. `←` `→` select, `↑` `↓` change, `Return` OK, `Esc` back |
| `F` / `⌘F` / double-click | Fullscreen or window |
| Right-click / `M` | Pop-up menu |
| `B` | Benchmark: find the mode and resolution this Mac can hold |
| `1`–`5` | Passthrough, Fast, Balanced, Sharp, Quality |
| `X` | MetalFX on or off |
| `U` | Raw USB on or off (10 Gbps cards; install the helper from the menu first) |
| `H` | Stats: fps, delay, drops |
| `S` | Save the last second |
| `Esc` | Close Settings first, then leave fullscreen |
| `Q` / `⌘Q` | Quit |

Move the mouse over the picture to show the Settings button in the lower-right corner.

Change the language in the menu bar under Macap › Language. By default Macap follows the system language. Languages other than Chinese and English were translated by AI; native speakers are welcome to fix them in `Resources/<language>.lproj/Localizable.strings` and check with `tools/i18n_check.py`.

## Build from source

You need the Xcode Command Line Tools. Shaders compile at run time, so Xcode itself is not needed.

```sh
./build.sh                  # build Macap.app
./tools/package_dmg.sh      # clean build, self-test, package a .dmg
```

The replay regression test needs saved samples (press `S` while playing) and runs on your Mac only. It replays the clips in `tests/golden/clips.txt` in all four modes and compares every generated picture byte for byte with an approved baseline in `~/Library/Application Support/Macap/golden`:

```sh
tools/golden.sh baseline    # once: store the current pictures as the baseline
tools/golden.sh check       # after a change: exit 0 if identical, else write a page with old and new side by side
tools/golden.sh accept      # after you looked at that page and the new pictures are as good or better
```

A check takes about 45 s. `tools/release.sh` runs it before packaging when a baseline exists.

## Known limits

- Made for 30 fps games. For 60 fps games, press `1` for Passthrough.
- Interpolation adds about 70–90 ms of delay. A wired controller on the PS5 helps.
- When the camera turns fast, the fast background is blurred in the generated pictures.
- Some games drop below 30 fps in busy scenes (GTA V on PS5 goes to 26–28 fps). Macap doubles what arrives, so the output drops too.
- A background task that fills the GPU (a local LLM, rendering) makes frames late and drops them.

## Credits

Macap is built on CaptureInterp v1.0.0 by GD古仔 (MIT). Capture, frame scheduling and raw USB reading come from CaptureInterp; the interface, the modes, the languages and several fixes are new in Macap.

## License

The code in this repository is MIT-licensed (`LICENSE`). Versions up to 1.0.6 also shipped RIFE (rife-metal, OpenDuckFrame, Practical-RIFE); see `THIRD_PARTY_NOTICES.md`.
