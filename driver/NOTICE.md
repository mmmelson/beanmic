# 录音豆麦克风驱动（BeanMicDriver.driver）

这个驱动是 [BlackHole](https://github.com/ExistentialAudio/BlackHole) 的修改版，
按 **GNU General Public License v3.0** 分发（许可全文见同目录的 `LICENSE`）。

BeanMic 应用本身是 Apache-2.0，与本驱动是两个独立的程序：应用通过系统的 Core Audio 接口
把声音写给驱动，不链接驱动的任何代码。

## 来源

- 上游：ExistentialAudio/BlackHole
- 版本：v0.7.1，commit `fd80bb03a7e64de91f95698acff67168d28ab195`
- 源文件：`BlackHole/BlackHole.c`，SHA-256 `331639aa14a0d6e9ba2e1c95328aa747a1fd14b606b615e653ee3c43e9a4743b`

本仓库不包含 BlackHole 的源码。`scripts/build-driver.sh` 在构建时下载上面这个固定版本、
核对哈希，然后在本机编译。要拿到与这个驱动对应的完整源码，下载上游该 commit 的
`BlackHole/BlackHole.c`，再按下面两条改动处理即可；构建脚本就是完整的构建说明。

## 相对上游的改动

1. **源码改动（一处替换，共两行）**：设备的传输类型从 `kAudioDeviceTransportTypeVirtual`
   改成 `kAudioDeviceTransportTypeUnknown`。Chromium 系应用会给 Virtual 类型的设备名加
   “(Virtual)” 后缀，个别应用还会把这样的设备从麦克风列表里过滤掉。
2. **编译期宏**（上游源码本来就支持，见 `scripts/build-driver.sh` 里的 `-D` 参数）：
   - 驱动名 `BeanMic`，设备 UID 为 `BeanMic_UID`（可见的麦克风）和 `BeanMic_2_UID`（隐藏的输出镜像）
   - 设备 1 只有输入、对外可见；设备 2 只有输出、隐藏
   - 只支持 48 kHz、2 声道
   - 关闭音量控制；可以设为系统默认输入，不能设为系统提示音设备
   - 默认不出现在系统里（`kBox_Aquired=false`），由 BeanMic 应用在录音豆可用时打开

## 商标

“BlackHole” 是 Existential Audio Inc. 的商标。本驱动不是 BlackHole 的官方版本，
对外的设备名不使用该名称。
