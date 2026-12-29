<p align="center">
  <img src="docs/images/hero.png" width="320" alt="安克 AI 录音豆 soundcore Work，吸在充电盒上">
</p>

<h1 align="center">BeanMic</h1>

<p align="center">
  <b>把别在衣领上的安克 AI 录音豆，变成 Mac 的麦克风。</b><br>
  开会、听写随手就用；想线下录音，照旧按侧键。
</p>

<p align="center">
  <sub>为国行版的录音豆而做（和飞书合作的那一版）· 海外版 soundcore Work 没有验证过</sub>
</p>

<p align="center">
  <a href="https://github.com/mmmelson/beanmic/releases/latest/download/BeanMic.dmg"><img alt="下载 BeanMic" src="https://img.shields.io/badge/%E4%B8%8B%E8%BD%BD-BeanMic.dmg-111111?style=for-the-badge&logo=apple&logoColor=white"></a>
</p>

<p align="center">
  <img alt="macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white">
  <img alt="Swift 5.10" src="https://img.shields.io/badge/Swift-5.10-F05138?logo=swift&logoColor=white">
  <a href="LICENSE"><img alt="Apache-2.0" src="https://img.shields.io/badge/license-Apache--2.0-blue"></a>
</p>

<p align="center">
  <a href="#开始使用">开始使用</a> ·
  <a href="#它怎么做到的">它怎么做到的</a> ·
  <a href="docs/guide.zh-CN.md">完整使用说明</a> ·
  <a href="README.en.md">English</a>
</p>

---

录音豆（国行叫安克 AI 录音豆，和飞书合作；海外版叫 soundcore Work）本来是一支录音笔：别在衣领上，按一下侧键开始录，录完由手机上的飞书同步、转写。它离你的嘴最近，收音比笔记本自带的麦克风干净得多——可惜 Mac 不认它。

**BeanMic 让 Mac 认它。** 装好之后，系统里多了一只叫「录音豆麦克风」的设备。飞书会议、Zoom、Typeless 之类的听写工具、浏览器……任何能选麦克风的应用都能用。平时它只是菜单栏里的一颗小录音豆，你几乎感觉不到它在。

## 为什么是录音豆

这颗豆子的集成度已经很高了：收音、存储、电池、蓝牙都在一颗小小的机身里，收音效果也很棒。它恰好就是一只完美的领夹麦，可以完美替代大疆、Insta360 的一些麦克风产品。连上 Mac 以后，哪怕用气声小声说话，听写都能识别得很好。

## 亮点

<table>
<tr>
<td width="50%" valign="top">

### 🎙️ 一只真正的系统麦克风

自带音频驱动，不用另装 BlackHole，也不绑定任何一款应用。不模拟快捷键，不要辅助功能权限。录音豆连上时自动设为系统默认麦克风，各个应用选「跟随系统」就行。

</td>
<td width="50%" valign="top">

### ⚡️ 用时才录，用完就删

应用打开麦克风，录音豆开始收音；应用关掉麦克风，收音停止，这段临时录音核对无误后从录音豆上删掉。手机飞书里不会多出一堆听写碎片。

</td>
</tr>
<tr>
<td width="50%" valign="top">

### 🔴 你的录音，它不碰

按侧键录的线下录音，Mac 永远不停、不删。这时有应用要用麦克风，Mac 只在旁边听着。规则只有一条：**说不清是谁的，就当作是你的。**

</td>
<td width="50%" valign="top">

### 🍃 克制到只剩一个图标

没有主窗口，没有设置页。点开菜单，顶上是会动的立体充电盒和录音豆：没连上是淡灰的，连上的那一刻变成真实的颜色，一眼看出它在找、连上了还是正在收音。只连你认领的那一颗；录音豆上有新录音时主动让出蓝牙，让手机同步；录音豆不在身边，麦克风自动收起，系统换回原来的麦克风。

</td>
</tr>
</table>

## 一天里的样子

<img src="docs/images/wear.jpg" width="340" align="right" alt="录音豆别在衬衫前襟上">

- **09:30 打开飞书会议。** 录音豆开始收音，会议里用的就是它。菜单栏上的录音豆图标旁边多出两道声波。
- **10:15 会议结束。** 收音停止，Mac 核对文件后删掉这段临时录音。图标上的声波消失。
- **11:00 下楼和客户聊，按下侧键。** BeanMic 认出这是你的录音，一个字节也不碰。图标右下角多了一个圆点。
- **11:40 聊完，再按侧键停下。** 录音豆上有了新录音、Mac 这边又没人用麦克风：BeanMic 主动断开蓝牙，让手机上的飞书把它同步走。
- **14:00 打开听写工具写邮件。** 让给手机最多 30 分钟，这时它早已连回 Mac，打开就能用。
- **18:30 带着录音豆下班。** Mac 够不着它了，「录音豆麦克风」从系统里收起，默认麦克风换回你原来用的那个。

<br clear="right">

## 开始使用

需要 macOS 14 及以上，Apple 芯片和 Intel 都能用。下面几种方式任选一种。

### 下载安装包

[下载 BeanMic.dmg](https://github.com/mmmelson/beanmic/releases/latest/download/BeanMic.dmg)，打开后把 BeanMic 拖进「应用程序」。应用没有经过苹果公证，第一次打开会被系统拦一次：关掉提示，到「系统设置 › 隐私与安全性」里点 BeanMic 那一行的「仍要打开」。

### 用命令行安装

```bash
curl -fsSL https://raw.githubusercontent.com/mmmelson/beanmic/main/scripts/install.sh | bash
```

下载最新版、核对校验值、装进「应用程序」并打开。用命令行下载的不会被系统拦，不用点「仍要打开」；以后再运行一次就是升级。

### 从源码构建

需要 Command Line Tools（`xcode-select --install`），不需要完整的 Xcode。

```bash
git clone https://github.com/mmmelson/beanmic.git
```

```bash
cd beanmic && scripts/build-app.sh --open
```

编译应用和麦克风驱动，装到 `~/Applications` 并打开。

### 装好以后

系统问蓝牙权限时点「允许」，然后点菜单栏上的录音豆图标，在列表里点你的那一颗录音豆（只需要点这一次，之后附近别的录音豆它不连、不读、不碰；手机飞书正连着录音豆时 Mac 找不到它，先把手机飞书退出）。再点「安装『录音豆麦克风』…」，输入一次电脑密码。应用里的麦克风选「跟随系统」，飞书会议和多数听写工具默认就是。

有空再做一次菜单里的「侧键检查…」，约一分钟，弄清你这颗录音豆的固件在 Mac 收音时按侧键会怎样。

## 它怎么做到的

录音豆没有「只传声音、不存文件」的模式：Mac 想拿到声音，就得让它真的录一个文件，用完再停掉、删掉。所以整件事里最要紧的，是分清哪段录音是 Mac 临时开的、哪段是你的。

```mermaid
flowchart TD
    A["应用打开麦克风"] --> Q{"录音豆在录<br/>你的录音吗？"}
    Q -->|是，侧键在录| L["只旁听，不停也不删"]
    Q -->|否，空着| B["开始一段临时收音<br/>声音实时送进「录音豆麦克风」"]
    B --> D["应用关掉麦克风，结束收音"]
    D --> F{"证据链完整？"}
    F -->|是| G["删掉这段临时录音"]
    F -->|说不清| H["留着，当作是你的"]
```

Mac 只在整条证据链都在时才删：开始前录音豆空着、是 Mac 发的开始和结束、录音豆为这次新建了文件、期间蓝牙没断、没有别的录音动静，而且设备上那个文件的时长和起止时间都对得上。缺任何一环，录音就留在录音豆上——代价只是手机里多一条可以手动删掉的录音。

## 常见问题

<details>
<summary><b>会不会删掉我自己的录音？</b></summary>

不会。侧键录的录音 Mac 永远不停、不删；Mac 自己开的临时收音，证据链不完整也一律保留。收音过程中蓝牙断了、应用被强制退出、电脑突然断电，连回之后都按同样的规则处理：看得出是谁的就照办，看不出来的显示「需处理」，由你决定。

</details>

<details>
<summary><b>一直连着会不会很耗电？</b></summary>

连着待命时耗电很少：实测连着不用两个多小时，电量读数（一档 10%）没有变化。真正耗电的是收音——Mac 把它当麦克风用的时候，它就在录音。

</details>

<details>
<summary><b>一定要用 Typeless 或者飞书吗？</b></summary>

不用。它就是一只普通的系统麦克风，Zoom、Teams、微信、浏览器里的网页会议、任何听写工具都能选它。

</details>

<details>
<summary><b>手机上的飞书还能同步录音吗？</b></summary>

能。录音豆同一时间只和一台设备保持连接，所以录音豆上有新录音、Mac 这边又没人用麦克风时，BeanMic 会主动断开，让手机同步；有应用要用麦克风时再自动连回。录音豆上有新录音时，菜单里也会出现「让手机同步」，可以手动点。

</details>

<details>
<summary><b>延迟大吗？</b></summary>

说话到传进应用大约 0.3–0.5 秒，开会没问题，抢话会觉得慢半拍。应用刚打开麦克风时要等约 1.5 秒才有声音；常用「按住快捷键说一句」式听写的话，可以在菜单里打开「用完后保持待命」。

</details>

<details>
<summary><b>支持哪些录音豆和固件？</b></summary>

BeanMic 是为国行版的录音豆做的：和飞书合作、用飞书同步的那一版，型号 D3200，在固件 `04.92` 上实测过。海外版叫 soundcore Work，型号相同，但配的是 soundcore App 和 soundcore 账号，不是飞书；BeanMic 没有在海外版上验证过，能不能用不知道。

部分固件（如飞书版 `05.00`）需要绑定密钥认证，做法见[完整说明](docs/guide.zh-CN.md#需要绑定密钥的固件)。蓝牙协议是社区逆向出来的，不是官方接口，固件一升级就可能失效，所以不建议升级录音豆的固件。

</details>

更多细节——菜单栏图标的含义、侧键检查、「需处理」的录音、实测记录、已知限制和排查方法——都在[完整使用说明](docs/guide.zh-CN.md)里。

## 开发

```bash
scripts/test.sh
```

```bash
scripts/test-driver.sh
```

打下载用的安装包（Apple 芯片和 Intel 通用，输出到 `dist/BeanMic.dmg`）：

```bash
scripts/make-release.sh
```

代码结构和协议库的改动见[完整说明的「开发」一节](docs/guide.zh-CN.md#开发)。

## 致谢与声明

BeanMic 起步于 [forrestchang/beanmic](https://github.com/forrestchang/beanmic)：蓝牙协议库 OpenBeanKit 沿用自它，原出处是社区项目 [imraywang/openbean](https://github.com/imraywang/openbean)；菜单栏应用、按需收音、录音归属和虚拟麦克风部分是重写的。虚拟麦克风驱动基于 [BlackHole](https://github.com/ExistentialAudio/BlackHole) 修改。思路上还参考了 [mas-works/BeanMic](https://github.com/mas-works/BeanMic)、[Liluoq/beanmic](https://github.com/Liluoq/beanmic)、[lewangdev/aipassportmic](https://github.com/lewangdev/aipassportmic) 和 [tacshi/Soundcore](https://github.com/tacshi/Soundcore)。逐项说明见 [NOTICE](NOTICE)。

应用按 [Apache License 2.0](LICENSE) 授权。内置的麦克风驱动是 BlackHole 的修改版，按 GPL-3.0 作为独立程序分发，见 [driver/NOTICE.md](driver/NOTICE.md)。

本项目与安克创新、飞书没有关联，也没有得到它们的认可。菜单里的立体模型为了画得像实物，盒面上描了 soundcore 的标志，它是安克的商标。页面上的产品图片来自 [soundcore 官网](https://www.soundcore.com/products/d3200-soundcore-work-ai-voice-recorder)，版权归 Anker Innovations 所有，只用来说明本软件适用的硬件，不在 Apache-2.0 授权范围内。
