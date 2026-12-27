import Darwin
import Foundation
import LumaCore

/// On-demand service. A successful restart says nothing about the receiving device.
struct HandoffRecovery: Sendable {
    struct Agent: Equatable, Sendable {
        let pid: pid_t
        let seconds: UInt64
        let microseconds: UInt64
    }

    enum Outcome {
        case unavailable, denied, restarted, waiting, timeout

        var message: String {
            switch self {
            case .unavailable:
                L10n.text("无法确认本机接力服务，未做更改。请检查两台设备的接力设置。")
            case .denied:
                L10n.text("系统未允许重启接力服务。请尝试重新启动 Mac。")
            case .restarted:
                L10n.text("本机接力服务已重启。请重新拷贝并在另一台设备上粘贴，确认接力是否恢复。")
            case .waiting:
                L10n.text("原进程已退出，尚未检测到新进程。请重新拷贝以唤醒接力服务。")
            case .timeout:
                L10n.text("接力服务未在预期时间内退出。请稍后重试。")
            }
        }
    }

    private static let path = "/System/Library/PrivateFrameworks/UserActivity.framework/Agents/useractivityd"
    var locate: @Sendable () -> Agent? = HandoffRecovery.locateAgent
    var terminate: @Sendable (pid_t) -> Bool = { kill($0, SIGTERM) == 0 }

    static func locateAgent() -> Agent? {
        var pids = [pid_t](repeating: 0, count: 64)
        let capacity = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let bytes = proc_listpidspath(UInt32(PROC_UID_ONLY), getuid(), path, 0, &pids, capacity)
        guard bytes > 0, bytes < capacity else { return nil }
        let matches = pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride).compactMap { pid -> Agent? in
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == getuid(), info.pbi_ppid == 1 else { return nil }
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0, buffer.prefix(Int(length)).elementsEqual(path.utf8) else { return nil }
            return Agent(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
        }
        return matches.count == 1 ? matches.first : nil
    }

    func run(interval: Duration = .milliseconds(250)) async throws -> Outcome {
        guard let original = locate(), original.pid > 1, locate() == original else { return .unavailable }
        try Task.checkCancellation()
        guard terminate(original.pid) else { return .denied }
        var current: Agent?
        for _ in 0..<20 {
            try await Task.sleep(for: interval)
            current = locate()
            if let current, current != original { return .restarted }
        }
        return current == nil ? .waiting : .timeout
    }
}
