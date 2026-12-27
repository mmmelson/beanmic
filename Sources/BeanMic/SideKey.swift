// SPDX-License-Identifier: Apache-2.0

import Foundation

// MARK: - 收音中按下侧键，这台录音豆怎么反应
//
// 各固件不一样，而这决定了「Mac 正用它收音时想顺手线下录一段」可不可靠。
// 「侧键检查」不另起一套流程：它就是一次普通的临时收音，中途请你按一下侧键，
// 然后看平时那套归属逻辑看到了什么。这样检查出来的就是平时真实会发生的事，
// 断线、超时、退出也都走平时那条已经反复核对过的收尾路。

/// 由「侧键检查」实测得到
enum SideKeyBehavior: String {
    /// 还没检查过
    case unknown
    /// 按下会通知 Mac，录音接着录：Mac 立刻知道这段录音归你
    case announces
    /// 按下没有任何反应：Mac 察觉不到，收音结束时录音会被停掉、删掉
    case silent
    /// 按下会把当前录音停掉
    case toggles

    /// 收音中按侧键是否可靠
    var isSafe: Bool { self == .announces }
}

enum SideKeyJudge {
    /// 你说「已按下」之后，根据看到的情况下结论。
    ///
    /// - `handedOff`：按下前后，平时的归属逻辑有没有看到不是 Mac 引起的录音事件（新文件、录音控制通知）
    /// - `state`：这时读到的录音状态
    ///
    /// 只分三种，不去判断「侧键按着时 Mac 停不掉」：那要在按着的时候发结束命令来试，
    /// 你要是晚按了一拍，察觉不到的固件就会被说成安全的。收音结束后录音豆还在录的情况，
    /// 平时的逻辑本来就会把它当作你的录音，不靠这个结论。
    static func verdict(handedOff: Bool, state: RecorderState?) -> SideKeyBehavior {
        switch state {
        case .recording?:
            return handedOff ? .announces : .silent
        case .idle?, .paused?:
            // 按下之后录音停了：不管通没通知，你以为在录、其实没有
            return .toggles
        case .other?, .unreadable?, nil:
            return .unknown
        }
    }

    /// 你说「已弹起」之后再对一次：结论是「察觉不到」，可是点完「已按下」之后才看到侧键开始录音，
    /// 说明按键晚于点击，前面那个结论不作数
    static func pressedLate(verdict: SideKeyBehavior, startedAfterJudging: Bool) -> Bool {
        verdict == .silent && startedAfterJudging
    }
}
