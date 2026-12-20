import Darwin
import Foundation
import Metal
import Observation

/// Lightweight 1 Hz live performance & streaming telemetry monitor for the Control UI.
/// Isolated in its own `@Observable` object so 1 Hz updates never re-render Menus or RealityView.
@Observable
@MainActor
final class PerformanceMonitor {

    var networkMBps: Double = 0.0
    var cacheDurationSec: Double = 0.0
    var cpuPercent: Double = 0.0
    var gpuMemoryMB: Double = 0.0
    var memoryMB: Double = 0.0
    var videoFPS: Double = 0.0
    var videoWidth: Int = 0
    var videoHeight: Int = 0
    var engineStateLabel: String = "待機"

    private let metalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    private var timer: Timer?
    private var lastFrameSerial: UInt64 = 0
    private var lastSampleTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    func start(viewModel: SpatialPlayerViewModel) {
        stop()
        lastSampleTime = CFAbsoluteTimeGetCurrent()
        lastFrameSerial = viewModel.mpvEngine.currentFrameSerial()
        sample(viewModel: viewModel)

        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self, weak viewModel] _ in
            Task { @MainActor [weak self, weak viewModel] in
                guard let self, let viewModel else { return }
                self.sample(viewModel: viewModel)
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func sample(viewModel: SpatialPlayerViewModel) {
        let now = CFAbsoluteTimeGetCurrent()
        let dt = max(0.25, now - lastSampleTime)
        lastSampleTime = now

        // 1. Network throughput: prefer LocalSmbStreamProxy byte counter, fallback to libmpv cache-speed
        let proxyBytes = LocalSmbStreamProxy.shared.consumeTransferredBytes()
        let proxyMBps = (Double(proxyBytes) / dt) / (1024.0 * 1024.0)

        viewModel.mpvEngine.refreshStreamMetricsAsync()
        let mpvMetrics = viewModel.mpvEngine.snapshotMetrics()
        let mpvMBps = mpvMetrics.cacheSpeedBytesPerSec / (1024.0 * 1024.0)

        networkMBps = proxyMBps > 0.01 ? proxyMBps : mpvMBps
        cacheDurationSec = mpvMetrics.cacheDurationSec
        videoWidth = mpvMetrics.width
        videoHeight = mpvMetrics.height
        engineStateLabel = mpvMetrics.stateLabel

        // 2. Real video render FPS from frame serial delta
        let curSerial = mpvMetrics.frameSerial
        let deltaFrames = curSerial >= lastFrameSerial ? (curSerial - lastFrameSerial) : 0
        lastFrameSerial = curSerial
        videoFPS = Double(deltaFrames) / dt

        // 3. Process CPU usage (%) via Mach thread_info
        cpuPercent = Self.readProcessCPUPercent()

        // 4. GPU Metal allocated memory (MB)
        if let dev = metalDevice {
            gpuMemoryMB = Double(dev.currentAllocatedSize) / (1024.0 * 1024.0)
        }

        // 5. Process physical memory footprint (MB) via Mach task_vm_info (matches Xcode Memory Gauge)
        memoryMB = Self.readProcessMemoryMB()
    }

    private static func readProcessCPUPercent() -> Double {
        var threadsList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        let kr = task_threads(mach_task_self_, &threadsList, &threadCount)
        guard kr == KERN_SUCCESS, let threads = threadsList else { return 0.0 }
        defer {
            let size = vm_size_t(MemoryLayout<thread_t>.stride * Int(threadCount))
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threads), size)
        }

        var totalCPU: Double = 0.0
        for i in 0..<Int(threadCount) {
            var info = thread_basic_info()
            var infoCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let res = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) { intPtr in
                    thread_info(threads[i], thread_flavor_t(THREAD_BASIC_INFO), intPtr, &infoCount)
                }
            }
            if res == KERN_SUCCESS && (info.flags & TH_FLAGS_IDLE) == 0 {
                totalCPU += (Double(info.cpu_usage) / Double(TH_USAGE_SCALE)) * 100.0
            }
        }
        return totalCPU
    }

    private static func readProcessMemoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0.0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
}
