# BeanMic (menu bar edition)

**Use an Anker soundcore Work (D3200, including the China-market Feishu "AI Recording Bean") as an ordinary microphone on your Mac** — selectable in Feishu/Lark meetings, dictation tools, browsers, or any other app — while still using the side button for stand-alone recordings.

[中文说明（完整）](README.zh-CN.md)

This is a fork of [forrestchang/beanmic](https://github.com/forrestchang/beanmic). The Bluetooth protocol layer (OpenBeanKit) is upstream's; the app itself was rewritten around three ideas:

- **A real system microphone.** A bundled audio driver (a modified BlackHole) shows up as "录音豆麦克风". No separate BlackHole install, no "(Virtual)" suffix, no hotkey emulation, no Accessibility permission.
- **On demand.** The recorder starts capturing when an app opens the microphone and stops when the app closes it; the temporary recording this creates is deleted from the device afterwards.
- **Your own recordings are never touched.** A recording started with the side button is never stopped or deleted by the Mac. A temporary capture is deleted only when the whole chain of evidence is intact (the Mac sent the start, the recorder was idle before, the recorder announced a new file, the link never dropped, no foreign record event occurred, the Mac sent the stop, and the file on the device matches the session's duration and timestamps). Anything ambiguous is kept.

It only ever talks to the one recorder you confirmed in the menu (identified by serial number, checked before anything else is sent), and it disconnects on its own when the recorder holds new recordings and no app is using the microphone, so the phone app can sync them, reconnecting as soon as an app wants the microphone again.

Everything lives in the menu bar; there is no main window.

## Install

Requires macOS 14+ and the Command Line Tools (full Xcode is not needed).

```bash
git clone https://github.com/mmmelson/beanmic.git
```

```bash
cd beanmic && scripts/build-app.sh --open
```

Then: allow Bluetooth, pick your recorder in the menu (once), choose "安装「录音豆麦克风」…" (one admin prompt), leave apps on "system default" (while the recorder is connected, BeanMic makes "录音豆麦克风" the system default input and hands the previous one back when it goes out of range), and run the one-minute "侧键检查…" (side-button check) once. The interface is in Simplified Chinese; see the [Chinese README](README.zh-CN.md) for the full guide, verified-on-hardware status, limitations and troubleshooting.

## Development

```bash
scripts/test.sh
```

```bash
scripts/test-driver.sh
```

`scripts/test.sh` wraps `swift test` so Swift Testing is found on machines with only the Command Line Tools.

## License

The app is [Apache-2.0](LICENSE); see [NOTICE](NOTICE). The bundled microphone driver is a modified BlackHole, distributed under GPL-3.0 as a separate program; see [driver/NOTICE.md](driver/NOTICE.md).

Not affiliated with Anker Innovations or Feishu/Lark.
