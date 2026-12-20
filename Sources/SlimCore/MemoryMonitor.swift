import Darwin
import Foundation

public final class MemoryMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var ramBudgetBytes: UInt64
    private var pressureSource: DispatchSourceMemoryPressure?

    public init(ramBudgetMB: UInt64 = SlimConstants.defaultRAMBudgetMB) {
        self.ramBudgetBytes = ramBudgetMB * 1024 * 1024
    }

    deinit {
        stopMemoryPressureMonitor()
    }

    public func setRAMBudgetMB(_ mb: UInt64) {
        lock.lock()
        ramBudgetBytes = mb * 1024 * 1024
        lock.unlock()
    }

    public func getRAMBudgetBytes() -> UInt64 {
        lock.lock()
        let val = ramBudgetBytes
        lock.unlock()
        return val
    }

    public func collectProcessTree(
        lightpandaPID: Int32?
    ) -> (
        daemonBytes: UInt64,
        lightpandaBytes: UInt64,
        webkitBytes: UInt64,
        totalBytes: UInt64,
        processes: [ProcessMemoryInfo]
    ) {
        let daemonPID = getpid()
        var visited = Set<Int32>()
        var queue: [Int32] = [daemonPID]
        if let lp = lightpandaPID, lp > 0 {
            queue.append(lp)
        }

        var collectedPIDs: [Int32] = []
        while !queue.isEmpty {
            let pid = queue.removeFirst()
            guard pid > 0, !visited.contains(pid) else { continue }
            visited.insert(pid)
            collectedPIDs.append(pid)

            for child in Self.childPIDs(of: pid) where !visited.contains(child) {
                queue.append(child)
            }
        }

        var daemonBytes: UInt64 = 0
        var lightpandaBytes: UInt64 = 0
        var webkitBytes: UInt64 = 0
        var processes: [ProcessMemoryInfo] = []

        for pid in collectedPIDs {
            guard let usage = Self.rusage(for: pid) else { continue }
            let name = Self.processName(for: pid)
            let info = ProcessMemoryInfo(
                pid: pid,
                name: name,
                physFootprintBytes: usage.physFootprint,
                residentBytes: usage.resident
            )
            processes.append(info)

            if pid == daemonPID {
                daemonBytes += usage.physFootprint
            } else if let lp = lightpandaPID, pid == lp || name.localizedCaseInsensitiveContains("lightpanda") {
                lightpandaBytes += usage.physFootprint
            } else if name.localizedCaseInsensitiveContains("webkit")
                || name.localizedCaseInsensitiveContains("webcontent")
                || name.localizedCaseInsensitiveContains("gpu")
                || name.localizedCaseInsensitiveContains("networking")
            {
                webkitBytes += usage.physFootprint
            } else {
                daemonBytes += usage.physFootprint
            }
        }

        let totalBytes = daemonBytes + lightpandaBytes + webkitBytes
        return (daemonBytes, lightpandaBytes, webkitBytes, totalBytes, processes)
    }

    public func startMemoryPressureMonitor(onPressure: @escaping @Sendable () -> Void) {
        lock.lock()
        pressureSource?.cancel()
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        source.setEventHandler {
            onPressure()
        }
        source.resume()
        pressureSource = source
        lock.unlock()
    }

    public func stopMemoryPressureMonitor() {
        lock.lock()
        pressureSource?.cancel()
        pressureSource = nil
        lock.unlock()
    }

    // MARK: - Darwin Libproc Helpers

    private static func rusage(for pid: Int32) -> (physFootprint: UInt64, resident: UInt64)? {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rebound)
            }
        }
        guard rc == 0 else { return nil }
        return (info.ri_phys_footprint, info.ri_resident_size)
    }

    private static func childPIDs(of pid: Int32) -> [Int32] {
        let initialCount = proc_listchildpids(pid, nil, 0)
        guard initialCount > 0 else { return [] }
        let capacity = Int(initialCount) + 16
        var buffer = [Int32](repeating: 0, count: capacity)
        let bytesFilled = proc_listchildpids(pid, &buffer, Int32(capacity * MemoryLayout<Int32>.size))
        guard bytesFilled > 0 else { return [] }
        let count = Int(bytesFilled) / MemoryLayout<Int32>.size
        return buffer.prefix(count).filter { $0 > 0 }
    }

    private static func allPIDs() -> [Int32] {
        let initialCount = proc_listallpids(nil, 0)
        guard initialCount > 0 else { return [] }
        let capacity = Int(initialCount) + 64
        var buffer = [Int32](repeating: 0, count: capacity)
        let count = proc_listallpids(&buffer, Int32(capacity * MemoryLayout<Int32>.size))
        guard count > 0 else { return [] }
        return buffer.prefix(Int(count)).filter { $0 > 0 }
    }

    private static func processUID(for pid: Int32) -> uid_t? {
        var bsdInfo = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, size)
        guard ret == size else { return nil }
        return bsdInfo.pbi_uid
    }

    private static func processName(for pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let len = proc_name(pid, &buffer, UInt32(buffer.count))
        if len > 0 {
            let bytes = buffer.prefix(Int(len)).map { UInt8(bitPattern: $0) }
            if let s = String(bytes: bytes, encoding: .utf8), !s.isEmpty {
                return s
            }
        }
        return "pid-\(pid)"
    }
}
