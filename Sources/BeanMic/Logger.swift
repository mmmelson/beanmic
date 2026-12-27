// SPDX-License-Identifier: Apache-2.0

import Foundation

enum Log {
    /// ~/Library/Logs/BeanMic/BeanMic.log
    static let fileURL: URL = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/BeanMic", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("BeanMic.log")
    }()

    private static let q = DispatchQueue(label: "beanmic.log")
    private static let fmt: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    /// 启动时调用一次：日志超过 2 MB 就把旧的挪成 .1，只留一份
    static func rotateIfNeeded() {
        q.sync {
            let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
            guard size > 2_000_000 else { return }
            let old = fileURL.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: fileURL, to: old)
        }
    }

    static func write(_ message: String) {
        let line = "[\(fmt.string(from: Date()))] \(message)\n"
        q.async {
            guard let data = line.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: fileURL.path),
               let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }
}

/// 应用自己的数据目录：~/Library/Application Support/BeanMic
enum AppSupport {
    static let dir: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BeanMic", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static var journalURL: URL { dir.appendingPathComponent("journal.json") }
    /// 认领的那一颗录音豆
    static var deviceURL: URL { dir.appendingPathComponent("device.json") }
    /// 旧版本留下的「上次连的系统标识」。现在只在没有认领记录时当线索读一次
    static var lastDeviceURL: URL { dir.appendingPathComponent("last-device.txt") }
}
