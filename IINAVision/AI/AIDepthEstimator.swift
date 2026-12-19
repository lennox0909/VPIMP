import CoreML
import CoreVideo
import Foundation
import Vision

/// Real-time on-device AI depth estimator for Apple Vision Pro.
/// Uses Apple's Core ML `DepthAnythingV2SmallF16` on Neural Engine when bundled/imported,
/// and seamlessly falls back to a fast perceptual depth-cue estimator so 3D & immersive
/// modes work immediately out of the box.
final class AIDepthEstimator: @unchecked Sendable {

    static let gridWidth = 40
    static let gridHeight = 24

    enum EngineMode: String {
        case coreML = "Core ML (Depth Anything V2)"
        case perceptualFallback = "即時感知景深引擎（未匯入 Core ML 模型）"
    }

    private(set) var engineMode: EngineMode = .perceptualFallback
    private var visionModel: VNCoreMLModel?
    private let queue = DispatchQueue(label: "io.iina.vision.ai-depth", qos: .userInteractive)
    private var isBusy = false
    private var smoothedGrid = [Float](repeating: 0.35, count: gridWidth * gridHeight)

    init() {
        loadCoreMLModelIfAvailable()
    }

    func loadCoreMLModelIfAvailable() {
        let candidateNames = [
            "DepthAnythingV2SmallF16",
            "DepthAnythingV2Small",
            "DepthAnythingV2"
        ]

        // 1. Check app bundle first
        for name in candidateNames {
            if let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc") {
                if loadModel(at: url) { return }
            }
        }

        // 2. Check Documents/Models/ (allows user-imported .mlmodelc / .mlpackage)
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
            config.computeUnits = .all // Prefer Apple Neural Engine + GPU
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
        }
    }

    /// Runs asynchronous depth estimation on a live video frame without blocking 90Hz rendering.
    func estimateDepth(
        from pixelBuffer: CVPixelBuffer,
        smoothing: Float,
        completion: @escaping @Sendable ([Float]) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.isBusy { return }
            self.isBusy = true
            defer { self.isBusy = false }

            let rawGrid: [Float]
            if let vnModel = self.visionModel,
               let mlGrid = self.runCoreMLDepth(pixelBuffer: pixelBuffer, model: vnModel) {
                rawGrid = mlGrid
            } else {
                rawGrid = self.runPerceptualDepth(pixelBuffer: pixelBuffer)
            }

            let alpha = max(0.08, min(1.0, 1.0 - smoothing))
            for i in 0..<rawGrid.count {
                self.smoothedGrid[i] = self.smoothedGrid[i] * (1.0 - alpha) + rawGrid[i] * alpha
            }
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

    /// Fast real-time perceptual depth estimation from Y-plane luminance, local contrast,
    /// and cinematic perspective prior (foreground center/lower subjects pop forward).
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

        var minVal: Float = 1e9
        var maxVal: Float = -1e9

        for gy in 0..<gh {
            let v = Float(gy) / Float(gh - 1) // 0 = top, 1 = bottom
            let py = min(height - 1, max(0, Int(v * Float(height - 1))))
            let rowPtr = bytes.advanced(by: py * bytesPerRow)

            for gx in 0..<gw {
                let u = Float(gx) / Float(gw - 1) // 0 = left, 1 = right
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

                // Cinematic depth priors:
                // 1) Lower frame (ground plane) tends to be closer than upper frame (sky)
                // 2) Center-focused subjects tend to sit in foreground
                // 3) Brighter highlights / edges pop slightly forward
                let dx = (u - 0.5) * 2.0
                let dy = (v - 0.55) * 2.0
                let centerWeight = exp(-(dx * dx * 0.9 + dy * dy * 0.7))
                let groundWeight = v * 0.55
                let depth = 0.42 * groundWeight + 0.36 * centerWeight + 0.22 * luma

                grid[gy * gw + gx] = depth
                if depth < minVal { minVal = depth }
                if depth > maxVal { maxVal = depth }
            }
        }

        let range = max(0.001, maxVal - minVal)
        for i in 0..<grid.count {
            grid[i] = (grid[i] - minVal) / range
        }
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

        var minVal: Float = 1e9
        var maxVal: Float = -1e9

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
                if val < minVal { minVal = val }
                if val > maxVal { maxVal = val }
            }
        }

        let range = max(0.0001, maxVal - minVal)
        for i in 0..<grid.count {
            grid[i] = (grid[i] - minVal) / range
        }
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

        var minVal: Float = 1e9
        var maxVal: Float = -1e9
        for gy in 0..<gh {
            let py = min(h - 1, Int(Float(gy) / Float(gh - 1) * Float(h - 1)))
            for gx in 0..<gw {
                let px = min(w - 1, Int(Float(gx) / Float(gw - 1) * Float(w - 1)))
                let idx = py * w + px
                let val = array[idx].floatValue
                grid[gy * gw + gx] = val
                if val < minVal { minVal = val }
                if val > maxVal { maxVal = val }
            }
        }
        let range = max(0.0001, maxVal - minVal)
        for i in 0..<grid.count {
            grid[i] = (grid[i] - minVal) / range
        }
        return grid
    }
}
