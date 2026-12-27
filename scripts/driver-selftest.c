// SPDX-License-Identifier: Apache-2.0
//
// 不安装也能检查驱动：把编好的 BeanMicDriver.driver 直接加载进本进程，用一个假的宿主
// 调它的 AudioServerPlugIn 接口，核对设备名、UID、可见性、传输类型，并走一遍
// 「写到隐藏输出 → 从麦克风读出来」的回环。
//
// 用法：scripts/test-driver.sh（会先编译本文件）

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <string.h>

enum {
    kBox = 2,
    kMic = 3,
    kMicInputStream = 4,
    kMirrorOutputStream = 7,
    kMirror = 12,
};

static int gFailures = 0;
static CFPropertyListRef gStoredAcquired = NULL;

#define CHECK(cond, ...) do { \
    if (cond) { printf("  ok    "); } else { printf("  FAIL  "); gFailures++; } \
    printf(__VA_ARGS__); printf("\n"); } while (0)

// —— 假宿主 ——
static OSStatus Host_PropertiesChanged(AudioServerPlugInHostRef h, AudioObjectID o, UInt32 n,
                                       const AudioObjectPropertyAddress a[]) { return 0; }
static OSStatus Host_CopyFromStorage(AudioServerPlugInHostRef h, CFStringRef key, CFPropertyListRef* out) {
    *out = NULL; return 0;
}
static OSStatus Host_WriteToStorage(AudioServerPlugInHostRef h, CFStringRef key, CFPropertyListRef data) {
    if (CFStringCompare(key, CFSTR("box acquired"), 0) == kCFCompareEqualTo) {
        if (gStoredAcquired) CFRelease(gStoredAcquired);
        gStoredAcquired = CFRetain(data);
    }
    return 0;
}
static OSStatus Host_DeleteFromStorage(AudioServerPlugInHostRef h, CFStringRef key) { return 0; }
static OSStatus Host_RequestDeviceConfigurationChange(AudioServerPlugInHostRef h, AudioObjectID d,
                                                      UInt64 action, void* info) { return 0; }
static const AudioServerPlugInHostInterface gHost = {
    Host_PropertiesChanged, Host_CopyFromStorage, Host_WriteToStorage,
    Host_DeleteFromStorage, Host_RequestDeviceConfigurationChange,
};

static AudioServerPlugInDriverRef gDriver;

static OSStatus getData(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope,
                        UInt32 size, void* out, UInt32* used) {
    AudioObjectPropertyAddress addr = { sel, scope, kAudioObjectPropertyElementMain };
    UInt32 dummy = 0;
    return (*gDriver)->GetPropertyData(gDriver, obj, 0, &addr, 0, NULL, size, used ? used : &dummy, out);
}

static UInt32 getU32(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope) {
    UInt32 v = 0xFFFFFFFF;
    getData(obj, sel, scope, sizeof(v), &v, NULL);
    return v;
}

static int stringEquals(AudioObjectID obj, AudioObjectPropertySelector sel, const char* utf8) {
    CFStringRef s = NULL;
    if (getData(obj, sel, kAudioObjectPropertyScopeGlobal, sizeof(s), &s, NULL) != 0 || s == NULL) return 0;
    CFStringRef want = CFStringCreateWithCString(NULL, utf8, kCFStringEncodingUTF8);
    int same = CFStringCompare(s, want, 0) == kCFCompareEqualTo;
    CFRelease(want);
    CFRelease(s);
    return same;
}

static UInt32 deviceCount(void) {
    AudioObjectID ids[8];
    UInt32 used = 0;
    if (getData(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal,
                sizeof(ids), ids, &used) != 0) return 0xFFFFFFFF;
    return used / sizeof(AudioObjectID);
}

static UInt32 streamCount(AudioObjectID dev, AudioObjectPropertyScope scope) {
    AudioObjectID ids[8];
    UInt32 used = 0;
    if (getData(dev, kAudioDevicePropertyStreams, scope, sizeof(ids), ids, &used) != 0) return 0xFFFFFFFF;
    return used / sizeof(AudioObjectID);
}

static OSStatus setAcquired(UInt32 on) {
    AudioObjectPropertyAddress addr = { kAudioBoxPropertyAcquired, kAudioObjectPropertyScopeGlobal,
                                        kAudioObjectPropertyElementMain };
    return (*gDriver)->SetPropertyData(gDriver, kBox, 0, &addr, 0, NULL, sizeof(on), &on);
}

int main(int argc, char** argv) {
    if (argc < 2) { fprintf(stderr, "用法：driver-selftest <BeanMicDriver.driver>\n"); return 2; }

    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8*)argv[1], (CFIndex)strlen(argv[1]), true);
    CFBundleRef bundle = CFBundleCreate(NULL, url);
    if (!bundle) { fprintf(stderr, "打不开驱动包 %s\n", argv[1]); return 2; }
    void* (*create)(CFAllocatorRef, CFUUIDRef) =
        (void* (*)(CFAllocatorRef, CFUUIDRef))CFBundleGetFunctionPointerForName(bundle, CFSTR("BlackHole_Create"));
    if (!create) { fprintf(stderr, "驱动里没有工厂函数\n"); return 2; }
    gDriver = (AudioServerPlugInDriverRef)create(NULL, kAudioServerPlugInTypeUUID);
    if (!gDriver) { fprintf(stderr, "工厂函数没有返回驱动\n"); return 2; }
    CHECK((*gDriver)->Initialize(gDriver, &gHost) == 0, "驱动初始化");

    printf("显隐开关\n");
    CHECK(getU32(kBox, kAudioBoxPropertyAcquired, kAudioObjectPropertyScopeGlobal) == 0, "默认不对外出现");
    CHECK(deviceCount() == 0, "未打开时设备列表为空");
    CHECK(setAcquired(1) == 0, "打开开关");
    CHECK(deviceCount() == 2, "打开后出现 2 个设备");

    printf("麦克风（对外可见）\n");
    CHECK(stringEquals(kMic, kAudioObjectPropertyName, "录音豆麦克风"), "名称是「录音豆麦克风」");
    CHECK(stringEquals(kMic, kAudioDevicePropertyDeviceUID, "BeanMic_UID"), "UID 是 BeanMic_UID");
    CHECK(getU32(kMic, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal) == kAudioDeviceTransportTypeUnknown,
          "传输类型不是 Virtual");
    CHECK(getU32(kMic, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal) == 0, "不隐藏");
    CHECK(streamCount(kMic, kAudioObjectPropertyScopeInput) == 1, "有 1 路输入");
    CHECK(streamCount(kMic, kAudioObjectPropertyScopeOutput) == 0, "没有输出");
    CHECK(getU32(kMic, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput) == 1,
          "可以设为系统默认输入");
    Float64 rate = 0;
    getData(kMic, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, sizeof(rate), &rate, NULL);
    CHECK(rate == 48000.0, "采样率 48 kHz");
    AudioValueRange ranges[16];
    UInt32 used = 0;
    getData(kMic, kAudioDevicePropertyAvailableNominalSampleRates, kAudioObjectPropertyScopeGlobal, sizeof(ranges), ranges, &used);
    CHECK(used == sizeof(AudioValueRange) && ranges[0].mMinimum == 48000.0, "只支持 48 kHz");

    printf("输出镜像（隐藏）\n");
    CHECK(stringEquals(kMirror, kAudioDevicePropertyDeviceUID, "BeanMic_2_UID"), "UID 是 BeanMic_2_UID");
    CHECK(getU32(kMirror, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal) == 1, "隐藏");
    CHECK(streamCount(kMirror, kAudioObjectPropertyScopeOutput) == 1, "有 1 路输出");
    CHECK(streamCount(kMirror, kAudioObjectPropertyScopeInput) == 0, "没有输入");

    printf("回环（写到镜像 → 从麦克风读出）\n");
    enum { frames = 512, channels = 2 };
    static Float32 written[frames * channels], readBack[frames * channels];
    for (int i = 0; i < frames * channels; i++) written[i] = (Float32)((i % 97) - 48) / 64.0f;
    CHECK((*gDriver)->StartIO(gDriver, kMirror, 1) == 0, "镜像开始 IO");
    CHECK((*gDriver)->StartIO(gDriver, kMic, 2) == 0, "麦克风开始 IO");
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    cycle.mNominalIOBufferFrameSize = frames;
    cycle.mCurrentTime.mSampleTime = 48000;
    cycle.mOutputTime.mSampleTime = 48000;
    cycle.mInputTime.mSampleTime = 48000;
    CHECK((*gDriver)->DoIOOperation(gDriver, kMirror, kMirrorOutputStream, 1, kAudioServerPlugInIOOperationWriteMix,
                                    frames, &cycle, written, NULL) == 0, "写入");
    memset(readBack, 0x7F, sizeof(readBack));
    CHECK((*gDriver)->DoIOOperation(gDriver, kMic, kMicInputStream, 2, kAudioServerPlugInIOOperationReadInput,
                                    frames, &cycle, readBack, NULL) == 0, "读出");
    CHECK(memcmp(written, readBack, sizeof(written)) == 0, "读到的和写入的逐样本一致（音量未被改动）");
    (*gDriver)->StopIO(gDriver, kMic, 2);
    (*gDriver)->StopIO(gDriver, kMirror, 1);

    printf("收起\n");
    CHECK(setAcquired(0) == 0, "关闭开关");
    CHECK(deviceCount() == 0, "关闭后设备列表为空");

    printf(gFailures == 0 ? "\n驱动自测全部通过\n" : "\n驱动自测有 %d 项失败\n", gFailures);
    return gFailures == 0 ? 0 : 1;
}
