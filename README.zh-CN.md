# Macap

[English](README.md) · **简体中文**

[![爱发电](https://img.shields.io/badge/%E7%88%B1%E5%8F%91%E7%94%B5-%E8%AF%B7%E6%88%91%E5%96%9D%E6%9D%AF%E5%92%96%E5%95%A1-946CE6?style=for-the-badge)](https://afdian.com/item/7710bd38e87e11f1b59e5254001e7c00) [![Ko-fi](https://img.shields.io/badge/Ko--fi-%E8%AF%B7%E6%88%91%E5%96%9D%E6%9D%AF%E5%92%96%E5%95%A1-FF5E5B?style=for-the-badge&logo=ko-fi&logoColor=white)](https://ko-fi.com/m2cha4l)

用 Mac 的显卡把 PS5 的 30 帧画面实时补到 60 帧。画面从 HDMI 采集卡读入，不走网络串流，也不录屏。界面支持英语、简体中文、印地语、西班牙语、阿拉伯语、法语和日语。

https://github.com/user-attachments/assets/f1690237-433f-407e-ae71-cc448c58586e

## 下载安装

1. 从[最新版本](https://github.com/M2cha4l/Macap/releases/latest)下载 `.dmg`，打开后把 Macap.app 拖进「应用程序」。
2. 打开 Macap。Macap 没有经过 Apple 公证，所以 macOS 第一次会提示无法验证开发者。点「完成」，打开 系统设置 › 隐私与安全性，滚到「安全性」，点「仍要打开」并确认。只需要做一次。
3. 允许摄像头和麦克风权限。
4. 先退出占用显卡或 CPU 的应用（游戏、视频、本地 AI 模型），再按 `B` 测速。约 3 秒后弹窗给出这台 Mac 能稳定运行的档位和分辨率，可以直接应用。macOS 26 上的 M1 Pro 会选均衡 + 2K。

![Macap 设置界面](docs/settings-zh.jpg)

**更新**：Macap 在启动时（一小时内最多一次）和运行期间每天一次，到 GitHub 检查新版本。每次只向 `api.github.com` 发一个请求，不发送任何关于你或这台 Mac 的数据。有新版本时，Macap 会弹窗问是否更新：点「更新」会下载新版本、校验签名、替换 Macap.app 并打开新版本，设置和权限都会保留。全屏玩游戏时，这个弹窗会等到画面停下再出现。点「跳过这个版本」后不会再提示这个版本，但 帮助 › 检查更新… 仍然可以安装。要关掉检查，取消勾选 帮助 › 自动检查更新。

### 让 AI 帮你安装和调设置

仓库里附带一个 AI skill：[`skills/macap`](skills/macap/SKILL.md)。AI 会安装最新版本、校验下载文件，再根据 Macap 的日志调整档位和分辨率。它不会使用管理员权限。macOS 的权限弹窗和 PS5 的设置仍然由你自己操作。

- 任何 AI 工具（Claude Code、Codex、Cursor 等）：把下面这句话发给它。
  > 阅读 https://github.com/M2cha4l/Macap/blob/main/skills/macap/SKILL.md ，按里面的步骤安装 Macap，并为我的 Mac 调好设置。
- 想在 Claude Code 里长期使用：运行一次下面的命令，之后直接让 Claude Code 安装或调整 Macap。
  ```bash
  git clone --depth 1 https://github.com/M2cha4l/Macap /tmp/Macap && mkdir -p ~/.claude/skills && cp -R /tmp/Macap/skills/macap ~/.claude/skills/
  ```

## 准备

1. Mac：Apple Silicon（M1 到 M5），macOS 26 或更新。所有 Apple Silicon Mac 都能升级到 macOS 26。macOS 14–25 请用 [Macap 1.0.6](https://github.com/M2cha4l/Macap/releases/tag/v1.0.6)，这是支持它们的最后一个版本。
2. PS5 设置（设一次即可）：
   - 关闭 HDCP（设定 › 系统 › HDMI）。不关会黑屏。
   - 关闭 HDR、VRR 和 120Hz 输出。
   - 分辨率设为 2160p 或 1080p，60Hz。Macap 可以自己把 4K 缩到 2K。
   - 声音输出设为线性 PCM。
3. 免驱 UVC 采集卡：
   - 4K 或 2K：选支持 NV12 无压缩的 USB 3.0（5 Gbps）或 USB 3.2（10 Gbps）卡。
   - 1080p：普通 USB 3.0 1080p60 卡即可。
4. 接线：PS5 → 采集卡 HDMI IN；采集卡 USB-C → Mac（直插，不经过扩展坞）；Mac HDMI → 电视或显示器。

## 不在家时：PS Remote Play

没有采集卡时，Macap 可以改为补 PS Remote Play 窗口的画面。这个输入是新加的，还没有用真实的遥控游戏测试过。

1. 打开 PS Remote Play，连上 PS5。
2. 在 Macap 里选 输入 › PS Remote Play 窗口。输入设为「自动」且没插采集卡时，Macap 会自己选这个窗口。
3. 第一次使用时，在系统设置里允许 Macap「屏幕录制」。

注意：遥控游戏最高 1080p，而且是压缩过的视频流，画质和延迟都不如采集卡。声音由 PS Remote Play 播放，会比画面早大约 80 ms。

## 补帧档位

Macap 用 macOS 26 自带的补帧（VideoToolbox）。镜头快速转动时，它能保持人物完整，快速移动的背景会稍微模糊，类似运动模糊。系统补帧一次最多处理 1280×720，所以高档位会把画面切成几块分别补帧。

| 档位 | 按键 | 做法 | 补帧分辨率 |
|---|---|---|---|
| 直通 | `1` | 不补帧，直接显示采集画面。 | – |
| 快速 | `2` | 整幅画面缩到 1280×720 以内补帧。 | 1280×720 |
| 均衡 | `3` | 分 4 块，每块 1280×720。默认档。 | 2496×1404 |
| 清晰 | `4` | 分 9 块，每块 960×540。 | 2752×1548 |
| 画质 | `5` | 分 9 块，每块 1120×632。 | 3200×1800 |

稳定 60 帧需要每张画面约 33 ms 内补完。M1 Pro、2K 分辨率实测：

| 档位 | 每张耗时 | 结果 |
|---|---|---|
| 快速 | 约 15 ms | 60 帧 |
| 均衡 | 22–24 ms，复杂画面最多 45 ms | 60 帧；两张画面的缓冲吸收偶尔的超时 |
| 清晰 | 约 34 ms | 太慢：每秒约跳过 4 张画面 |
| 画质 | 未测 | – |

按 `B` 找出这台 Mac 能用的最高档位。测速把每个档位依次测一遍，总共约 3 秒，然后选每张不超过 31 ms 的最高档位。33 ms 里剩下的时间留给采集和显示。应用之后按 `H` 看状态条：帧率要保持在 60 附近。

## 按键

| 按键 | 作用 |
|---|---|
| `P` | 显示或隐藏设置。没有画面时设置一直显示。`←` `→` 选择，`↑` `↓` 改值，`Return` 确定，`Esc` 返回 |
| `F` / `⌘F` / 双击画面 | 全屏或窗口 |
| 右键 / `M` | 弹出菜单 |
| `B` | 测速：找出这台 Mac 能稳定运行的档位和分辨率 |
| `1`–`5` | 直通、快速、均衡、清晰、画质 |
| `X` | MetalFX 开关 |
| `U` | USB 直读开关（10 Gbps 卡，需要先在菜单里安装组件） |
| `H` | 状态条：帧率、延迟、丢帧 |
| `S` | 保存最近 1 秒画面 |
| `Esc` | 先关设置，再退出全屏 |
| `Q` / `⌘Q` | 退出 |

画面上动一下鼠标，右下角会出现设置按钮。

语言在菜单栏 Macap › 语言 里切换，默认跟随系统语言。中英文以外的译文由 AI 翻译，欢迎母语用户提交修改：改 `Resources/<语言>.lproj/Localizable.strings`，再运行 `tools/i18n_check.py` 检查。

## 从源码构建

需要 Xcode 命令行工具。着色器在运行时编译，不需要 Xcode。

```sh
./build.sh                  # 构建 Macap.app
./tools/package_dmg.sh      # 干净构建、自检、打包 .dmg
```

回放回归测试需要保存过的样本（游戏中按 `S`），只在本机运行。它用全部四种模式回放 `tests/golden/clips.txt` 里的片段，把每张生成的画面与 `~/Library/Application Support/Macap/golden` 里认可过的基线逐字节比较：

```sh
tools/golden.sh baseline    # 第一次：把当前画面存为基线
tools/golden.sh check       # 改动之后：完全相同则退出 0，否则生成新旧并排对比的网页
tools/golden.sh accept      # 看过那个网页、新画面不差于旧画面之后
```

一次检查约 45 秒。基线存在时，`tools/release.sh` 会在打包前运行它。

## 已知限制

- 只适合 30 帧游戏。60 帧游戏按 `1` 用直通。
- 补帧大约增加 70–90 ms 延迟。手柄用有线连接 PS5 会更跟手。
- 镜头快速转动时，补出来的画面里快速移动的背景会模糊。
- 有些游戏在复杂场景会掉到 30 帧以下（PS5 上的 GTA V 会到 26–28 帧）。Macap 按收到的画面翻倍，所以输出也会跟着降。
- 后台有占满显卡的任务（本地大模型、渲染）时，补帧会超时掉帧。

## 致谢

Macap 基于 GD古仔 的 CaptureInterp v1.0.0 开发（MIT 许可）。采集、补帧调度和 USB 直读来自 CaptureInterp；界面、档位、多语言和多项修复是 Macap 新加的。

## 许可

本仓库代码采用 MIT 许可（`LICENSE`）。1.0.6 及之前的版本还附带 RIFE（rife-metal、OpenDuckFrame、Practical-RIFE），见 `THIRD_PARTY_NOTICES.md`。
