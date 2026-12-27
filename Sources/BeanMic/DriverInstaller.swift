// SPDX-License-Identifier: Apache-2.0
//
// 安装流程参考了 lewangdev/aipassportmic 的 DriverInstaller（Apache-2.0）。

import Foundation

/// 安装 / 更新 / 卸载应用内置的「录音豆麦克风」驱动。
///
/// Core Audio 只从 /Library/Audio/Plug-Ins/HAL 加载驱动，这个目录属于 root，
/// 所以需要一次管理员授权（系统自己的密码 / Touch ID 弹窗），之后重启音频服务让设备出现。
enum DriverInstaller {
    static let bundleName = "BeanMicDriver.driver"
    static let executablePath = "Contents/MacOS/BeanMicDriver"
    static let halDirectory = "/Library/Audio/Plug-Ins/HAL"
    static var installedURL: URL { URL(fileURLWithPath: halDirectory).appendingPathComponent(bundleName) }

    static var bundledURL: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent(bundleName),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    enum Status: Equatable {
        /// 开发时直接运行可执行文件，应用包里没有带驱动
        case notBundled
        case notInstalled
        /// 装着的和应用里带的不是同一版
        case outdated
        /// 文件在，但系统还没加载（刚装完音频服务没重启成功，或被系统拒绝）
        case installedNotLoaded
        case ready
    }

    static var status: Status {
        let installed = FileManager.default.fileExists(atPath: installedURL.path)
        guard let bundled = bundledURL else {
            // 没带驱动也可能以前装过：能用就用
            return installed && VirtualMic.isLoaded ? .ready : .notBundled
        }
        guard installed else { return .notInstalled }
        let mine = try? Data(contentsOf: bundled.appendingPathComponent(executablePath))
        let theirs = try? Data(contentsOf: installedURL.appendingPathComponent(executablePath))
        guard mine != nil, mine == theirs else { return .outdated }
        return VirtualMic.isLoaded ? .ready : .installedNotLoaded
    }

    /// 弹出管理员授权并安装。`completion` 在主线程回调，参数是错误说明（nil 表示成功，"" 表示用户取消）。
    static func install(completion: @escaping @MainActor (String?) -> Void) {
        guard let source = bundledURL else {
            Task { @MainActor in completion("应用里没有带驱动，请用 scripts/build-app.sh 重新打包") }
            return
        }
        let destination = installedURL.path
        let script = [
            "set -e",
            "mkdir -p \(quoted(halDirectory))",
            "rm -rf \(quoted(destination))",
            "cp -R \(quoted(source.path)) \(quoted(halDirectory))/",
            "chown -R root:wheel \(quoted(destination))",
            "chmod -R go-w \(quoted(destination))",
            "xattr -dr com.apple.quarantine \(quoted(destination)) 2>/dev/null || true",
            restartAudio,
        ].joined(separator: "; ")
        runPrivileged(script,
                      prompt: "BeanMic 要安装「\(VirtualMic.displayName)」。安装时电脑上正在播放的声音会中断一两秒。",
                      completion: completion)
    }

    static func uninstall(completion: @escaping @MainActor (String?) -> Void) {
        runPrivileged("rm -rf \(quoted(installedURL.path)); \(restartAudio)",
                      prompt: "BeanMic 要移除「\(VirtualMic.displayName)」。电脑上正在播放的声音会中断一两秒。",
                      completion: completion)
    }

    /// 新系统上 kickstart 可能被拒绝，退回 killall；音频服务由系统自动拉起
    private static let restartAudio =
        "(launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null || killall coreaudiod 2>/dev/null || true)"

    private static func quoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptLiteral(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func runPrivileged(_ shell: String, prompt: String,
                                      completion: @escaping @MainActor (String?) -> Void) {
        let source = "do shell script \(appleScriptLiteral(shell)) with prompt \(appleScriptLiteral(prompt)) with administrator privileges"
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", source]
            let errorPipe = Pipe()
            process.standardError = errorPipe
            process.standardOutput = Pipe()
            var message: String?
            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    let raw = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    if raw.contains("-128") {
                        message = "" // 用户点了取消
                    } else {
                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        message = trimmed.isEmpty ? "授权脚本退出码 \(process.terminationStatus)" : trimmed
                    }
                }
            } catch {
                message = error.localizedDescription
            }
            let result = message
            Task { @MainActor in completion(result) }
        }
    }
}
