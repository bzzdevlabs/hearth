import Darwin
import Foundation

/// System memory figures read straight from the kernel (no subprocess, well under a millisecond).
struct MemorySnapshot: Equatable {
    /// Kernel memory-pressure level: 1 normal, 2 warning, 4 critical.
    var pressure: Int32 = 1
    /// Memory another app can get without anything being swapped (free + reclaimable).
    var availableBytes: Int64 = 0
    var totalBytes: Int64 = Int64(ProcessInfo.processInfo.physicalMemory)
    var swapUsedBytes: Int64 = 0
    /// What the Ollama runner processes really hold (memory-mapped weights included).
    var runnerBytes: Int64 = 0

    var isTight: Bool { pressure >= 2 || Double(availableBytes) < Double(totalBytes) * 0.06 }
}

enum SystemMemory {
    static func snapshot() -> MemorySnapshot {
        var s = MemorySnapshot()

        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 { s.pressure = level }

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 { s.swapUsedBytes = Int64(swap.xsu_used) }

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        if kr == KERN_SUCCESS {
            let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.speculative_count) + UInt64(stats.purgeable_count)
            s.availableBytes = Int64(pages * UInt64(vm_kernel_page_size))
        }

        s.runnerBytes = runnerBytes()
        return s
    }

    /// Memory held by Ollama's model runners (`ollama runner`, `llama-server`), not the small server itself.
    /// The larger of footprint and resident size: memory-mapped weights only show in the resident size,
    /// GPU buffers of the MLX runner only in the footprint.
    private static func runnerBytes() -> Int64 {
        var pids = [pid_t](repeating: 0, count: 8192)
        let n = proc_listallpids(&pids, Int32(MemoryLayout<pid_t>.size * pids.count))
        guard n > 0 else { return 0 }
        var total: UInt64 = 0
        var path = [CChar](repeating: 0, count: 4096)
        for pid in pids.prefix(Int(n)) where pid > 0 {
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            guard String(cString: path).lowercased().contains("ollama") else { continue }
            var info = rusage_info_v2()
            let ok = withUnsafeMutablePointer(to: &info) { p in
                p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
            }
            guard ok == 0 else { continue }
            let held = max(info.ri_phys_footprint, info.ri_resident_size)
            if held > 300 * 1_048_576 { total += held }   // skips `ollama serve` itself
        }
        return Int64(total)
    }
}
