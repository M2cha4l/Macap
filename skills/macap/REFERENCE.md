# Macap reference

## PS5 and cables

Give these to the user as steps. They do them once.

1. Settings › System › HDMI: turn off **Enable HDCP**. With HDCP on, the card gets a black picture.
2. Settings › Screen and Video › Video Output: resolution 2160p or 1080p at 60 Hz; HDR off, VRR off, 120 Hz output off.
3. Settings › Sound › Audio Output: Linear PCM.
4. Cables: PS5 → card **HDMI IN**; card USB-C → Mac directly (no hub or dock); Mac HDMI → TV or monitor (optional).
5. Card: a driver-free UVC card. 4K or 2K needs one that sends NV12 uncompressed over USB 3.0 (5 Gbps) or faster.

## Tuning table

### macOS 26 and later: system interpolation

Macap uses the interpolation built into macOS. Each picture must be done in about 33 ms; Macap holds two pictures, so a few slow ones are absorbed.

| Mode (key) | Interpolated at | Use with |
|---|---|---|
| Fast (`2`) | 1280×720 | any Mac; softest |
| Balanced (`3`) | 2496×1404, 4 tiles | 2K resolution; the default. An M1 Pro needs 22–24 ms |
| Sharp (`4`) | 2752×1548, 9 small tiles | 2K resolution on a Max or Ultra. An M1 Pro needs 34 ms: too slow |
| Quality (`5`) | 3200×1800, 9 tiles | 4K resolution on a Max or Ultra; not measured |

The benchmark (`B`) times these modes in about 3 s and picks the highest one at 31 ms or less per picture (p95 38 ms or less). If a mode misses, it measures that mode once more and keeps the faster run. On an M1 Pro it picks Balanced at 2K. Confirm with the log: `skipped while busy` must stay near 0.

### macOS 14–25: RIFE

60 fps needs every picture within 25.5 ms. Starting points by chip; the benchmark (`B`) and the log decide.

| Mac | Start with |
|---|---|
| M4 Max / M5 Max / Ultra | 4K + Quality |
| M1 Max / M2 Max / M3 Max | 4K + Balanced |
| M4 Pro / M5 Pro | 4K + Fast, or 2K + Balanced |
| M1 Pro / M2 Pro / M3 Pro | 2K + Balanced (MetalFX on for a large screen) |
| M3 / M4 / M5 with a fan | 2K + Fast, or 1080p + Balanced |
| M1 / M2, any MacBook Air | 1080p + Balanced or Fast; one step lower when hot |

Modes, fastest first: Fast (motion at 1/4 size), Balanced (1/3), Quality (1/2). Passthrough shows the card as is (use it for 60 fps games). MetalFX upscales the picture to the screen size for about 2 ms.

## Settings

Domain `io.github.m2cha4l.macap`. Quit Macap first, then for example `defaults write io.github.m2cha4l.macap pref.mode -int 6`.

| Key | Values |
|---|---|
| `pref.mode` | 1 Passthrough. macOS 26+: 2 Fast, 3 Balanced, 8 Sharp, 7 Quality. macOS 14–25: 4 Fast, 6 Balanced, 5 Quality |
| `pref.maxWidth` | 0 = 4K, 2560 = 2K, 1920 = 1080p |
| `pref.sharpness` | 0.0–1.0 |
| `pref.device` | "" = auto, a device name, or `window:com.playstation.RemotePlay` |
| `pref.audio` | "auto" on, "" off; `pref.audioGainDb` 0, 12, 20, 26 |
| `pref.language` | en, zh, hi, es, ar, fr, ja |
| `pref.upscale` | "metalfx" or "off" (versions after 1.0.2; in 1.0.2 MetalFX is not saved and the user presses `X` after each start) |

## Keys

`P` settings · `F` fullscreen · `B` benchmark · `1`–`5` Passthrough, Fast, Balanced, Sharp, Quality (macOS 14–25: `1`–`4`, no Sharp) · `X` MetalFX · `K` sharpening · `H` stats bar · `S` save the last second as a sample · `Q` quit.

## Log

`~/Library/Logs/Macap/stats.log` holds the current run; older runs are in `~/Library/Logs/Macap/logs/`. One `src` line per second:

- `in 30.0 fps`: new game pictures per second. `out 60.0 fps`: pictures shown, about 2 × in.
- `late` / `dropped`: in-between pictures that missed their refresh.
- `stages all pictures: engine p50 / p95` (RIFE) or `stages: scale … engine … stitch` (system modes): interpolation time per picture. RIFE over 25.5 ms means missed pictures.
- `skipped while busy so far N`: new game pictures Macap dropped because interpolation was still busy. If it grows, pick a faster mode. If it stays 0 while `in` is under 30, the game itself drops frames.
- `rife check: orig BGRA r g b`: mean picture colour. Flat values under 20 mean a black picture.
- Passthrough lines say `pass-through` and show the signal rate (a 30 fps game on a 60 Hz signal reads 60).

## Troubleshooting

| Symptom in the log | Cause | Fix |
|---|---|---|
| BLACK PICTURE bins, `in` about 30 | The card gets no game picture | PS5 awake? HDMI in **HDMI IN**? HDCP off? 60 Hz, no HDR/VRR/120 Hz? |
| `no matching video device` | macOS does not see the card | Replug USB-C at both ends, try another port, no hub. `system_profiler SPCameraDataType` must list the card. |
| `capture device lost` | USB link dropped | Same as above; Macap reconnects by itself every 1.5 s. |
| `in` 25–29 and `skipped while busy` stays 0 | The game itself drops below 30 fps (GTA V on PS5 goes to 26–28) | Nothing to fix in Macap. |
| `skipped while busy` grows | Interpolation too slow for the mode | One step faster mode (Sharp → Balanced → Fast). |
| `out` far below 2 × in, engine over 25.5 ms | GPU too slow for the setting | One step faster mode or lower resolution. Close GPU-heavy apps (local LLMs, renders). |
| Slowdown over time: engine p50 climbs by 5+ ms over hours | Fixed in 1.0.2 | Update with `scripts/install.sh`. If it still climbs, switching mode (`1` then `3`) resets it; report the log. |
| Ghost copies of the compass when turning | Fixed in 1.0.3 | Update. |
| Torn, speckled fences or grass when turning (1.0.3) | A HUD check in 1.0.3 | Fixed in 1.0.4; update. |
| Characters torn or smeared when the camera turns fast | RIFE cannot follow large motion | On macOS 26+, update to 1.0.4: the system interpolation keeps characters whole. |
| "Macap quit unexpectedly" after clicking the window's close button | 1.0.0–1.0.4 freed the window on close, then used it while quitting | Fixed in 1.0.5; update. Quitting with ⌘Q did not crash. |
