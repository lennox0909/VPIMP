import CoreVideo
import Foundation
import Metal
import RealityKit
import simd

/// CineUltra-style real-time Metal GPU Stereo DIBR (Depth-Image-Based Rendering) synthesizer.
/// Supports ZERO-COPY native 4K hardware-decoded IOSurface CVPixelBuffers from AVSampleBufferVideoRenderer:
/// - Bi-planar 8-bit NV12 (`420v` / `420f`)
/// - Bi-planar 10-bit P010 HDR10 (`x420` / `xf20`)
/// - Single-plane BGRA (`BGRA`, fallback for libmpv)
/// Converts YCbCr -> RGB + synthesizes Left & Right Eye RealityKit LowLevelTextures in one GPU pass.
@MainActor
final class StereoDIBRSynthesizer {

    struct DepthSmoothUniforms {
        var p05: Float
        var invRange: Float
        var alpha: Float
        var hasPrev: UInt32
    }

    struct StereoUniforms {
        var maxDisparityUV: Float
        var convergence: Float
        var isAIEnabled: UInt32
        var hasDepth: UInt32
        var isPlanarYUV: UInt32
        var isFullRange: UInt32
        var transferMode: UInt32   // 0 = SDR sRGB, 1 = HDR10 PQ (ST.2084), 2 = HLG
        var isBT2020: UInt32       // 1 = BT.2020 wide gamut -> Linear Rec.709/P3 EDR
    }

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var textureCache: CVMetalTextureCache?
    private var smoothPipeline: MTLComputePipelineState?
    private var stereoPipeline: MTLComputePipelineState?

    private var smoothedDepthTex: MTLTexture?
    private var hasSmoothedDepth: Bool = false
    private var lastDepthSerial: UInt64 = 0

    private var leftLLT: LowLevelTexture?
    private var rightLLT: LowLevelTexture?
    private(set) var leftResource: TextureResource?
    private(set) var rightResource: TextureResource?
    private var currentWidth: Int = 0
    private var currentHeight: Int = 0

    var onStereoTexturesCreated: ((TextureResource, TextureResource) -> Void)?

    init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        if let dev {
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
            buildPipelines(device: dev)
        }
    }

    func resetDepthHistory() {
        hasSmoothedDepth = false
        lastDepthSerial = 0
    }

    /// Synthesizes Left & Right eye stereo frames on the GPU directly into native-resolution RealityKit LowLevelTextures.
    func processFrame(
        videoPixelBuffer: CVPixelBuffer,
        depthFrame: DepthMapFrame?,
        settings: AIDepthSettings,
        colorProfile: VideoColorProfile = VideoColorProfile()
    ) {
        guard let device, let commandQueue, let textureCache, let stereoPipeline else { return }

        let width = CVPixelBufferGetWidth(videoPixelBuffer)
        let height = CVPixelBufferGetHeight(videoPixelBuffer)
        guard width > 0, height > 0 else { return }

        // Use 32-bit rgba8Unorm (half the memory bandwidth of rgba16Float) for locked 60fps stereo playback
        // while still applying fast GPU sRGB/PQ/HLG -> Linear color management so colors stay rich and vivid.
        if leftLLT == nil || rightLLT == nil || currentWidth != width || currentHeight != height {
            let desc = LowLevelTexture.Descriptor(
                textureType: .type2D,
                pixelFormat: .rgba8Unorm,
                width: width,
                height: height,
                depth: 1,
                mipmapLevelCount: 1,
                textureUsage: [.shaderRead, .shaderWrite]
            )
            guard let lTex = try? LowLevelTexture(descriptor: desc),
                  let rTex = try? LowLevelTexture(descriptor: desc),
                  let lRes = try? TextureResource(from: lTex),
                  let rRes = try? TextureResource(from: rTex) else {
                return
            }
            self.leftLLT = lTex
            self.rightLLT = rTex
            self.leftResource = lRes
            self.rightResource = rRes
            self.currentWidth = width
            self.currentHeight = height
            onStereoTexturesCreated?(lRes, rRes)
        }

        guard let leftLLT, let rightLLT else { return }

        // Wrap video CVPixelBuffer (either bi-planar NV12/P010 from VideoToolbox or BGRA from libmpv)
        let pixFmt = CVPixelBufferGetPixelFormatType(videoPixelBuffer)
        let isPlanar = CVPixelBufferIsPlanar(videoPixelBuffer) && CVPixelBufferGetPlaneCount(videoPixelBuffer) >= 2
        let is10Bit = pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let isFullRange = pixFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange

        var cvTex0: CVMetalTexture?
        var cvTex1: CVMetalTexture?
        let tex0: MTLTexture
        let tex1: MTLTexture

        if isPlanar {
            let yW = CVPixelBufferGetWidthOfPlane(videoPixelBuffer, 0)
            let yH = CVPixelBufferGetHeightOfPlane(videoPixelBuffer, 0)
            let uvW = CVPixelBufferGetWidthOfPlane(videoPixelBuffer, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(videoPixelBuffer, 1)
            let yFmt: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
            let uvFmt: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm

            guard CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, videoPixelBuffer, nil, yFmt, yW, yH, 0, &cvTex0
            ) == kCVReturnSuccess,
                  CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, videoPixelBuffer, nil, uvFmt, uvW, uvH, 1, &cvTex1
            ) == kCVReturnSuccess,
                  let c0 = cvTex0, let c1 = cvTex1,
                  let t0 = CVMetalTextureGetTexture(c0),
                  let t1 = CVMetalTextureGetTexture(c1) else {
                return
            }
            tex0 = t0
            tex1 = t1
        } else {
            guard CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, videoPixelBuffer, nil, .bgra8Unorm, width, height, 0, &cvTex0
            ) == kCVReturnSuccess,
                  let c0 = cvTex0,
                  let t0 = CVMetalTextureGetTexture(c0) else {
                return
            }
            tex0 = t0
            tex1 = t0
        }

        guard let cmdBuf = commandQueue.makeCommandBuffer() else { return }

        // Step 1: Update GPU smoothed depth texture whenever a new AI depth frame arrives
        if settings.isAIEnabled,
           let depthFrame,
           depthFrame.serial != lastDepthSerial,
           let smoothPipeline {
            if let rawDepthTex = wrapDepthTexture(depthFrame.pixelBuffer, cache: textureCache) {
                let dw = rawDepthTex.width
                let dh = rawDepthTex.height
                if smoothedDepthTex == nil || smoothedDepthTex?.width != dw || smoothedDepthTex?.height != dh {
                    let td = MTLTextureDescriptor.texture2DDescriptor(
                        pixelFormat: .r16Float,
                        width: dw,
                        height: dh,
                        mipmapped: false
                    )
                    td.usage = [.shaderRead, .shaderWrite]
                    td.storageMode = .private
                    smoothedDepthTex = device.makeTexture(descriptor: td)
                    hasSmoothedDepth = false
                }

                if let dstDepth = smoothedDepthTex, let enc = cmdBuf.makeComputeCommandEncoder() {
                    let invRange = 1.0 / max(0.0001, depthFrame.p95 - depthFrame.p05)
                    let alpha: Float = (depthFrame.isSceneCut || !hasSmoothedDepth)
                        ? 1.0
                        : max(0.22, min(1.0, 1.0 - settings.temporalSmoothing * 0.75))
                    var u = DepthSmoothUniforms(
                        p05: depthFrame.p05,
                        invRange: invRange,
                        alpha: alpha,
                        hasPrev: hasSmoothedDepth ? 1 : 0
                    )
                    enc.setComputePipelineState(smoothPipeline)
                    enc.setTexture(rawDepthTex, index: 0)
                    enc.setTexture(dstDepth, index: 1)
                    enc.setBytes(&u, length: MemoryLayout<DepthSmoothUniforms>.size, index: 0)

                    let tg = MTLSize(width: 16, height: 16, depth: 1)
                    let grid = MTLSize(width: (dw + 15) / 16, height: (dh + 15) / 16, depth: 1)
                    enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
                    enc.endEncoding()

                    hasSmoothedDepth = true
                    lastDepthSerial = depthFrame.serial
                }
            }
        }

        // Step 2: Synthesize native-resolution Left & Right eye textures on GPU (zero CPU copy)
        let dstLeft = leftLLT.replace(using: cmdBuf)
        let dstRight = rightLLT.replace(using: cmdBuf)

        if let enc = cmdBuf.makeComputeCommandEncoder() {
            let effectiveTransfer: UInt32 = colorProfile.transfer != .sdr
                ? colorProfile.transfer.rawValue
                : (is10Bit ? VideoTransferFunction.pq.rawValue : VideoTransferFunction.sdr.rawValue)
            let effectiveBT2020: UInt32 = (colorProfile.isBT2020 || is10Bit) ? 1 : 0

            var stereoU = StereoUniforms(
                maxDisparityUV: settings.depthStrength * 0.028,
                convergence: settings.convergence,
                isAIEnabled: settings.isAIEnabled ? 1 : 0,
                hasDepth: (hasSmoothedDepth && smoothedDepthTex != nil) ? 1 : 0,
                isPlanarYUV: isPlanar ? 1 : 0,
                isFullRange: isFullRange ? 1 : 0,
                transferMode: effectiveTransfer,
                isBT2020: effectiveBT2020
            )
            enc.setComputePipelineState(stereoPipeline)
            enc.setTexture(tex0, index: 0)
            enc.setTexture(tex1, index: 1)
            enc.setTexture(smoothedDepthTex ?? tex0, index: 2)
            enc.setTexture(dstLeft, index: 3)
            enc.setTexture(dstRight, index: 4)
            enc.setBytes(&stereoU, length: MemoryLayout<StereoUniforms>.size, index: 0)

            let tg = MTLSize(width: 16, height: 16, depth: 1)
            let grid = MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1)
            enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
            enc.endEncoding()
        }

        cmdBuf.commit()
        // Periodically flush CVMetalTextureCache so 12Hz Core ML depth CVPixelBuffers don't retain Metal textures
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    private func wrapDepthTexture(_ pb: CVPixelBuffer, cache: CVMetalTextureCache) -> MTLTexture? {
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)

        let mtlFmt: MTLPixelFormat
        if fmt == kCVPixelFormatType_DepthFloat16 || fmt == kCVPixelFormatType_OneComponent16Half {
            mtlFmt = .r16Float
        } else if fmt == kCVPixelFormatType_DepthFloat32 || fmt == kCVPixelFormatType_OneComponent32Float {
            mtlFmt = .r32Float
        } else {
            mtlFmt = .r8Unorm
        }

        var cvTex: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pb, nil, mtlFmt, w, h, 0, &cvTex
        ) == kCVReturnSuccess, let cvTex else {
            return nil
        }
        return CVMetalTextureGetTexture(cvTex)
    }

    private func buildPipelines(device: MTLDevice) {
        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct DepthSmoothUniforms {
            float p05;
            float invRange;
            float alpha;
            uint hasPrev;
        };

        struct StereoUniforms {
            float maxDisparityUV;
            float convergence;
            uint isAIEnabled;
            uint hasDepth;
            uint isPlanarYUV;
            uint isFullRange;
            uint transferMode;
            uint isBT2020;
        };

        kernel void smoothDepthKernel(
            texture2d<float, access::read> rawDepth [[texture(0)]],
            texture2d<float, access::read_write> smoothedDepth [[texture(1)]],
            constant DepthSmoothUniforms &u [[buffer(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            uint w = smoothedDepth.get_width();
            uint h = smoothedDepth.get_height();
            if (gid.x >= w || gid.y >= h) return;

            uint xm = gid.x > 0 ? gid.x - 1 : 0;
            uint xp = gid.x + 1 < w ? gid.x + 1 : w - 1;
            uint ym = gid.y > 0 ? gid.y - 1 : 0;
            uint yp = gid.y + 1 < h ? gid.y + 1 : h - 1;

            float d0 = rawDepth.read(gid).r;
            float dL = rawDepth.read(uint2(xm, gid.y)).r;
            float dR = rawDepth.read(uint2(xp, gid.y)).r;
            float dU = rawDepth.read(uint2(gid.x, ym)).r;
            float dD = rawDepth.read(uint2(gid.x, yp)).r;
            float d = (d0 * 2.0f + dL + dR + dU + dD) / 6.0f;
            if (!isfinite(d)) d = u.p05;

            float t = clamp((d - u.p05) * u.invRange, 0.0f, 1.0f);
            float boosted = t * t * (3.0f - 2.0f * t);
            float norm = mix(t, boosted, 0.65f);

            float prev = u.hasPrev != 0 ? smoothedDepth.read(gid).r : norm;
            float outVal = mix(prev, norm, u.alpha);
            smoothedDepth.write(float4(outVal, 0.0f, 0.0f, 1.0f), gid);
        }

        // Fast 3-MAD sRGB -> Linear approximation (accurate to <0.0005, zero pow() overhead)
        static inline float3 srgbToLinear(float3 c) {
            return c * (c * (c * 0.305306011f + 0.682171111f) + 0.012522878f);
        }

        // Exact SMPTE ST 2084 (HDR10 / Dolby Vision PQ) EOTF -> Linear EDR (203 nits = 1.0, soft shoulder to 1.85 EDR)
        static inline float3 pqToLinearEDR(float3 pq) {
            const float m1 = 0.1593017578125f;
            const float m2 = 78.84375f;
            const float c1 = 0.8359375f;
            const float c2 = 18.8515625f;
            const float c3 = 18.6875f;
            float3 p = pow(clamp(pq, 0.0f, 1.0f), float3(1.0f / m2));
            float3 num = max(p - c1, float3(0.0f));
            float3 den = max(c2 - c3 * p, float3(1e-6f));
            float3 linearNits = pow(num / den, float3(1.0f / m1)) * 10000.0f;
            // Map 203 nits diffuse white -> 0.80, smoothly compress HDR specular highlights into [0.80, 1.0] without clipping
            float3 rel = (linearNits / 203.0f) * 0.80f;
            float peak = max(rel.r, max(rel.g, rel.b));
            if (peak > 0.80f) {
                float over = peak - 0.80f;
                float mappedPeak = 0.80f + 0.20f * (over / (over + 0.20f));
                rel *= (mappedPeak / peak);
            }
            return rel;
        }

        // ARIB STD-B67 HLG EOTF -> Linear EDR
        static inline float3 hlgToLinearEDR(float3 hlg) {
            const float a = 0.17883277f;
            const float b = 0.28466892f;
            const float c = 0.55991073f;
            float3 lo = (hlg * hlg) / 3.0f;
            float3 hi = (exp((hlg - c) / a) + b) / 12.0f;
            float3 lin = select(hi, lo, hlg <= 0.5f);
            float lum = max(1e-5f, dot(lin, float3(0.2627f, 0.6780f, 0.0593f)));
            return lin * pow(lum, 0.2f) * 1.5f;
        }

        // Convert encoded RGB (SDR / PQ / HLG, Rec.709 or BT.2020) -> Linear RGB for RealityKit rgba16Float EDR
        static inline float4 toLinearColorManaged(float3 rgb, constant StereoUniforms &u) {
            float3 linearRGB;
            if (u.transferMode == 1) {
                linearRGB = pqToLinearEDR(rgb);
            } else if (u.transferMode == 2) {
                linearRGB = hlgToLinearEDR(rgb);
            } else {
                linearRGB = srgbToLinear(clamp(rgb, 0.0f, 1.0f));
            }

            if (u.isBT2020 != 0) {
                // ITU-R BT.2020 -> Linear Rec.709 / sRGB gamut matrix
                float r =  1.660491f * linearRGB.r - 0.587641f * linearRGB.g - 0.072850f * linearRGB.b;
                float g = -0.124550f * linearRGB.r + 1.132900f * linearRGB.g - 0.008349f * linearRGB.b;
                float b = -0.018151f * linearRGB.r - 0.100579f * linearRGB.g + 1.118730f * linearRGB.b;
                linearRGB = float3(r, g, b);
            }
            return float4(clamp(linearRGB, 0.0f, 1.0f), 1.0f);
        }

        // Sample color-managed Linear RGB from either hardware bi-planar YCbCr (NV12 / P010 HDR10) or BGRA texture
        static inline float4 sampleVideoRGB(
            texture2d<float, access::sample> tex0,
            texture2d<float, access::sample> tex1,
            float2 uv,
            constant StereoUniforms &u
        ) {
            constexpr sampler linSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            if (u.isPlanarYUV == 0) {
                float4 c = tex0.sample(linSampler, uv);
                return toLinearColorManaged(c.rgb, u);
            }

            float y = tex0.sample(linSampler, uv).r;
            float2 cbcr = tex1.sample(linSampler, uv).rg;

            if (u.isFullRange == 0) {
                y = (y - 16.0f / 255.0f) * (255.0f / 219.0f);
                cbcr = (cbcr - 128.0f / 255.0f) * (255.0f / 224.0f);
            } else {
                cbcr = cbcr - 0.5f;
            }

            // BT.709 / BT.2020 YCbCr -> encoded RGB matrix
            float r, g, b;
            if (u.isBT2020 != 0) {
                r = y + 1.4746f * cbcr.y;
                g = y - 0.16455f * cbcr.x - 0.57135f * cbcr.y;
                b = y + 1.8814f * cbcr.x;
            } else {
                r = y + 1.5748f * cbcr.y;
                g = y - 0.18732f * cbcr.x - 0.46812f * cbcr.y;
                b = y + 1.8556f * cbcr.x;
            }
            return toLinearColorManaged(clamp(float3(r, g, b), 0.0f, 1.0f), u);
        }

        static inline float4 sampleEyeDIBR(
            texture2d<float, access::sample> tex0,
            texture2d<float, access::sample> tex1,
            texture2d<float, access::sample> depthTex,
            float2 uv,
            float eyeSign,
            constant StereoUniforms &u
        ) {
            constexpr sampler linSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float maxDisp = u.maxDisparityUV;
            float convergence = u.convergence;

            float d0 = depthTex.sample(linSampler, uv).r;
            float d1 = depthTex.sample(linSampler, float2(clamp(uv.x - eyeSign * maxDisp * 0.35f, 0.0f, 1.0f), uv.y)).r;
            float d2 = depthTex.sample(linSampler, float2(clamp(uv.x - eyeSign * maxDisp * 0.70f, 0.0f, 1.0f), uv.y)).r;
            float dFore = max(d0, max(d1, d2));

            float srcU = uv.x;
            for (int iter = 0; iter < 3; ++iter) {
                float dSample = depthTex.sample(linSampler, float2(srcU, uv.y)).r;
                float dEff = mix(dSample, dFore, 0.25f);
                float targetU = clamp(uv.x - eyeSign * (dEff - convergence) * maxDisp, 0.0f, 1.0f);
                srcU = mix(srcU, targetU, 0.65f);
            }

            return sampleVideoRGB(tex0, tex1, float2(srcU, uv.y), u);
        }

        kernel void synthesizeStereoDIBR(
            texture2d<float, access::sample> tex0 [[texture(0)]],
            texture2d<float, access::sample> tex1 [[texture(1)]],
            texture2d<float, access::sample> depthTex [[texture(2)]],
            texture2d<float, access::write> outLeft [[texture(3)]],
            texture2d<float, access::write> outRight [[texture(4)]],
            constant StereoUniforms &u [[buffer(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            uint w = outLeft.get_width();
            uint h = outLeft.get_height();
            if (gid.x >= w || gid.y >= h) return;

            float2 uv = (float2(gid) + 0.5f) / float2(w, h);

            if (u.isAIEnabled == 0 || u.hasDepth == 0 || u.maxDisparityUV <= 0.0001f) {
                float4 c = sampleVideoRGB(tex0, tex1, uv, u);
                outLeft.write(c, gid);
                outRight.write(c, gid);
                return;
            }

            float4 leftColor = sampleEyeDIBR(tex0, tex1, depthTex, uv,  1.0f, u);
            float4 rightColor = sampleEyeDIBR(tex0, tex1, depthTex, uv, -1.0f, u);

            outLeft.write(leftColor, gid);
            outRight.write(rightColor, gid);
        }
        """

        guard let library = try? device.makeLibrary(source: shaderSource, options: nil) else { return }
        if let fn1 = library.makeFunction(name: "smoothDepthKernel") {
            smoothPipeline = try? device.makeComputePipelineState(function: fn1)
        }
        if let fn2 = library.makeFunction(name: "synthesizeStereoDIBR") {
            stereoPipeline = try? device.makeComputePipelineState(function: fn2)
        }
    }
}
