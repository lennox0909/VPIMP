import CoreML
import CoreVideo
import Foundation
import Vision

/// Full-resolution AI depth frame (e.g. 518x392 from DepthAnythingV2SmallF16) ready for GPU Metal Stereo DIBR.
struct DepthMapFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let p05: Float
    let p95: Float
    let isSceneCut: Bool
    let serial: UInt64
}

/// Real-time on-device AI depth estimator for Apple Vision Pro.
/// Runs Apple's Core ML `DepthAnythingV2SmallF16` exclusively on Apple Neural Engine (`cpuAndNeuralEngine`)
/// so RealityKit 90Hz stereo GPU rendering never stalls, and outputs the full-resolution depth pixel buffer
/// directly for pixel-accurate Metal GPU Stereo DIBR synthesis.
final class AIDepthEstimator: @unchecked Sendable {

    enum EngineMode: String {
        case coreML = "Core ML (Depth Anything V2 · 逐像素立體著色器)"
        case perceptualFallback = "即時感知景深引擎（未匯入 Core ML 模型）"
    }

    private(set) var engineMode: EngineMode = .perceptualFallback
    private var visionModel: VNCoreMLModel?
    private let queue = DispatchQueue(label: "io.iina.vision.ai-depth", qos: .userInteractive)
    private var isBusy = false
    private var serialCounter: UInt64 = 0
    private var prevSignature: [Float] = []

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
            // Pin Core ML to Neural Engine + CPU so Vision Pro's GPU stays 100% dedicated to 90Hz stereo rendering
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
            self.prevSignature = []
        }
    }

    /// Runs asynchronous Neural Engine depth inference and returns the full-resolution depth CVPixelBuffer.
    func estimateDepthFrame(
        from pixelBuffer: CVPixelBuffer,
        completion: @escaping @Sendable (DepthMapFrame) -> Void
    ) {
        let wrapped = SendablePixelBuffer(buffer: pixelBuffer)
        queue.async { [weak self] in
            guard let self else { return }
            if self.isBusy { return }
            self.isBusy = true
            defer { self.isBusy = false }

            guard let vnModel = self.visionModel,
                  let depthPB = self.runCoreMLDepthPixelBuffer(pixelBuffer: wrapped.buffer, model: vnModel) else {
                return
            }

            let (p05, p95, signature) = Self.analyzeSparseStats(depthPB)
            var isCut = self.prevSignature.count != signature.count
            if !isCut, !signature.isEmpty {
                var diff: Float = 0
                for i in 0..<signature.count {
                    diff += abs(signature[i] - self.prevSignature[i])
                }
                isCut = (diff / Float(signature.count)) > 0.16
            }
            self.prevSignature = signature
            self.serialCounter &+= 1

            let frame = DepthMapFrame(
                pixelBuffer: depthPB,
                p05: p05,
                p95: p95,
                isSceneCut: isCut,
                serial: self.serialCounter
            )
            completion(frame)
        }
    }

    private func runCoreMLDepthPixelBuffer(pixelBuffer: CVPixelBuffer, model: VNCoreMLModel) -> CVPixelBuffer? {
        var resultPB: CVPixelBuffer?
        let request = VNCoreMLRequest(model: model) { req, _ in
            if let obs = req.results?.first as? VNPixelBufferObservation {
                resultPB = obs.pixelBuffer
            }
        }
        request.imageCropAndScaleOption = .scaleFill

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        do {
            try handler.perform([request])
            return resultPB
        } catch {
            return nil
        }
    }

    /// Samples a tiny 16x12 sparse grid (192 pixels, < 0.02 ms) for robust 5th-95th percentile range & scene-cut detection.
    private static func analyzeSparseStats(_ pb: CVPixelBuffer) -> (Float, Float, [Float]) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        guard w > 0, h > 0, let base = CVPixelBufferGetBaseAddress(pb) else {
            return (0.0, 1.0, [])
        }

        let sw = 16
        let sh = 12
        var samples: [Float] = []
        samples.reserveCapacity(sw * sh)

        for gy in 0..<sh {
            let py = min(h - 1, Int(Float(gy) / Float(sh - 1) * Float(h - 1)))
            for gx in 0..<sw {
                let px = min(w - 1, Int(Float(gx) / Float(sw - 1) * Float(w - 1)))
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
                samples.append(val)
            }
        }

        let sorted = samples.sorted()
        let p05 = sorted[max(0, Int(Float(sorted.count - 1) * 0.05))]
        let p95 = sorted[min(sorted.count - 1, Int(Float(sorted.count - 1) * 0.95))]
        let range = max(0.0001, p95 - p05)
        let signature = samples.map { max(0.0, min(1.0, ($0 - p05) / range)) }
        return (p05, p95, signature)
    }
}
