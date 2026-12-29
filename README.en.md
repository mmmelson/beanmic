<p align="center">
  <img src="docs/images/hero.png" width="280" alt="Anker soundcore Work AI voice recorder on its charging case">
</p>

<h1 align="center">BeanMic</h1>

<p align="center">
  <b>Turn the Anker soundcore Work clip-on recorder into a Mac microphone.</b><br>
  Use it in meetings and dictation; keep using the side button for stand-alone recordings.
</p>

<p align="center">
  <sub>Built for the mainland-China edition (the one that syncs through Feishu) · the international soundcore Work is untested</sub>
</p>

<p align="center">
  <a href="https://github.com/mmmelson/beanmic/releases/latest/download/BeanMic.dmg"><img alt="Download BeanMic" src="https://img.shields.io/badge/Download-BeanMic.dmg-111111?style=for-the-badge&logo=apple&logoColor=white"></a>
</p>

<p align="center">
  <a href="README.md">中文</a> ·
  <a href="docs/guide.zh-CN.md">Full guide (Chinese)</a>
</p>

---

BeanMic is a menu bar app built for the mainland-China edition of the Anker soundcore Work (D3200), sold there as 安克 AI 录音豆 ("AI Recording Bean") and synced through Feishu. It has only been tested on that edition (firmware 04.92). The international soundcore Work pairs with the soundcore app and a soundcore account instead of Feishu; BeanMic has not been tested on it and may not work. It adds a microphone called "录音豆麦克风" to macOS, selectable in Feishu/Lark meetings, Zoom, dictation tools, browsers or any other app.

- **A real system microphone.** A bundled audio driver (a modified BlackHole) shows up as an ordinary input device. No separate BlackHole install, no "(Virtual)" suffix, no hotkey emulation, no Accessibility permission. While the recorder is connected it becomes the system default input; the previous default is handed back when the recorder goes out of range.
- **On demand.** The recorder starts capturing when an app opens the microphone and stops when the app closes it; the temporary recording this creates is deleted from the device afterwards.
- **Your own recordings are never touched.** A recording started with the side button is never stopped or deleted by the Mac. A temporary capture is deleted only when the whole chain of evidence is intact (the Mac sent the start, the recorder was idle before, the recorder announced a new file, the link never dropped, no foreign record event occurred, the Mac sent the stop, and the file on the device matches the session's duration and timestamps). Anything ambiguous is kept.
- **Why this recorder.** It is already a highly integrated device (capture, storage, battery and Bluetooth in one small body) and it sounds great. It happens to be a perfect lavalier mic, good enough to replace some of the clip-on microphones from DJI and Insta360. Once connected, even whispered speech is transcribed well by dictation tools.
- **Quiet.** It only talks to the one recorder you confirmed in the menu (identified by serial number, checked before anything else is sent). It steps aside so the phone app can sync new recordings, and reconnects as soon as an app wants the microphone again. There is no main window.

## Getting started

macOS 14 or later, Apple silicon or Intel. Pick any one of these.

### Download

[Download BeanMic.dmg](https://github.com/mmmelson/beanmic/releases/latest/download/BeanMic.dmg), open it and drag BeanMic into Applications. The app is not notarized by Apple, so the first launch is blocked once: dismiss the dialog (do not move it to the Trash), then click "Open Anyway" next to BeanMic in System Settings › Privacy & Security.

### Command line

```bash
curl -fsSL https://raw.githubusercontent.com/mmmelson/beanmic/main/scripts/install.sh | bash
```

Downloads the latest release, checks its SHA-256, installs it into Applications and opens it. Files downloaded this way are not quarantined, so there is no "Open Anyway" step. Run it again to upgrade.

### Build from source

Command Line Tools only, no full Xcode.

```bash
git clone https://github.com/mmmelson/beanmic.git
```

```bash
cd beanmic && scripts/build-app.sh --open
```

### After installing

Allow Bluetooth, pick your recorder in the menu (once), choose "安装「录音豆麦克风」…" (one admin prompt), and leave apps on "system default". Running the one-minute "侧键检查…" (side-button check) once is recommended. The interface is in Simplified Chinese; the [full guide](docs/guide.zh-CN.md) covers hardware-verified status, limitations and troubleshooting.

## Development

```bash
scripts/test.sh
```

```bash
scripts/test-driver.sh
```

`scripts/test.sh` wraps `swift test` so Swift Testing is found on machines with only the Command Line Tools.

## Credits and license

BeanMic started from [forrestchang/beanmic](https://github.com/forrestchang/beanmic). Its Bluetooth protocol library, OpenBeanKit, comes from the community project [imraywang/openbean](https://github.com/imraywang/openbean) (reverse-engineered, not an official API); the app itself was rewritten. See [NOTICE](NOTICE) for details.

The app is [Apache-2.0](LICENSE). The bundled microphone driver is a modified BlackHole, distributed under GPL-3.0 as a separate program; see [driver/NOTICE.md](driver/NOTICE.md).

Not affiliated with or endorsed by Anker Innovations or Feishu/Lark. The product images are from [soundcore.com](https://www.soundcore.com/products/d3200-soundcore-work-ai-voice-recorder), © Anker Innovations, used only to identify the supported hardware, and are not covered by the Apache-2.0 licence.
