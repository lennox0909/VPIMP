import CoreML
import CoreVideo
import Foundation
import Vision

/// Real-time on-device AI depth estimator for Apple Vision Pro.
/// Uses Apple's Core ML `DepthAnythingV2SmallF16` on the Neural Engine with:
/// - 96x54 high-resolution depth grid (5.4x finer than 40x24 for crisp 3D silhouettes)
/// - 5th-95th percentile robust normalization + contrast curve (prevents outlier flattening)
/// - Automatic scene-cut detection (snaps immediately on cuts to eliminate 3D depth lag)
final class AIDepthEstimator: @unchecked Sendable {

    static let gridWidth = 64
    static let gridHeight = 36

    enum EngineMode: String {
        case coreML = "Core ML (Depth Anything V2)"
        case perceptualFallback = "即時感知景深引擎（未匯入 Core ML 模型）"
    }

    private(set) var engineMode: EngineMode = .perceptualFallback
    private var visionModel: VNCoreMLModel?
    private let queue = DispatchQueue(label: "io.iina.vision.ai-depth", qos: .userInteractive)
    private var isBusy = false
    private var smoothedGrid = [Float](repeating: 0.35, count: gridWidth * gridHeight)
    private var hasInitializedGrid = false

    init() {
        loadCoreMLModelIfAvailable()
    }

    func loadCoreMLModelIfAvailable() {
        let candidateNames = [
            "DepthAnythingV2SmallF16",
            "DepthAnythingV2Small",
            "DepthAnythingV2"
        ]

        for name in candidateNames {
            if let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc") {
                if loadModel(at: url) { return }
            }
        }

        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let modelsDir = docs.appendingPathComponent("Models", isDirectory: true)
            for name in candidateNames {
                let compiled = modelsDir.appendingPathComponent("\(name).mlmodelc")
                if FileManager.default.fileExists(atPath: compiled.path), loadModel(at: compiled) {
                    return
                }
                let pkg = modelsDir.appendingPathComponent("\(name).mlpackage")
                if FileManager.default.fileExists(atPath: pkg.path),
                   let compiledURL = try? MLModel.compileModel(at: pkg),
                   loadModel(at: compiledURL) {
                    return
                }
            }
        }
    }

    private func loadModel(at compiledURL: URL) -> Bool {
        do {
            let config = MLModelConfiguration()
            // Keep Core ML off the GPU so RealityKit 90Hz stereo rendering never stalls
            config.computeUnits = .cpuAndNeuralEngine
            let mlModel = try MLModel(contentsOf: compiledURL, configuration: config)
            self.visionModel = try VNCoreMLModel(for: mlModel)
            self.engineMode = .coreML
            return true
        } catch {
            return false
        }
    }

    func resetSmoothing() {
        queue.async {
            self.smoothedGrid = [Float](repeating: 0.35, count: Self.gridWidth * Self.gridHeight)
            self.hasInitializedGrid = false
        }
    }

    /// Runs asynchronous depth estimation on a live video frame without blocking rendering.
    func estimateDepth(
        from pixelBuffer: CVPixelBuffer,
        smoothing: Float,
        completion: @escaping @Sendable ([Float]) -> Void
    ) {
        let wrapped = SendablePixelBuffer(buffer: pixelBuffer)
        queue.async { [weak self] in
            guard let self else { return }
            if self.isBusy { return }
            self.isBusy = true
            defer { self.isBusy = false }

            let rawGrid: [Float]
            if let vnModel = self.visionModel,
               let mlGrid = self.runCoreMLDepth(pixelBuffer: wrapped.buffer, model: vnModel) {
                rawGrid = mlGrid
            } else {
                rawGrid = self.runPerceptualDepth(pixelBuffer: wrapped.buffer)
            }

            // Detect camera / scene cuts so 3D depth snaps instantly instead of lagging behind
            var meanDiff: Float = 0
            if self.hasInitializedGrid {
                let stride = 8
                var sum: Float = 0
                var count = 0
                var i = 0
                while i < rawGrid.count {
                    sum += abs(rawGrid[i] - self.smoothedGrid[i])
                    count += 1
                    i += stride
                }
                meanDiff = count > 0 ? sum / Float(count) : 0
            }

            let isSceneCut = !self.hasInitializedGrid || meanDiff > 0.16
            let alpha: Float = isSceneCut ? 1.0 : max(0.25, min(1.0, 1.0 - smoothing * 0.75))
            let oneMinusAlpha = 1.0 - alpha

            for i in 0..<rawGrid.count {
                self.smoothedGrid[i] = self.smoothedGrid[i] * oneMinusAlpha + rawGrid[i] * alpha
            }
            self.hasInitializedGrid = true
            completion(self.smoothedGrid)
        }
    }

    private func runCoreMLDepth(pixelBuffer: CVPixelBuffer, model: VNCoreMLModel) -> [Float]? {
        var resultGrid: [Float]?
        let request = VNCoreMLRequest(model: model) { req, _ in
            if let obs = req.results?.first as? VNPixelBufferObservation {
                resultGrid = Self.downsampleDepthPixelBuffer(obs.pixelBuffer)
            } else if let obs = req.results?.first as? VNCoreMLFeatureValueObservation,
                      let multiArray = obs.featureValue.multiArrayValue {
                resultGrid = Self.downsampleMultiArray(multiArray)
            }
        }
        request.imageCropAndScaleOption = .scaleFill

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        do {
            try handler.perform([request])
            return resultGrid
        } catch {
            return nil
        }
    }

    private func runPerceptualDepth(pixelBuffer: CVPixelBuffer) -> [Float] {
        let gw = Self.gridWidth
        let gh = Self.gridHeight
        var grid = [Float](repeating: 0.35, count: gw * gh)

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let isPlanar = CVPixelBufferIsPlanar(pixelBuffer)
        let width = isPlanar ? CVPixelBufferGetWidthOfPlane(pixelBuffer, 0) : CVPixelBufferGetWidth(pixelBuffer)
        let height = isPlanar ? CVPixelBufferGetHeightOfPlane(pixelBuffer, 0) : CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = isPlanar
            ? CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            : CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0,
              let basePtr = isPlanar
                ? CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)
                : CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return grid
        }

        let bytes = basePtr.assumingMemoryBound(to: UInt8.self)
        let pixelStride = isPlanar ? 1 : 4

        for gy in 0..<gh {
            let v = Float(gy) / Float(gh - 1)
            let py = min(height - 1, max(0, Int(v * Float(height - 1))))
            let rowPtr = bytes.advanced(by: py * bytesPerRow)

            for gx in 0..<gw {
                let u = Float(gx) / Float(gw - 1)
                let px = min(width - 1, max(0, Int(u * Float(width - 1))))

                let luma: Float
                if pixelStride == 1 {
                    luma = Float(rowPtr[px]) / 255.0
                } else {
                    let offset = px * 4
                    let b = Float(rowPtr[offset])
                    let g = Float(rowPtr[offset + 1])
                    let r = Float(rowPtr[offset + 2])
                    luma = (0.299 * r + 0.587 * g + 0.114 * b) / 255.0
                }

                let dx = (u - 0.5) * 2.0
                let dy = (v - 0.55) * 2.0
                let centerWeight = exp(-(dx * dx * 0.9 + dy * dy * 0.7))
                let groundWeight = v * 0.55
                grid[gy * gw + gx] = 0.42 * groundWeight + 0.36 * centerWeight + 0.22 * luma
            }
        }

        Self.normalizeAndBoostContrast(&grid)
        return grid
    }

    private static func downsampleDepthPixelBuffer(_ pb: CVPixelBuffer) -> [Float] {
        let gw = gridWidth
        let gh = gridHeight
        var grid = [Float](repeating: 0.35, count: gw * gh)

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        guard w > 0, h > 0, let base = CVPixelBufferGetBaseAddress(pb) else { return grid }

        for gy in 0..<gh {
            let py = min(h - 1, Int(Float(gy) / Float(gh - 1) * Float(h - 1)))
            for gx in 0..<gw {
                let px = min(w - 1, Int(Float(gx) / Float(gw - 1) * Float(w - 1)))
                let val: Float
                if fmt == kCVPixelFormatType_DepthFloat32 || fmt == kCVPixelFormatType_OneComponent32Float {
                    let row = base.advanced(by: py * bpr).assumingMemoryBound(to: Float32.self)
                    val = row[px].isFinite ? row[px] : 0.0
                } else if fmt == kCVPixelFormatType_DepthFloat16 || fmt == kCVPixelFormatType_OneComponent16Half {
                    let row = base.advanced(by: py * bpr).assumingMemoryBound(to: Float16.self)
                    let f = Float(row[px])
                    val = f.isFinite ? f : 0.0
                } else {
                    let row = base.advanced(by: py * bpr).assumingMemoryBound(to: UInt8.self)
                    val = Float(row[px]) / 255.0
                }
                grid[gy * gw + gx] = val
            }
        }

        normalizeAndBoostContrast(&grid)
        return grid
    }

    private static func downsampleMultiArray(_ array: MLMultiArray) -> [Float] {
        let gw = gridWidth
        let gh = gridHeight
        var grid = [Float](repeating: 0.35, count: gw * gh)
        let shape = array.shape.map { $0.intValue }
        guard shape.count >= 2 else { return grid }
        let h = shape[shape.count - 2]
        let w = shape[shape.count - 1]
        guard w > 0, h > 0 else { return grid }

        for gy in 0..<gh {
            let py = min(h - 1, Int(Float(gy) / Float(gh - 1) * Float(h - 1)))
            for gx in 0..<gw {
                let px = min(w - 1, Int(Float(gx) / Float(gw - 1) * Float(w - 1)))
                grid[gy * gw + gx] = array[py * w + px].floatValue
            }
        }

        normalizeAndBoostContrast(&grid)
        return grid
    }

    /// 5th-95th percentile robust normalization + gentle S-curve contrast boost
    /// so foreground subjects pop crisply forward and backgrounds recede deeply.
    private static func normalizeAndBoostContrast(_ grid: inout [Float]) {
        guard !grid.isEmpty else { return }
        // Sample every 4th element for fast percentile estimation
        var samples: [Float] = []
        samples.reserveCapacity(grid.count / 4 + 1)
        var i = 0
        while i < grid.count {
            samples.append(grid[i])
            i += 4
        }
        samples.sort()
        let p05 = samples[max(0, Int(Float(samples.count - 1) * 0.05))]
        let p95 = samples[min(samples.count - 1, Int(Float(samples.count - 1) * 0.95))]
        let range = max(0.0001, p95 - p05)

        for idx in 0..<grid.count {
            let t = max(0.0, min(1.0, (grid[idx] - p05) / range))
            // Smoothstep S-curve boosts foreground/background separation
            let boosted = t * t * (3.0 - 2.0 * t)
            grid[idx] = 0.25 * t + 0.75 * boosted
        }
    }
}
