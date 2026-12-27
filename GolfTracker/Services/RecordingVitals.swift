import Foundation
import os

/// What the app weighed while it recorded a round, saved every 30 seconds.
///
/// The system ends an app without running any of its code, so what a killed
/// round looked like can only come from before it. A round that ends clears
/// this; finding one at launch means the app died in the middle of a round, and
/// `CrashReporter` reports it with these numbers.
struct RecordingVitals: Codable, Equatable {
    let at: Date
    let startedAt: Date
    /// The memory the system counts against the app, and how much it had left.
    let memoryMB: Double
    let memoryLeftMB: Double
    let cpuSeconds: Double
    /// Processor use since the reading before: 1 is one core kept busy.
    let cpuShare: Double
    let inFront: Bool
    let heat: Int

    static func cpuShare(seconds: Double, at: Date, after previous: RecordingVitals?) -> Double {
        // A reading left by another launch counted from its own zero.
        guard let previous, seconds >= previous.cpuSeconds else { return 0 }
        let elapsed = at.timeIntervalSince(previous.at)
        return elapsed > 0 ? (seconds - previous.cpuSeconds) / elapsed : 0
    }

    // MARK: Saved

    static let key = "recordingVitals"

    static func save(inFront: Bool, in defaults: UserDefaults = .standard, now: Date = Date()) {
        let previous = load(from: defaults)
        let cpu = processCPUSeconds()
        let vitals = RecordingVitals(
            at: now, startedAt: previous?.startedAt ?? now,
            memoryMB: footprintMB(), memoryLeftMB: memoryLeftMB(),
            cpuSeconds: cpu, cpuShare: cpuShare(seconds: cpu, at: now, after: previous),
            inFront: inFront, heat: ProcessInfo.processInfo.thermalState.rawValue)
        if let data = try? JSONEncoder().encode(vitals) { defaults.set(data, forKey: key) }
    }

    static func load(from defaults: UserDefaults = .standard) -> RecordingVitals? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(RecordingVitals.self, from: $0) }
    }

    /// The round ended, or what was left has been reported.
    static func clear(in defaults: UserDefaults = .standard) { defaults.removeObject(forKey: key) }

    // MARK: Read from the system

    private static func processCPUSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    private static func memoryLeftMB() -> Double {
        #if os(macOS)
        return 0
        #else
        return Double(os_proc_available_memory()) / 1_048_576
        #endif
    }
}
