import CoreGraphics
import Foundation
import IOKit.ps
import os

/// Sample only while work is queued. Short bursts of foreground CPU usage should delay OCR.
struct HistoryIndexBudget {
    // Dispatch sends changes only. No timer or memory queries are needed while idle.
    private let pressure = OSAllocatedUnfairLock(initialState: false)
    private let monitor = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                                  queue: .global(qos: .utility))
    init() {
        monitor.setEventHandler { [weak monitor, pressure] in
            guard let state = monitor?.data else { return }
            let constrained = !state.isDisjoint(with: [.warning, .critical])
            pressure.withLock { $0 = constrained }
        }
        monitor.activate()
    }

    private var last: (idle: UInt32, busy: UInt32)?

    mutating func permitsWork(backfill: Bool) -> Bool {
        let process = ProcessInfo.processInfo
        guard !pressure.withLock({ $0 }), !process.isLowPowerModeEnabled,
              process.thermalState == .nominal || process.thermalState == .fair,
              !Self.lowBattery, cpuAvailable() else { return false }
        return !backfill || CGEventSource.secondsSinceLastEventType(.combinedSessionState,
            eventType: CGEventType(rawValue: UInt32.max) ?? .null) >= 20
    }

    private static var lowBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return false }
        for source in sources {
            guard let status = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  status[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
                  let level = status[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = status[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            if level * 100 <= maximum * 20 { return true }
        }
        return false
    }

    private mutating func cpuAvailable() -> Bool {
        var cpu = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: cpu) / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &cpu) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return false }
        let ticks = cpu.cpu_ticks
        let busy = ticks.0 &+ ticks.1 &+ ticks.3
        defer { last = (ticks.2, busy) }
        guard let last else { return false }
        let active = Double(busy &- last.busy)
        let idle = Double(ticks.2 &- last.idle)
        return idle > 0 && active < (active + idle) * 0.7
    }
}
