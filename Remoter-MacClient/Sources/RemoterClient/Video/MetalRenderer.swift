import AppKit
import Carbon.HIToolbox
import Metal
import MetalKit
import CoreVideo
import QuartzCore
import simd

/// Zero-copy Metal video renderer (`MTKView` subclass) supporting NV12 (`IOSurface` / `CVMetalTextureCache`)
/// and BGRA (`kCVPixelFormatType_32BGRA`) `CVPixelBuffer`s via inline-compiled MSL shaders,
/// plus native macOS `NSTextInputClient` local IME composition.
public final class MetalRendererView: MTKView, MTKViewDelegate, NSTextInputClient {

    // MARK: - Public Properties

    public var scaleMode: ScaleMode = .fit {
        didSet {
            if scaleMode != oldValue {
                needsDisplay = true
            }
        }
    }

    public var sharpness: SharpnessLevel = .low {
        didSet {
            if sharpness != oldValue {
                needsDisplay = true
            }
        }
    }

    public var toneMap: Bool = false {
        didSet {
            if toneMap != oldValue {
                needsDisplay = true
            }
        }
    }

    public var videoSize: CGSize {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return _videoSize
    }

    /// Exact active video rect in view-local coordinates (matching the rendered NDC quad).
    public var videoRect: NSRect {
        let size = videoSize
        let scale = computeNDCScale(viewSize: bounds.size, videoSize: size)
        let w = bounds.width * CGFloat(scale.x)
        let h = bounds.height * CGFloat(scale.y)
        let x = (bounds.width - w) * 0.5
        let y = (bounds.height - h) * 0.5
        return NSRect(x: x, y: y, width: w, height: h)
    }

    public var onVideoSizeChanged: ((CGSize) -> Void)?

    public var targetFPS: Int {
        get { preferredFramesPerSecond }
        set { preferredFramesPerSecond = max(1, min(240, newValue)) }
    }

    public var vsyncEnabled: Bool {
        get { (layer as? CAMetalLayer)?.displaySyncEnabled ?? true }
        set { (layer as? CAMetalLayer)?.displaySyncEnabled = newValue }
    }

    /// Optional input manager attached directly to this view for mouse/keyboard/scroll event forwarding.
    public weak var inputManager: InputManager?

    /// Fired when local macOS IME commits composed text or non-ASCII characters (sent via `text_input`).
    public var onImeTextCommitted: ((String) -> Void)?
    /// Fired when local macOS IME pre-edit/marked composition string changes (empty string clears echo pill).
    public var onImeCompositionChanged: ((String) -> Void)?
    /// Optional screen-space anchor rect provider for the macOS IME candidate window.
    public var imeCandidateAnchorRectProvider: (() -> NSRect?)?
    /// Fired when a local file drag enters/exits the video view.
    public var onFileDragHoverChanged: ((Bool) -> Void)?
    /// Fired when regular local files are dropped onto the video view.
    public var onFilesDropped: (([URL]) -> Void)?

    // MARK: - Private IME State

    private var markedTextStorage: String = ""
    private var markedRangeStorage: NSRange = NSRange(location: NSNotFound, length: 0)
    private var selectedRangeStorage: NSRange = NSRange(location: 0, length: 0)
    private var imeHandledCurrentKeyDown: Bool = false
    private var wasComposingBeforeKeyDown: Bool = false
    private var currentKeyDownEvent: NSEvent?
    private var imeSwallowedKeyCodes: Set<UInt16> = []

    // MARK: - Private Metal State

    private struct VertexUniforms {
        var scale: SIMD2<Float>
    }

    private struct YUVFragmentUniforms {
        var colorMatrix: simd_float3x3
        var texelSize: SIMD2<Float>
        var yOffset: Float
        var sharpness: Float
        var isFullRange: UInt32
        var toneMap: UInt32
    }

    private struct BGRAFragmentUniforms {
        var texelSize: SIMD2<Float>
        var sharpness: Float
        var toneMap: UInt32
    }

    private var commandQueue: MTLCommandQueue?
    private var nv12PipelineState: MTLRenderPipelineState?
    private var bgraPipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?

    private let bufferLock = NSLock()
    private var currentPixelBuffer: CVPixelBuffer?
    private var _videoSize: CGSize = .zero
    private var hasPendingDraw: Bool = false

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexUniforms {
        float2 scale;
    };

    struct YUVUniforms {
        float3x3 colorMatrix;
        float2 texelSize;
        float yOffset;
        float sharpness;
        uint isFullRange;
        uint toneMap;
    };

    struct BGRAUniforms {
        float2 texelSize;
        float sharpness;
        uint toneMap;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 texCoords;
    };

    inline float3 acesFilmic(float3 x) {
        const float a = 2.51;
        const float b = 0.03;
        const float c = 2.43;
        const float d = 0.59;
        const float e = 0.14;
        return clamp((x * (a * x + b)) / (x * (c * x + d) + e), 0.0, 1.0);
    }

    inline float3 applyCAS(float3 e, float3 b, float3 d, float3 f, float3 h, float sharpness) {
        float3 mnRGB = min(min(min(d, e), min(f, b)), h);
        float3 mxRGB = max(max(max(d, e), max(f, b)), h);
        float3 rcpMxRGB = 1.0 / max(mxRGB, float3(1e-5));
        float3 ampRGB = clamp(min(mnRGB, 1.0 - mxRGB) * rcpMxRGB, 0.0, 1.0);
        ampRGB = sqrt(ampRGB);
        float peak = -1.0 / mix(8.0, 5.0, clamp(sharpness, 0.0, 1.0));
        float3 wRGB = ampRGB * peak;
        float3 rcpWeightRGB = 1.0 / (1.0 + 4.0 * wRGB);
        return clamp(((b + d + f + h) * wRGB + e) * rcpWeightRGB, 0.0, 1.0);
    }

    inline float3 applyToneMap(float3 color) {
        float3 linear = pow(max(color, float3(0.0)), float3(2.2));
        float3 mapped = acesFilmic(linear * 1.15);
        return pow(mapped, float3(1.0 / 2.2));
    }

    inline float3 sampleNV12RGB(
        texture2d<float, access::sample> yTex,
        texture2d<float, access::sample> uvTex,
        sampler s,
        float2 uvCoord,
        constant YUVUniforms &uniforms
    ) {
        float y = yTex.sample(s, uvCoord).r - uniforms.yOffset;
        float2 uv = uvTex.sample(s, uvCoord).rg - float2(0.5, 0.5);
        return clamp(uniforms.colorMatrix * float3(y, uv.x, uv.y), 0.0, 1.0);
    }

    // 5-tap optimized Catmull-Rom Bicubic sampling leveraging hardware linear filtering.
    // Exact identity at 1:1 texel centers; razor-sharp at Retina / windowed non-1:1 scaling.
    inline float3 sampleNV12CatmullRom(
        texture2d<float, access::sample> yTex,
        texture2d<float, access::sample> uvTex,
        sampler s,
        float2 uvCoord,
        constant YUVUniforms &uniforms
    ) {
        float2 texelSize = uniforms.texelSize;
        float2 texSize = 1.0 / max(texelSize, float2(1e-6));
        float2 samplePos = uvCoord * texSize;
        float2 tc1 = floor(samplePos - 0.5) + 0.5;
        float2 f = samplePos - tc1;
        float2 f2 = f * f;
        float2 f3 = f2 * f;

        float2 w0 = f2 - 0.5 * (f3 + f);
        float2 w1 = 1.5 * f3 - 2.5 * f2 + 1.0;
        float2 w3 = 0.5 * (f3 - f2);
        float2 w2 = 1.0 - w0 - w1 - w3;

        float2 w12 = w1 + w2;
        float2 offset12 = w2 / max(w12, float2(1e-5));

        float2 tc0  = (tc1 - 1.0) * texelSize;
        float2 tc3  = (tc1 + 2.0) * texelSize;
        float2 tc12 = (tc1 + offset12) * texelSize;

        float wtTop    = w12.x * w0.y;
        float wtLeft   = w0.x  * w12.y;
        float wtCenter = w12.x * w12.y;
        float wtRight  = w3.x  * w12.y;
        float wtBottom = w12.x * w3.y;
        float wtSum    = wtTop + wtLeft + wtCenter + wtRight + wtBottom;

        float3 result =
            sampleNV12RGB(yTex, uvTex, s, float2(tc12.x, tc0.y),  uniforms) * wtTop +
            sampleNV12RGB(yTex, uvTex, s, float2(tc0.x,  tc12.y), uniforms) * wtLeft +
            sampleNV12RGB(yTex, uvTex, s, float2(tc12.x, tc12.y), uniforms) * wtCenter +
            sampleNV12RGB(yTex, uvTex, s, float2(tc3.x,  tc12.y), uniforms) * wtRight +
            sampleNV12RGB(yTex, uvTex, s, float2(tc12.x, tc3.y),  uniforms) * wtBottom;

        return clamp(result / max(wtSum, 1e-5), 0.0, 1.0);
    }

    inline float3 sampleBGRACatmullRom(
        texture2d<float, access::sample> bgraTex,
        sampler s,
        float2 uvCoord,
        float2 texelSize
    ) {
        float2 texSize = 1.0 / max(texelSize, float2(1e-6));
        float2 samplePos = uvCoord * texSize;
        float2 tc1 = floor(samplePos - 0.5) + 0.5;
        float2 f = samplePos - tc1;
        float2 f2 = f * f;
        float2 f3 = f2 * f;

        float2 w0 = f2 - 0.5 * (f3 + f);
        float2 w1 = 1.5 * f3 - 2.5 * f2 + 1.0;
        float2 w3 = 0.5 * (f3 - f2);
        float2 w2 = 1.0 - w0 - w1 - w3;

        float2 w12 = w1 + w2;
        float2 offset12 = w2 / max(w12, float2(1e-5));

        float2 tc0  = (tc1 - 1.0) * texelSize;
        float2 tc3  = (tc1 + 2.0) * texelSize;
        float2 tc12 = (tc1 + offset12) * texelSize;

        float wtTop    = w12.x * w0.y;
        float wtLeft   = w0.x  * w12.y;
        float wtCenter = w12.x * w12.y;
        float wtRight  = w3.x  * w12.y;
        float wtBottom = w12.x * w3.y;
        float wtSum    = wtTop + wtLeft + wtCenter + wtRight + wtBottom;

        float3 result =
            bgraTex.sample(s, float2(tc12.x, tc0.y)).rgb  * wtTop +
            bgraTex.sample(s, float2(tc0.x,  tc12.y)).rgb * wtLeft +
            bgraTex.sample(s, float2(tc12.x, tc12.y)).rgb * wtCenter +
            bgraTex.sample(s, float2(tc3.x,  tc12.y)).rgb * wtRight +
            bgraTex.sample(s, float2(tc12.x, tc3.y)).rgb  * wtBottom;

        return clamp(result / max(wtSum, 1e-5), 0.0, 1.0);
    }

    vertex VertexOut remoterVertexShader(
        uint vertexID [[vertex_id]],
        constant VertexUniforms &uniforms [[buffer(0)]]
    ) {
        constexpr float2 positions[4] = {
            float2(-1.0,  1.0),
            float2( 1.0,  1.0),
            float2(-1.0, -1.0),
            float2( 1.0, -1.0)
        };
        constexpr float2 uvs[4] = {
            float2(0.0, 0.0),
            float2(1.0, 0.0),
            float2(0.0, 1.0),
            float2(1.0, 1.0)
        };
        VertexOut out;
        out.position = float4(positions[vertexID] * uniforms.scale, 0.0, 1.0);
        out.texCoords = uvs[vertexID];
        return out;
    }

    fragment float4 remoterNV12FragmentShader(
        VertexOut in [[stage_in]],
        texture2d<float, access::sample> yTex [[texture(0)]],
        texture2d<float, access::sample> uvTex [[texture(1)]],
        constant YUVUniforms &uniforms [[buffer(0)]]
    ) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float3 e = sampleNV12CatmullRom(yTex, uvTex, s, in.texCoords, uniforms);
        float3 color = e;

        if (uniforms.sharpness > 0.001) {
            float2 ts = uniforms.texelSize;
            float3 b = sampleNV12RGB(yTex, uvTex, s, in.texCoords + float2(0.0, -ts.y), uniforms);
            float3 d = sampleNV12RGB(yTex, uvTex, s, in.texCoords + float2(-ts.x, 0.0), uniforms);
            float3 f = sampleNV12RGB(yTex, uvTex, s, in.texCoords + float2(ts.x, 0.0), uniforms);
            float3 h = sampleNV12RGB(yTex, uvTex, s, in.texCoords + float2(0.0, ts.y), uniforms);
            color = applyCAS(e, b, d, f, h, uniforms.sharpness);
        }

        if (uniforms.toneMap != 0) {
            color = applyToneMap(color);
        }

        return float4(color, 1.0);
    }

    fragment float4 remoterBGRAFragmentShader(
        VertexOut in [[stage_in]],
        texture2d<float, access::sample> bgraTex [[texture(0)]],
        constant BGRAUniforms &uniforms [[buffer(0)]]
    ) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float3 e = sampleBGRACatmullRom(bgraTex, s, in.texCoords, uniforms.texelSize);
        float3 color = e;

        if (uniforms.sharpness > 0.001) {
            float2 ts = uniforms.texelSize;
            float3 b = bgraTex.sample(s, in.texCoords + float2(0.0, -ts.y)).rgb;
            float3 d = bgraTex.sample(s, in.texCoords + float2(-ts.x, 0.0)).rgb;
            float3 f = bgraTex.sample(s, in.texCoords + float2(ts.x, 0.0)).rgb;
            float3 h = bgraTex.sample(s, in.texCoords + float2(0.0, ts.y)).rgb;
            color = applyCAS(e, b, d, f, h, uniforms.sharpness);
        }

        if (uniforms.toneMap != 0) {
            color = applyToneMap(color);
        }

        return float4(color, 1.0);
    }
    """

    // BT.709 Video Range (16..235 / 16..240)
    private static let bt709VideoMatrix = simd_float3x3(columns: (
        SIMD3<Float>(1.164383, 1.164383, 1.164383),
        SIMD3<Float>(0.000000, -0.213249, 2.112402),
        SIMD3<Float>(1.792741, -0.532909, 0.000000)
    ))

    // BT.709 Full Range (0..255)
    private static let bt709FullMatrix = simd_float3x3(columns: (
        SIMD3<Float>(1.000000, 1.000000, 1.000000),
        SIMD3<Float>(0.000000, -0.187324, 1.855600),
        SIMD3<Float>(1.574800, -0.468124, 0.000000)
    ))

    // BT.601 Video Range
    private static let bt601VideoMatrix = simd_float3x3(columns: (
        SIMD3<Float>(1.164383, 1.164383, 1.164383),
        SIMD3<Float>(0.000000, -0.391762, 2.017232),
        SIMD3<Float>(1.596027, -0.812968, 0.000000)
    ))

    // BT.601 Full Range
    private static let bt601FullMatrix = simd_float3x3(columns: (
        SIMD3<Float>(1.000000, 1.000000, 1.000000),
        SIMD3<Float>(0.000000, -0.344136, 1.772000),
        SIMD3<Float>(1.402000, -0.714136, 0.000000)
    ))

    // MARK: - Init

    public init(frame: NSRect) {
        let metalDevice = MTLCreateSystemDefaultDevice()
        super.init(frame: frame, device: metalDevice)
        registerForDraggedTypes([.fileURL])
        if let metalDevice {
            configureMetal(device: metalDevice)
        }
    }

    public required init(coder: NSCoder) {
        let metalDevice = MTLCreateSystemDefaultDevice()
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
        self.device = metalDevice
        if let metalDevice {
            configureMetal(device: metalDevice)
        }
    }

    private func configureMetal(device: MTLDevice) {
        self.delegate = self
        self.colorPixelFormat = .bgra8Unorm
        if let metalLayer = self.layer as? CAMetalLayer {
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        }
        updateClearColor()
        self.isPaused = true
        self.enableSetNeedsDisplay = true
        self.framebufferOnly = true

        self.commandQueue = device.makeCommandQueue()
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)

        do {
            let library = try device.makeLibrary(source: Self.mslSource, options: nil)
            let vertexFn = library.makeFunction(name: "remoterVertexShader")

            if let nv12Frag = library.makeFunction(name: "remoterNV12FragmentShader") {
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vertexFn
                desc.fragmentFunction = nv12Frag
                desc.colorAttachments[0].pixelFormat = self.colorPixelFormat
                self.nv12PipelineState = try device.makeRenderPipelineState(descriptor: desc)
            }

            if let bgraFrag = library.makeFunction(name: "remoterBGRAFragmentShader") {
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vertexFn
                desc.fragmentFunction = bgraFrag
                desc.colorAttachments[0].pixelFormat = self.colorPixelFormat
                self.bgraPipelineState = try device.makeRenderPipelineState(descriptor: desc)
            }
        } catch {
            NSLog("MetalRendererView: Failed to compile MSL pipelines: %@", error.localizedDescription)
        }
    }

    /// Letterbox color follows the theme (Web `--canvas-surround`): near-black in dark, neutral gray in light.
    private func updateClearColor() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        self.clearColor = isDark
            ? MTLClearColor(red: 0.043, green: 0.051, blue: 0.067, alpha: 1.0)
            : MTLClearColor(red: 0.902, green: 0.969, blue: 0.961, alpha: 1.0)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateClearColor()
        needsDisplay = true
    }

    // MARK: - Public Frame & Coordinate API

    /// Thread-safe frame update called from `VideoDecoder.onDecodedFrame`.
    public func updateFrame(_ pixelBuffer: CVPixelBuffer) {
        let w = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let h = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        let newSize = CGSize(width: w, height: h)

        var sizeChanged = false
        var shouldScheduleDraw = false
        bufferLock.lock()
        currentPixelBuffer = pixelBuffer
        if w > 0, h > 0, _videoSize != newSize {
            _videoSize = newSize
            sizeChanged = true
        }
        if !hasPendingDraw {
            hasPendingDraw = true
            shouldScheduleDraw = true
        }
        bufferLock.unlock()

        if sizeChanged || shouldScheduleDraw {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if sizeChanged {
                    self.onVideoSizeChanged?(newSize)
                }
                if shouldScheduleDraw {
                    self.bufferLock.lock()
                    self.hasPendingDraw = false
                    self.bufferLock.unlock()
                    self.needsDisplay = true
                }
            }
        }
    }

    /// Clears the displayed frame (e.g., on disconnect).
    public func clearFrame() {
        bufferLock.lock()
        currentPixelBuffer = nil
        _videoSize = .zero
        let shouldSchedule = !hasPendingDraw
        if shouldSchedule {
            hasPendingDraw = true
        }
        bufferLock.unlock()

        if Thread.isMainThread {
            bufferLock.lock()
            hasPendingDraw = false
            bufferLock.unlock()
            needsDisplay = true
        } else if shouldSchedule {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.bufferLock.lock()
                self.hasPendingDraw = false
                self.bufferLock.unlock()
                self.needsDisplay = true
            }
        }
    }

    /// Maps a point in view-local coordinates (AppKit bottom-left origin) to normalized remote coordinates
    /// `(x, y)` in `[0.0, 1.0]` with top-left `(0, 0)` and bottom-right `(1, 1)`.
    /// Accounts accurately for `.fit` letterboxing, `.stretch`, and `.original` scaling.
    public func normalizePoint(_ viewPoint: NSPoint) -> (Double, Double)? {
        let rect = videoRect
        guard rect.width > 0, rect.height > 0 else { return nil }

        let nx = Double((viewPoint.x - rect.origin.x) / rect.width)
        let ny: Double
        if isFlipped {
            ny = Double((viewPoint.y - rect.origin.y) / rect.height)
        } else {
            ny = Double(1.0 - ((viewPoint.y - rect.origin.y) / rect.height))
        }

        return (min(1.0, max(0.0, nx)), min(1.0, max(0.0, ny)))
    }

    /// `normalizePoint` 的反向：把归一化远端坐标 `(x, y)`（左上角为原点）换算成视图本地坐标。
    public func denormalizePoint(x: Double, y: Double) -> NSPoint {
        let rect = videoRect
        let px = rect.origin.x + CGFloat(x) * rect.width
        let py = isFlipped
            ? rect.origin.y + CGFloat(y) * rect.height
            : rect.origin.y + (1.0 - CGFloat(y)) * rect.height
        return NSPoint(x: px, y: py)
    }

    /// Convenience helper converting an `NSEvent.locationInWindow` directly to normalized remote coordinates.
    public func normalizeWindowPoint(_ windowPoint: NSPoint) -> (Double, Double)? {
        let local = convert(windowPoint, from: nil)
        return normalizePoint(local)
    }

    // MARK: - Layout Math

    private func computeNDCScale(viewSize: CGSize, videoSize: CGSize) -> SIMD2<Float> {
        guard viewSize.width > 0, viewSize.height > 0,
              videoSize.width > 0, videoSize.height > 0 else {
            return SIMD2<Float>(1.0, 1.0)
        }

        switch scaleMode {
        case .stretch:
            return SIMD2<Float>(1.0, 1.0)
        case .fit:
            let viewAspect = viewSize.width / viewSize.height
            let videoAspect = videoSize.width / videoSize.height
            if videoAspect > viewAspect {
                return SIMD2<Float>(1.0, Float(viewAspect / videoAspect))
            } else {
                return SIMD2<Float>(Float(videoAspect / viewAspect), 1.0)
            }
        case .original:
            let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            let pixelViewW = viewSize.width * backingScale
            let pixelViewH = viewSize.height * backingScale
            guard pixelViewW > 0, pixelViewH > 0 else { return SIMD2<Float>(1.0, 1.0) }
            return SIMD2<Float>(Float(videoSize.width / pixelViewW), Float(videoSize.height / pixelViewH))
        }
    }

    // MARK: - MTKViewDelegate

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        needsDisplay = true
    }

    public func draw(in view: MTKView) {
        bufferLock.lock()
        let pixelBuffer = currentPixelBuffer
        let currentSize = _videoSize
        bufferLock.unlock()

        guard let device = self.device,
              let commandQueue = self.commandQueue,
              let renderPassDesc = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable else {
            return
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDesc) else {
            return
        }

        if let pixelBuffer {
            let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
            var vertexUniforms = VertexUniforms(scale: computeNDCScale(viewSize: bounds.size, videoSize: currentSize))

            if pixelFormat == kCVPixelFormatType_32BGRA {
                drawBGRA(
                    pixelBuffer: pixelBuffer,
                    device: device,
                    encoder: encoder,
                    vertexUniforms: &vertexUniforms
                )
            } else {
                drawNV12(
                    pixelBuffer: pixelBuffer,
                    pixelFormat: pixelFormat,
                    device: device,
                    encoder: encoder,
                    vertexUniforms: &vertexUniforms
                )
            }
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()

        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    private func drawNV12(
        pixelBuffer: CVPixelBuffer,
        pixelFormat: OSType,
        device: MTLDevice,
        encoder: MTLRenderCommandEncoder,
        vertexUniforms: inout VertexUniforms
    ) {
        guard let pipeline = nv12PipelineState else { return }

        var yTexture: MTLTexture?
        var uvTexture: MTLTexture?
        // Retain CVMetalTexture handles until draw completes
        var cvYRef: CVMetalTexture?
        var cvUVRef: CVMetalTexture?

        let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let uvW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let uvH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        guard yW > 0, yH > 0, uvW > 0, uvH > 0 else { return }

        let is10Bit = (
            pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
            pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
            pixelFormat == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange ||
            pixelFormat == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
        )
        let yPixelFormat: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
        let uvPixelFormat: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm

        if let surfaceRef = CVPixelBufferGetIOSurface(pixelBuffer) {
            let surface = surfaceRef.takeUnretainedValue()
            let yDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: yPixelFormat, width: yW, height: yH, mipmapped: false)
            yDesc.usage = [.shaderRead]
            yTexture = device.makeTexture(descriptor: yDesc, iosurface: surface, plane: 0)

            let uvDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: uvPixelFormat, width: uvW, height: uvH, mipmapped: false)
            uvDesc.usage = [.shaderRead]
            uvTexture = device.makeTexture(descriptor: uvDesc, iosurface: surface, plane: 1)
        }

        if (yTexture == nil || uvTexture == nil), let cache = textureCache {
            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nil, yPixelFormat, yW, yH, 0, &cvYRef
            )
            if let cvYRef { yTexture = CVMetalTextureGetTexture(cvYRef) }

            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nil, uvPixelFormat, uvW, uvH, 1, &cvUVRef
            )
            if let cvUVRef { uvTexture = CVMetalTextureGetTexture(cvUVRef) }
        }

        guard let yTex = yTexture, let uvTex = uvTexture else { return }

        let isFullRange = (
            pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
            pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
            pixelFormat == kCVPixelFormatType_444YpCbCr8BiPlanarFullRange ||
            pixelFormat == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
        )
        let isBT601 = isBT601ColorMatrix(pixelBuffer)
        let matrix: simd_float3x3
        if isBT601 {
            matrix = isFullRange ? Self.bt601FullMatrix : Self.bt601VideoMatrix
        } else {
            matrix = isFullRange ? Self.bt709FullMatrix : Self.bt709VideoMatrix
        }

        var yuvUniforms = YUVFragmentUniforms(
            colorMatrix: matrix,
            texelSize: SIMD2<Float>(1.0 / Float(yW), 1.0 / Float(yH)),
            yOffset: isFullRange ? 0.0 : (16.0 / 255.0),
            sharpness: sharpness.strength,
            isFullRange: isFullRange ? 1 : 0,
            toneMap: toneMap ? 1 : 0
        )

        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&vertexUniforms, length: MemoryLayout<VertexUniforms>.size, index: 0)
        encoder.setFragmentTexture(yTex, index: 0)
        encoder.setFragmentTexture(uvTex, index: 1)
        encoder.setFragmentBytes(&yuvUniforms, length: MemoryLayout<YUVFragmentUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func drawBGRA(
        pixelBuffer: CVPixelBuffer,
        device: MTLDevice,
        encoder: MTLRenderCommandEncoder,
        vertexUniforms: inout VertexUniforms
    ) {
        guard let pipeline = bgraPipelineState else { return }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0 else { return }

        var bgraTexture: MTLTexture?
        var cvRef: CVMetalTexture?

        if let surfaceRef = CVPixelBufferGetIOSurface(pixelBuffer) {
            let surface = surfaceRef.takeUnretainedValue()
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            desc.usage = [.shaderRead]
            bgraTexture = device.makeTexture(descriptor: desc, iosurface: surface, plane: 0)
        }

        if bgraTexture == nil, let cache = textureCache {
            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &cvRef
            )
            if let cvRef { bgraTexture = CVMetalTextureGetTexture(cvRef) }
        }

        guard let tex = bgraTexture else { return }

        var bgraUniforms = BGRAFragmentUniforms(
            texelSize: SIMD2<Float>(1.0 / Float(w), 1.0 / Float(h)),
            sharpness: sharpness.strength,
            toneMap: toneMap ? 1 : 0
        )

        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&vertexUniforms, length: MemoryLayout<VertexUniforms>.size, index: 0)
        encoder.setFragmentTexture(tex, index: 0)
        encoder.setFragmentBytes(&bgraUniforms, length: MemoryLayout<BGRAFragmentUniforms>.size, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func isBT601ColorMatrix(_ pixelBuffer: CVPixelBuffer) -> Bool {
        guard let attachment = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) else {
            return false
        }
        let matrixName = attachment as! CFString
        return CFStringCompare(matrixName, kCVImageBufferYCbCrMatrix_ITU_R_601_4, []) == .compareEqualTo
    }

    // MARK: - AppKit Responder & Tracking Area Forwarding

    public override var acceptsFirstResponder: Bool { true }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let options: NSTrackingArea.Options = [
            .mouseMoved,
            .mouseEnteredAndExited,
            .activeInKeyWindow,
            .inVisibleRect
        ]
        addTrackingArea(NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil))
    }

    public override func mouseMoved(with event: NSEvent) {
        inputManager?.handleMouseMoved(event)
    }

    public override func mouseDragged(with event: NSEvent) {
        inputManager?.handleMouseDragged(event, button: "left")
    }

    public override func rightMouseDragged(with event: NSEvent) {
        inputManager?.handleMouseDragged(event, button: "right")
    }

    public override func otherMouseDragged(with event: NSEvent) {
        inputManager?.handleMouseDragged(event, button: InputManager.otherButtonName(event.buttonNumber))
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        inputManager?.handleMouseDown(event, button: "left")
    }

    public override func mouseUp(with event: NSEvent) {
        inputManager?.handleMouseUp(event, button: "left")
    }

    public override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        inputManager?.handleMouseDown(event, button: "right")
    }

    public override func rightMouseUp(with event: NSEvent) {
        inputManager?.handleMouseUp(event, button: "right")
    }

    public override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        inputManager?.handleMouseDown(event, button: InputManager.otherButtonName(event.buttonNumber))
    }

    public override func otherMouseUp(with event: NSEvent) {
        inputManager?.handleMouseUp(event, button: InputManager.otherButtonName(event.buttonNumber))
    }

    public override func scrollWheel(with event: NSEvent) {
        inputManager?.handleScrollWheel(event)
    }

    public override func keyDown(with event: NSEvent) {
        // 输入法统一走控制端（本机）：可打印键交给本地输入法（interpretKeyEvents），
        // 组好的文字由 insertText 以 text_input 发给被控端，被控端输入法不参与。
        // 原始键码只用于：快捷键（⌘/⌃/⌥）、游戏鼠标（指针锁定）、非组词时的控制键（回车/方向键/功能键等）。
        guard let inputManager else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let composing = hasMarkedText()
        let isShortcut = flags.contains(.command) || flags.contains(.control) || flags.contains(.option)
        if inputManager.isPointerLocked || inputManager.isViewOnly || (isShortcut && !composing)
            || (!composing && Self.isNonTextControlKey(event.keyCode)) {
            inputManager.handleKeyDown(event)
            return
        }

        imeHandledCurrentKeyDown = false
        wasComposingBeforeKeyDown = composing
        currentKeyDownEvent = event
        interpretKeyEvents([event])
        currentKeyDownEvent = nil
        wasComposingBeforeKeyDown = false

        if imeHandledCurrentKeyDown {
            // 这个键已被本地输入法消费：对应的 keyUp 也不能再作为原始键码发出去。
            imeSwallowedKeyCodes.insert(event.keyCode)
            return
        }
        inputManager.handleKeyDown(event)
    }

    public override func keyUp(with event: NSEvent) {
        if imeSwallowedKeyCodes.remove(event.keyCode) != nil { return }
        inputManager?.handleKeyUp(event)
    }

    public override func flagsChanged(with event: NSEvent) {
        inputManager?.handleFlagsChanged(event)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let inputManager, inputManager.shouldCaptureKeyEquivalent(event) {
            inputManager.handleKeyDown(event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    public func cancelImeComposition() {
        let hadMarked = !markedTextStorage.isEmpty
        markedTextStorage = ""
        markedRangeStorage = NSRange(location: NSNotFound, length: 0)
        selectedRangeStorage = NSRange(location: 0, length: 0)
        imeSwallowedKeyCodes.removeAll()
        inputContext?.discardMarkedText()
        if hadMarked {
            onImeCompositionChanged?("")
        }
    }

    // MARK: - NSTextInputClient (Controller-side Native IME)

    public func insertText(_ string: Any, replacementRange: NSRange) {
        let text: String
        if let s = string as? String {
            text = s
        } else if let attr = string as? NSAttributedString {
            text = attr.string
        } else {
            return
        }

        let hadMarked = !markedTextStorage.isEmpty
        markedTextStorage = ""
        markedRangeStorage = NSRange(location: NSNotFound, length: 0)
        selectedRangeStorage = NSRange(location: 0, length: 0)
        if hadMarked || wasComposingBeforeKeyDown {
            onImeCompositionChanged?("")
        }

        // Route all printable text (ASCII letters/digits/punctuation/space and CJK/IME)
        // via text_input (Unicode injection) so host IME state never intercepts plain typing.
        // Shortcuts (Cmd/Ctrl/Opt), control keys, and pointer-locked game input bypass
        // interpretKeyEvents in keyDown above and continue using raw keycodes.
        let isPureControl = !text.isEmpty && text.unicodeScalars.allSatisfy { $0.value < 0x20 || $0.value == 0x7F }
        if !text.isEmpty && !isPureControl {
            imeHandledCurrentKeyDown = true
            onImeTextCommitted?(text)
        } else if currentKeyDownEvent == nil || wasComposingBeforeKeyDown || hadMarked {
            imeHandledCurrentKeyDown = true
        }
    }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let text: String
        if let s = string as? String {
            text = s
        } else if let attr = string as? NSAttributedString {
            text = attr.string
        } else {
            text = ""
        }

        markedTextStorage = text
        let utf16Len = (text as NSString).length
        markedRangeStorage = utf16Len > 0
            ? NSRange(location: 0, length: utf16Len)
            : NSRange(location: NSNotFound, length: 0)
        selectedRangeStorage = selectedRange
        imeHandledCurrentKeyDown = true
        onImeCompositionChanged?(text)
    }

    public func unmarkText() {
        let hadMarked = !markedTextStorage.isEmpty
        markedTextStorage = ""
        markedRangeStorage = NSRange(location: NSNotFound, length: 0)
        selectedRangeStorage = NSRange(location: 0, length: 0)
        if hadMarked {
            onImeCompositionChanged?("")
        }
    }

    public func selectedRange() -> NSRange {
        selectedRangeStorage
    }

    public func markedRange() -> NSRange {
        markedRangeStorage
    }

    public func hasMarkedText() -> Bool {
        !markedTextStorage.isEmpty
    }

    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        if let provided = imeCandidateAnchorRectProvider?(), provided != .zero {
            return provided
        }
        guard let win = window else { return .zero }
        let localRect = NSRect(x: bounds.midX, y: 52, width: 1, height: 20)
        let winRect = convert(localRect, to: nil)
        return win.convertToScreen(winRect)
    }

    public func characterIndex(for point: NSPoint) -> Int {
        NSNotFound
    }

    public override func doCommand(by selector: Selector) {
        if hasMarkedText() || wasComposingBeforeKeyDown {
            imeHandledCurrentKeyDown = true
        }
    }

    private static func isNonTextControlKey(_ keyCode: UInt16) -> Bool {
        switch Int(keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab, kVK_Escape,
             kVK_Delete, kVK_ForwardDelete,
             kVK_LeftArrow, kVK_RightArrow, kVK_DownArrow, kVK_UpArrow,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_Help,
             kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
             kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
             kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18,
             kVK_F19, kVK_F20:
            return true
        default:
            return false
        }
    }

    // MARK: - Drag & Drop Local File Upload

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard hasFileURLs(in: sender) else { return [] }
        onFileDragHoverChanged?(true)
        return .copy
    }

    public override func draggingExited(_ sender: NSDraggingInfo?) {
        onFileDragHoverChanged?(false)
    }

    public override func draggingEnded(_ sender: NSDraggingInfo) {
        onFileDragHoverChanged?(false)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onFileDragHoverChanged?(false)
        guard let urls = extractRegularFileURLs(from: sender), !urls.isEmpty else { return false }
        onFilesDropped?(urls)
        return true
    }

    private func hasFileURLs(in info: NSDraggingInfo) -> Bool {
        info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    private func extractRegularFileURLs(from info: NSDraggingInfo) -> [URL]? {
        guard let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return nil
        }
        return urls.filter { url in
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }
}
