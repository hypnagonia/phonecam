import AVFoundation
import CoreImage
import QuartzCore
import CoreMotion
import Vision
import PhoneCamCore

/// Owns the capture session. All device configuration runs on `queue`.
final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureMetadataOutputObjectsDelegate,
                    AVCaptureDepthDataOutputDelegate {
    let session = AVCaptureSession()
    let queue = DispatchQueue(label: "cam.session")
    let videoQueue = DispatchQueue(label: "cam.video", qos: .userInteractive)
    let output = AVCaptureVideoDataOutput()
    let faces = AVCaptureMetadataOutput()
    // The "lidar" lens only (a trial): the scene's depth, measured by the LiDAR next to the main camera.
    let depthOut = AVCaptureDepthDataOutput()
    let depthQueue = DispatchQueue(label: "cam.depth", qos: .userInitiated)
    var depthMap: CVPixelBuffer?     // under `lock`: the newest depth map (disparity, 1 / metres, Float32)
    var focusDisparity = 0.0         // videoQueue: where the focus is, 1 / m (0 = not known yet)
    // The background (Depth lens): blur 0…1, its saturation −1…+0.5 and its light −1.5…+0.5 EV next to you. Under `lock`.
    var bokeh = 0.6, bgSat = -0.15, bgLight = -0.25
    var depthTime = 0.0, depthCount = 0 // under `lock`
    var depthUntil = 0.0             // under `lock`: the depth map is shown instead of the picture until then
    var faceMetering = false         // under `lock`: exposure is metered on the face's rectangle (iOS 26)
    var followFace = true          // on `queue`
    var lastFacePoint: CGPoint?
    var lastFaceTime = 0.0
    var faceSeen = 0.0             // CACurrentMediaTime of the last face
    var skinWB = true              // on `queue`: white balance driven by face skin colour
    var expLock = false            // on `queue`: exposure frozen at a 1/30 s shutter

    // Face rectangle shared with videoQueue (sensor-normalized, top-left origin).
    var faceRect: CGRect?
    var faceRectTime = 0.0
    var trackPoint: CGPoint?       // under `lock`: where auto-frame aims (sensor-normalized)
    var trackTime = 0.0
    var skinMeasureFrame = 0
    var userEV: Float = 0          // under `lock`: the EV slider
    var hlOffset: Float = 0        // videoQueue: highlight guard, added to the EV in auto exposure
    var faceLuma = (value: 0.0, time: 0.0) // videoQueue: brightness of the face centre (sRGB 0…1)
    var skinSeen = 0.0
    var faceHueDeg: Double?        // on `queue`: smoothed hue of the face (sRGB HSV degrees)
    var skinShift = 0.0            // on `queue`: hue rotation applied to skin tones, degrees
    var builtShift = 0.0           // on `queue`: skinShift the current cube was built with
    var skinWarm = 0.0             // on `queue`: -1 pinker … +1 more golden skin (±12° of hue)
    var input: AVCaptureDeviceInput?
    var device: AVCaptureDevice? { input?.device }
    let ci = CIContext(options: [.cacheIntermediates: false])
    var bitDepth = 8               // on `queue`: 10 when a 10-bit SDR format is in use

    /// ±0.75 of an 8-bit step, the same for R, G and B (luma only, no colour speckle), fixed in place so the
    /// encoder sees it as unchanging texture. Added just before 8-bit output to break gradients' steps.
    let dither: CIImage = {
        let a = 1.5 / 255
        return CIFilter(name: "CIRandomGenerator")!.outputImage!.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: a, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: a, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: a, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: -a / 2, y: -a / 2, z: -a / 2, w: 0),
        ])
    }()

    // Settings, touched only on `queue`.
    var lens = "wide"
    var fps = 30
    var pointsOn = false             // under `lock`: Auto tone also sets the black and white points (Apple Log only)
    var faceExpOn = true            // under `lock`: the developing exposure follows the face's brightness
    var logStops = 0.0              // videoQueue: what that has added so far, in stops (−1…+0.8)
    var chartUntil = 0.0            // under `lock`: the test chart is shown until then
    var logOn = false               // under `lock`: the frames arrive in Apple Log and are developed by `source`
    lazy var logCube = AppleLog.cubeData() // videoQueue
    // "log": Apple Log developed by PhoneCam (where the camera has it); "hdr": the iPhone's own picture with
    // video HDR, as before Apple Log (the Legacy tab). On `queue`.
    var proc = "log"
    // Developing: "" = PhoneCam's own, or the name of your Apple Log → Rec.709 .cube LUT. On `queue`.
    var lut = ""
    var devLUT: (data: Data, size: Int)? // under `lock`: that LUT as a colour cube
    var cap = "4k"                 // capture size: "4k" (sharpest crops) or "1080" (cooler, less battery)
    // Heat: while the iPhone is hot, capture drops to 1080p at 30 fps; the chosen settings come back once it
    // has been cool for a minute. On `queue`.
    var heatLimited = false
    var coolSince: Double?
    var effCap: String { heatLimited ? "1080" : cap }
    // Low light at 60 fps: the shutter can't be longer than 1/60 s, so in a dark room auto exposure runs at 30
    // fps (1/30 s, half the ISO noise) until it is bright again. On `queue`.
    var darkLimited = false
    var darkSince: Double?, brightSince: Double?
    // Lamps on mains power flicker: "auto" (from the phone's region), "50" or "60" Hz. On `queue`.
    var mains = "auto"
    var eyeCubeFor = -1.0                  // videoQueue
    var eyeCubeData: Data?                 // videoQueue
    var mainsHz: Int { mains == "50" ? 50 : mains == "60" ? 60 : Flicker.mainsHz(region: Locale.current.region?.identifier) }
    var effFps: Int { heatLimited || darkLimited ? min(fps, 30) : fps }
    var capPreset: AVCaptureSession.Preset {
        effCap == "1080" || !session.canSetSessionPreset(.hd4K3840x2160) ? .hd1920x1080 : .hd4K3840x2160
    }

    // Render settings, read on videoQueue, written on queue.
    let lock = NSLock()
    var rotation = 0
    var quality = 0.95
    var saturation = 1.2   // 0…2
    var vibrance = 0.35    // 0…1, under `lock`: weak colours richer, full ones left alone
    var contrast = 1.0     // 0.5…1.5
    var black = 0.0        // -0.1 (lift) … +0.1 (crush)
    var vignette = 0.0     // under `lock`: 0…1, 0 = off (nothing is added to the picture then)
    var warm = 0.0, tint = 0.0 // under `lock`: manual colour balance, -1…1 (warm: blue↔amber, tint: green↔magenta)
    var hsl = HSL()        // under `lock`: hue, saturation and luminance per colour
    // Auto accents (see Accents in PhoneCamCore): small colourful things in the background get richer.
    var accentsOn = false          // under `lock`
    // Teeth (Camera+Teeth.swift): whiter inside the open mouth, found with Vision face landmarks
    var teethAmount = 0.0          // under `lock`: 0…1, 0 = off (no landmarks run then)
    var mouth: Mouth?              // under `lock`, sensor-normalized
    var mouthTime = 0.0            // under `lock`
    var mouthBusy = false, mouthLastRun = 0.0 // under `lock`
    let mouthQueue = DispatchQueue(label: "cam.mouth", qos: .userInitiated)
    lazy var landmarks = VNDetectFaceLandmarksRequest()
    var teethCube: (amount: Double, data: Data)? // videoQueue
    var portraitOn = false         // under `lock`: HSL auto 2 (accents is on too): clothes, accent, calm room, tan
    var autoHue = [Double](repeating: 0, count: 8) // under `lock`: HSL auto 2's hue turns now
    var portraitHue = Accents.Tracker(), portraitSat = Accents.Tracker() // videoQueue
    var accentAmt = 0.6            // under `lock`: strength 0…1
    var autoSat = [Double](repeating: 0, count: 8) // under `lock`: the saturation the auto accents add now
    var accentTracker = Accents.Tracker() // videoQueue
    var accentFrame = 0                   // videoQueue
    var accentReset = false               // under `lock`: start the tracker afresh (turned on, scene reset)
    // Auto operator (see AutoOperator in PhoneCamCore).
    var steadyOn = true                   // on `queue`: hold auto exposure / white balance while the light is the same
    var expHold = AutoOperator.Hold(settle: 0.15, change: 0.6)   // on `queue`, EV
    var wbHold = AutoOperator.Hold(settle: 0.02, change: 0.08)   // on `queue`, relative gain change
    var wbRef: AVCaptureDevice.WhiteBalanceGains?                // on `queue`: gains last second / grey-world at hold
    var steadyExpHeld = false             // under `lock`
    var steadyWBHeld = false              // on `queue`
    var lightOn = true, lightAmt = 0.5    // under `lock`: face light and vignette
    var lightCenter = CGPoint(x: 0.5, y: 0.45), lightFace = 0.0, lightSize = 0.3 // videoQueue, smoothed
    var toneOn = true                     // under `lock`
    var autoTone = AutoOperator.Tone()    // under `lock`
    var toneTracker = AutoOperator.ToneTracker() // videoQueue
    var toneReset = false                 // under `lock`
    var hueCube: Data?     // 32³ colour cube for HSL, saturation and skin, rebuilt when they change
    var framing = true     // auto-frame: crop follows the face
    var level = true       // auto-level: rotate the picture so the horizon is straight
    var tilt = 0.0         // under `lock`: smoothed roll of the phone, radians (0 = level)
    var autoRot = true     // under `lock`: rotation follows how the phone is mounted
    var gravityDeg = 0.0   // under `lock`: angle of gravity in the phone's x-y plane (diagnostics)
    var orientation = OrientationTracker() // motion queue: a new mount must hold ~1 s
    let motion = CMMotionManager()
    var softZoom = 1.15    // crop factor while framing
    var window = CGRect(x: 0, y: 0, width: 1, height: 1) // last crop, sensor-normalized

    // Auto-frame smoothing, videoQueue only.
    var frameCenter = CGPoint(x: 0.5, y: 0.5)
    var framingMoving = false
    var framingGoal: CGPoint?       // the aim, smoothed (face detection jitters)
    var framingOutSince: Double?    // since when the aim has been outside the dead zone
    var framingLast = 0.0           // time of the last frame, for frame-rate independent smoothing

    var onFrame: ((Data, Bool) -> Void)?          // JPEG for /video: full (OBS Browser Source) or preview
    var wantsJPEG: () -> Bool = { false }
    var wantsPreview: () -> Bool = { false }
    var wantsHEVC: () -> Bool = { false }
    private(set) lazy var encoder = HEVCEncoder(ci: ci) // /hevc for the Mac camera

    var frameCount = 0
    var fpsStart = CACurrentMediaTime()
    /// Frame rate and timing diagnostics. Written on videoQueue, read on `queue` (/state) and the main thread
    /// (the iPhone screen), so only under `lock`: use `stats` / `updateStats`.
    struct Stats { var fps = 0.0, encMs = 0.0, anaMs = 0.0, pipeMs = 0.0 }
    private var statsStore = Stats()
    var stats: Stats { lock.withLock { statsStore } }
    func updateStats(_ change: (inout Stats) -> Void) { lock.withLock { change(&statsStore) } }

    // Sleep: with nobody watching for 30 s the capture stops (no heat, no battery); it starts again within
    // about a second when a viewer appears. Settings can still be changed while asleep.
    static let sleepAfter = 30.0
    var lastViewer = CACurrentMediaTime() // on `queue`
    var idleTimer: DispatchSourceTimer?
    var asleep = false               // on `queue`
    static var appState = "?"     // debug: the app's lifecycle, from UIApplication notifications
    var interrupted: String?         // on `queue`: why iOS stopped the camera (background, another app …); nil while it runs
    var restartAt = 0.0              // on `queue`: last start or restart of the session
    var lastFrameAt = 0.0            // under `lock`: time of the last frame from the sensor
    var sleepSoon = false                 // on `queue`: the Mac stopped the camera: sleep as soon as nobody watches
    var previewTick = 0 // videoQueue: the control-page preview gets every other frame

    // MARK: start

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else { return }
            self.queue.async {
                self.output.alwaysDiscardsLateVideoFrames = true
                self.output.setSampleBufferDelegate(self, queue: self.videoQueue)
                self.session.beginConfiguration()
                if self.session.canAddOutput(self.output) { self.session.addOutput(self.output) }
                if self.session.canAddOutput(self.faces) {
                    self.session.addOutput(self.faces)
                    self.faces.setMetadataObjectsDelegate(self, queue: self.queue)
                }
                self.session.commitConfiguration()
                self.switchLens("wide")
                var saved = Camera.saved() // last lens / resolution / rotation / quality …
                let exp = saved.removeValue(forKey: "exp")
                self.apply(saved)
                self.lockExposureLater(exp)
                self.session.startRunning()
                self.startMotion()
                self.restoreZoom() // startRunning resets the zoom factor
                self.restartAt = CACurrentMediaTime()
                self.observeSession()
                self.startSleepTimer()
            }
        }
    }

    // MARK: devices

    static let lensNames = ["ultra", "wide", "wide2", "tele", "front", "lidar"]
    /// "wide2" is the main camera at 2×: the centre of its 48-megapixel sensor read at full detail (a 48 mm view
    /// instead of 24 mm), not a stretched picture. The Zoom slider and auto-frame work on top of this.
    var lensBase: CGFloat { lens == "wide2" ? 2 : 1 }

    func findDevice(_ name: String) -> AVCaptureDevice? {
        switch name {
        case "ultra": return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        case "tele": return AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
        case "front": return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        case "lidar": return AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back)
        default: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        }
    }

    func switchLens(_ name: String) {
        resetSteady() // a new camera starts in auto exposure and white balance
        guard let d = findDevice(name), let inp = try? AVCaptureDeviceInput(device: d) else { return }
        session.beginConfiguration()
        let old = input
        if let old { session.removeInput(old) }
        if session.canAddInput(inp) {
            session.addInput(inp)
            input = inp
            lens = name
        } else if let old {
            session.addInput(old)
        }
        // Always 4K: auto-frame and the upright crop cut 1080p out of it, so they stay sharp.
        session.sessionPreset = capPreset
        session.removeOutput(depthOut)
        lock.withLock { depthMap = nil; depthCount = 0 }
        videoQueue.async { self.focusDisparity = 0 }
        if lens == "lidar", session.canAddOutput(depthOut) {
            session.addOutput(depthOut)
            depthOut.isFilteringEnabled = true           // holes filled, noise smoothed over time
            depthOut.alwaysDiscardsLateDepthData = true
            depthOut.setDelegate(self, callbackQueue: depthQueue)
        }
        use10Bit(d)
        if let c = output.connection(with: .video) {
            if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = .off } // less latency
            if c.isVideoRotationAngleSupported(0) { c.videoRotationAngle = 0 } // native sensor orientation = focus-point coordinates
            if c.isVideoMirroringSupported { c.automaticallyAdjustsVideoMirroring = false; c.isVideoMirrored = false }
        }
        // Faces, plus whole bodies as a fallback for auto-frame when the face is turned away or hidden.
        faces.metadataObjectTypes = [.face, .humanBody].filter { faces.availableMetadataObjectTypes.contains($0) }
        session.commitConfiguration()
        withDevice { d in
            if d.isLowLightBoostSupported { d.automaticallyEnablesLowLightBoostWhenAvailable = true }
            // Focus glides to a new distance instead of snapping and hunting past it, as a video camera's does.
            if d.isSmoothAutoFocusSupported { d.isSmoothAutoFocusEnabled = true }
            // Video HDR (the iPhone merges exposures and lifts shadows) has no place in Apple Log; a camera
            // without Log keeps the iPhone's normal picture.
            let isLog = d.activeColorSpace == .appleLog
            if d.activeFormat.isVideoHDRSupported {
                d.automaticallyAdjustsVideoHDREnabled = !isLog
                if isLog { d.isVideoHDREnabled = false }
            }
        }
        applyFps()
        restoreZoom()
    }

    /// 10-bit capture in plain sRGB (not HDR) when the camera offers it at 4K: the grading then works on
    /// smooth gradients instead of 8-bit steps. On iPhone the 10-bit 4:2:0 formats are HDR-only (HLG), but the
    /// 10-bit 4:2:2 ones (made for ProRes) also do sRGB. Falls back to the preset's 8-bit format.
    func use10Bit(_ d: AVCaptureDevice) {
        func maxFps(_ f: AVCaptureDevice.Format) -> Double { f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0 }
        for tenBit in [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange] {
            // The slowest format that still reaches the frame rate (fast modes may bin pixels).
            guard let fmt = d.formats.filter({ f in
                let dim = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                let (w, h): (Int32, Int32) = effCap == "1080" ? (1920, 1080) : (3840, 2160)
                return dim.width == w && dim.height == h
                    && CMFormatDescriptionGetMediaSubType(f.formatDescription) == tenBit
                    && f.supportedColorSpaces.contains(.sRGB) && maxFps(f) >= Double(effFps) - 0.1
                    && (lens != "lidar" || !f.supportedDepthDataFormats.isEmpty)
            }).min(by: { maxFps($0) < maxFps($1) }) else { continue }
            // The output lists the 10-bit pixel formats only once the camera is in a 10-bit mode.
            session.automaticallyConfiguresCaptureDeviceForWideColor = false
            session.sessionPreset = .inputPriority
            guard (try? d.lockForConfiguration()) != nil else { continue }
            d.activeFormat = fmt
            if lens == "lidar", let depth = fmt.supportedDepthDataFormats.first(where: {
                CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat32
            }) ?? fmt.supportedDepthDataFormats.last { d.activeDepthDataFormat = depth }
            // Apple Log where the camera has it (almost none of the iPhone's own processing; developed in `source`).
            d.activeColorSpace = proc == "log" && fmt.supportedColorSpaces.contains(.appleLog) ? .appleLog : .sRGB
            d.unlockForConfiguration()
            let isLog = d.activeColorSpace == .appleLog
            lock.withLock { logOn = isLog }
            if output.availableVideoPixelFormatTypes.contains(tenBit) {
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: tenBit]
                bitDepth = 10
                return
            }
        }
        // No 10-bit SDR mode: back to the 8-bit 4K preset.
        lock.withLock { logOn = false }
        bitDepth = 8
        output.videoSettings = nil
        session.sessionPreset = capPreset
    }

    func restoreZoom() {
        let z = Double(Camera.saved()["zoom"] ?? "") ?? 1
        if lock.withLock({ framing }) {
            // Framing crops in software from the full field of view; keep the optics wide.
            lock.withLock { softZoom = min(3, max(1.15, z)) }
            withDevice { d in d.videoZoomFactor = min(maxZoom(d), max(d.minAvailableVideoZoomFactor, lensBase)) }
        } else {
            withDevice { d in d.videoZoomFactor = min(maxZoom(d), max(d.minAvailableVideoZoomFactor, CGFloat(z) * lensBase)) }
        }
    }

    func applyFps() {
        guard let d = device else { return }
        let ok = d.activeFormat.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(effFps) - 0.5 }
        if !ok { fps = 30 }
        let f = effFps
        withDevice { d in
            d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(f))
            d.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(f))
        }
        encoder.setFrameRate(f)
    }

    func withDevice(_ body: (AVCaptureDevice) -> Void) {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        body(d)
    }


    /// videoQueue: a camera frame as a picture: `develop(undeveloped(pb))`. What the analysis reads (a face, a
    /// histogram): small pieces, so developing at the sensor's size costs nothing there.
    func source(_ pb: CVPixelBuffer) -> CIImage { develop(undeveloped(pb)) }

    /// videoQueue: the frame as the camera delivers it. Apple Log frames are taken as their raw code values (no
    /// colour management: Core Image does not know the curve).
    func undeveloped(_ pb: CVPixelBuffer) -> CIImage {
        lock.withLock({ logOn }) ? CIImage(cvPixelBuffer: pb, options: [.colorSpace: NSNull()]) : CIImage(cvPixelBuffer: pb)
    }

    /// videoQueue: Apple Log code values → a normal picture in linear light (anything else passes through), so
    /// everything after this, the analysis and the grading alike, sees a normal picture. The picture itself is
    /// cropped and scaled to 1080p first and developed after: a quarter of the pixels of a 4K frame go through
    /// the cube. (Scaling averages the log codes, not the light: a hair darker on fine bright detail, not visible.)
    func develop(_ raw0: CIImage) -> CIImage {
        guard lock.withLock({ logOn }) else { return raw0 }
        var raw = raw0
        if abs(logStops) > 0.01 {
            let o = AppleLog.codeOffset(stops: logStops)
            raw = raw.applyingFilter("CIColorMatrix", parameters: ["inputBiasVector": CIVector(x: o, y: o, z: o, w: 0)])
        }
        // Your LUT gives a finished Rec.709 picture (gamma-encoded, taken as sRGB like any video on a screen);
        // the rest of the chain works in linear light, as after the built-in developing.
        if let mine = lock.withLock({ devLUT }) {
            return raw.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": mine.size, "inputCubeData": mine.data])
                .applyingFilter("CISRGBToneCurveToLinear")
        }
        return raw
            .applyingFilter("CIColorCube", parameters: ["inputCubeDimension": 48, "inputCubeData": logCube])
    }

    // MARK: depth (the "lidar" lens, a trial)

    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData, timestamp: CMTime,
                         connection: AVCaptureConnection) {
        let d = depthData.depthDataType == kCVPixelFormatType_DisparityFloat32 ? depthData
            : depthData.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
        lock.withLock { depthMap = d.depthDataMap; depthTime = CACurrentMediaTime(); depthCount += 1 }
    }

    /// The depth map as a picture, 1920×1080 in sensor orientation: white = 0.5 m and nearer, black = far.
    static func depthPicture(_ map: CVPixelBuffer) -> CIImage {
        let img = CIImage(cvPixelBuffer: map)
        let k = CIVector(x: 0.5, y: 0, z: 0, w: 0)
        let grey = img.applyingFilter("CIColorMatrix", parameters: ["inputRVector": k, "inputGVector": k, "inputBVector": k,
                                                                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
            .applyingFilter("CIColorClamp")
        let e = img.extent
        return grey.transformed(by: CGAffineTransform(scaleX: CGFloat(HEVCEncoder.width) / e.width, y: CGFloat(HEVCEncoder.height) / e.height))
            .cropped(to: CGRect(x: 0, y: 0, width: HEVCEncoder.width, height: HEVCEncoder.height))
    }

    /// For the page: what the depth output delivers (size, how fresh, metres at the centre and the range).
    func depthInfo() -> String {
        guard lens == "lidar" else { return "" }
        let (map, t, n) = lock.withLock { (depthMap, depthTime, depthCount) }
        guard let map else { return "no depth yet" }
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map), row = CVPixelBufferGetBytesPerRow(map)
        guard let base = CVPixelBufferGetBaseAddress(map) else { return "\(w)x\(h)" }
        var lo = Float.infinity, hi = -Float.infinity, bad = 0
        for y in stride(from: 0, to: h, by: 4) {
            let p = (base + y * row).assumingMemoryBound(to: Float32.self)
            for x in stride(from: 0, to: w, by: 4) {
                let v = p[x]
                if v.isFinite, v > 0 { lo = min(lo, 1 / v); hi = max(hi, 1 / v) } else { bad += 1 }
            }
        }
        let c = 1 / (base + (h / 2) * row).assumingMemoryBound(to: Float32.self)[w / 2]
        let f = focusDisparity > 0 ? String(format: "focus %.2f m", 1 / focusDisparity) : "no focus yet"
        return String(format: "%@; %dx%d, centre %.2f m, range %.2f–%.2f m, %d%% missing, %.1f s old (%d maps)",
                      f, w, h, c, lo, hi, bad * 100 / max(1, (w / 4) * (h / 4)), CACurrentMediaTime() - t, n)
    }

    /// A test chart instead of the picture (`/set?chart=1`, for 12 s): twelve bars of known sRGB values, to check
    /// that what leaves the phone arrives unchanged at the Mac's camera. Nine greys, then red, green, blue.
    static let chartValues: [[Double]] = [0, 32, 64, 96, 128, 160, 192, 224, 255].map { [$0, $0, $0] }
        + [[200, 40, 40], [40, 200, 40], [40, 40, 200]]
    static let chart: CIImage = {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let w = CGFloat(HEVCEncoder.width) / CGFloat(chartValues.count), h = CGFloat(HEVCEncoder.height)
        var img = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: CGFloat(HEVCEncoder.width), height: h))
        for (i, v) in chartValues.enumerated() {
            let c = CIColor(red: v[0] / 255, green: v[1] / 255, blue: v[2] / 255, colorSpace: srgb) ?? .black
            img = CIImage(color: c).cropped(to: CGRect(x: CGFloat(i) * w, y: 0, width: w, height: h)).composited(over: img)
        }
        return img
    }()

    func state() -> [String: Any] {
        guard let d = device else { return ["ok": false] }
        let f = d.activeFormat
        let tt = d.temperatureAndTintValues(for: d.deviceWhiteBalanceGains)
        let st = stats
        let teeth: Double = lock.withLock { teethAmount }
        let mouthOpen: Bool = lock.withLock { CACurrentMediaTime() - mouthTime < 0.6 && (mouth?.open ?? 0) > 0.12 }
        let (rot, q, sat, con, blk) = lock.withLock { (rotation, quality, saturation, contrast, black) }
        func n(_ x: Double) -> Double { x.isFinite ? x : 0 }
        let focus: String
        switch d.focusMode {
        case .locked: focus = "lock"
        case .continuousAutoFocus: focus = "auto"
        default: focus = "once"
        }
        let exp: String
        switch d.exposureMode {
        case .custom: exp = expLock ? "lock" : "manual"
        case .locked: exp = lock.withLock { steadyExpHeld } ? "auto" : "lock"
        default: exp = "auto"
        }
        // (in a dictionary of its own: one literal with everything is more than the compiler will type-check)
        let developing: [String: Any] = [
            "lut": lut, "luts": Camera.userLUTs(), "proc": proc, "logOn": lock.withLock { logOn },
            "vignette": lock.withLock { vignette },
            "points": lock.withLock { pointsOn } ? "1" : "0",
            "faceExp": lock.withLock { faceExpOn } ? "1" : "0", "faceStops": (logStops * 10).rounded() / 10,
        ]
        let main: [String: Any] = [
            "ok": true,
            "lens": lens,
            "lenses": Camera.lensNames.filter { findDevice($0) != nil },
            "fps": fps,
            "heatLimited": heatLimited, "darkLimited": darkLimited,
            "mains": mains, "mainsHz": mainsHz,
            "presets": Presets.sortedNames(Camera.presets),
            "realFps": CACurrentMediaTime() - lock.withLock({ lastFrameAt }) > 1.5 ? 0 : n((st.fps * 10).rounded() / 10),
            "asleep": asleep,
            "interrupted": interrupted ?? "",
            "dbgApp": Camera.appState, "dbgRunning": session.isRunning, "dbgSessInt": session.isInterrupted,
            "bitDepth": bitDepth,
            "cap": cap, "depth": depthInfo(), "blur": lock.withLock { bokeh }, "bgSat": lock.withLock { bgSat }, "bgLight": lock.withLock { bgLight },
            "thermal": ["ok", "warm", "hot", "critical"][min(3, ProcessInfo.processInfo.thermalState.rawValue)],
            "encMs": n((st.encMs * 10).rounded() / 10), "anaMs": n((st.anaMs * 100).rounded() / 100), "pipeMs": n((st.pipeMs * 10).rounded() / 10),
            "rot": lock.withLock { autoRot } ? "auto" : "\(rot)",
            "rotNow": rot,
            "gravity": n((lock.withLock { gravityDeg } * 10).rounded() / 10),
            "q": q, "vib": lock.withLock { vibrance }, "sat": sat, "con": con, "black": blk, "hsl": lock.withLock { hsl.string },
            "accents": lock.withLock { accentsOn ? (portraitOn ? "2" : "1") : "0" }, "accentAmt": lock.withLock { accentAmt },
            "accentHue": lock.withLock { autoHue.map { ($0 * 100).rounded() / 100 } },
            "teeth": teeth, "mouthOpen": mouthOpen,
            "accentSat": lock.withLock { autoSat.map { ($0 * 100).rounded() / 100 } },
            "skinWarm": skinWarm, "warm": lock.withLock { warm }, "tint": lock.withLock { tint },
            "faceHue": n(((faceHueDeg ?? 0) * 10).rounded() / 10), "skinShift": n((skinShift * 10).rounded() / 10),
            "focus": followFace ? "face" : focus,
            "win": lock.withLock { [window.minX, window.minY, window.width, window.height].map { n((Double($0) * 1000).rounded() / 1000) } },
            "track": lock.withLock { trackPoint.map { [n((Double($0.x) * 1000).rounded() / 1000), n((Double($0.y) * 1000).rounded() / 1000), n(((CACurrentMediaTime() - trackTime) * 10).rounded() / 10)] } ?? [] },
            "faceSeen": CACurrentMediaTime() - faceSeen < 1,
            "focusSupported": d.isLockingFocusWithCustomLensPositionSupported,
            "lensPos": n(Double(d.lensPosition)),
            "exp": exp,
            "iso": n(Double(d.iso)), "isoMin": n(Double(f.minISO)), "isoMax": n(Double(f.maxISO)),
            "shutter": n(d.exposureDuration.seconds),
            "shutterMin": n(f.minExposureDuration.seconds), "shutterMax": n(maxShutter(d)),
            "ev": n(Double(lock.withLock { userEV })), "hlGuard": n((Double(hlOffset) * 10).rounded() / 10),
            "evMin": n(Double(d.minExposureTargetBias)), "evMax": n(Double(d.maxExposureTargetBias)),
            "wb": skinWB ? "skin" : (d.whiteBalanceMode == .locked && !steadyWBHeld ? "lock" : "auto"),
            "steady": steadyOn ? "1" : "0", "steadyExp": lock.withLock { steadyExpHeld }, "steadyWB": steadyWBHeld,
            "light": lock.withLock { lightOn } ? "1" : "0", "lightAmt": lock.withLock { lightAmt },
            "tone": lock.withLock { toneOn } ? "1" : "0", "toneNow": lock.withLock { [autoTone.contrast, autoTone.mids, autoTone.black, autoTone.white].map { ($0 * 100).rounded() / 100 } },
            "temp": n(Double(tt.temperature)),
            "frame": lock.withLock { framing } ? "1" : "0",
            "level": lock.withLock { level } ? "1" : "0",
            "tilt": n((lock.withLock { tilt } * 180 / .pi * 100).rounded() / 100),
            "zoom": lock.withLock { framing } ? lock.withLock { softZoom } : n(Double(d.videoZoomFactor / lensBase)),
            "zoomMin": lock.withLock { framing } ? 1.15 : n(Double(max(1, d.minAvailableVideoZoomFactor / lensBase))),
            "zoomMax": lock.withLock { framing } ? 3.0 : n(Double(maxZoom(d) / lensBase)),
        ]
        return main.merging(developing) { a, _ in a }
    }


    // MARK: frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        frameCount += 1
        let now = CACurrentMediaTime()
        lock.withLock { lastFrameAt = now }
        if now - fpsStart >= 1 {
            let fps = Double(frameCount) / (now - fpsStart)
            updateStats { $0.fps = fps }
            frameCount = 0
            fpsStart = now
        }
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let a0 = CACurrentMediaTime()
        measureSkin(pb)
        guardHighlights(pb)
        analyzeAccents(pb)
        analyzeTone(pb)
        let ana = (CACurrentMediaTime() - a0) * 1000
        updateStats { $0.anaMs = $0.anaMs * 0.95 + ana * 0.05 }
        let wantJ = wantsJPEG(), wantH = wantsHEVC(), wantP = wantsPreview()
        guard wantJ || wantH || wantP else { return }
        let (rot, q, sat, con, blk) = lock.withLock { (rotation, quality, saturation, contrast, black) }
        let (wm, tn) = lock.withLock { (warm, tint) }
        var img = undeveloped(pb)
        var place: (CIImage) -> CIImage = { $0 } // how the sensor's frame becomes the picture (the depth map follows)
        var shown = CGRect(x: 0, y: 0, width: 1, height: 1) // the part of the sensor the picture shows
        let (on, zoom) = lock.withLock { (framing, softZoom) }
        let W = img.extent.width, H = img.extent.height
        let upright = rot == 90 || rot == 270
        if on || upright || abs(Double(W / H) - 16.0 / 9) > 0.01 {
            // Auto-frame, or a phone standing upright: crop a 16:9 landscape window (centred when not framing).
            let win: CGRect
            if on {
                win = framingWindow(rotation: rot, zoom: zoom, sensorAspect: Double(H / W))
            } else {
                let ws = FrameMath.windowSize(rotation: rot, zoom: 1, sensorAspect: Double(H / W))
                win = CGRect(x: 0.5 - ws.w / 2, y: 0.5 - ws.h / 2, width: ws.w, height: ws.h)
            }
            lock.withLock { window = win }
            shown = win
            let r = CGRect(x: win.minX * W, y: (1 - win.maxY) * H, width: win.width * W, height: win.height * H).integral
            place = { Camera.fit($0.cropped(to: r)) } // output 1920×1080 whatever the capture size
            img = place(img)
        } else if max(img.extent.width, img.extent.height) > 1920 {
            place = { Camera.fit($0) } // 4K capture → 1080p stream
            img = place(img)
        }
        if shown.width == 1, shown.height == 1 { lock.withLock { window = shown } }
        img = develop(img) // at the size of the stream, not of the sensor
        img = withBackground(img, place: place, sensor: CGSize(width: W, height: H))
        if lock.withLock({ teethAmount }) > 0.01 {      // still in sensor orientation, as the mouth is
            requestMouth(pb, rotation: rot)
            img = withWhiterTeeth(img, window: shown)
        }
        // Geometry first (turn upright, level), then all colour work in one sRGB pass, dither last in it.
        switch rot {
        case 90: img = img.oriented(.right)
        case 180: img = img.oriented(.down)
        case 270: img = img.oriented(.left)
        default: break
        }
        // Rolling the phone by +β about its z axis makes gravity read -β; the rear camera (looking along -z)
        // then sees the scene turned clockwise, so the picture is turned back by +β: angle = -tilt.
        // Below 0.5° nobody sees the tilt, so the frame isn't resampled for it. Above, only the part past
        // 0.5° is corrected, so the turn and its zoom grow from zero: a hard on/off at 0.5° made the picture
        // jump (turn + 1.6 % zoom) each time sensor noise crossed it.
        let (lv, tl) = lock.withLock { (level, tilt) }
        let turn = Level.correction(tilt: tl)
        if lv, turn != 0 { img = Camera.leveled(img, angle: turn) }
        let cube = lock.withLock { hueCube }
        let e0 = img.extent
        // Grade in gamma-encoded sRGB, like a photo editor, not in CoreImage's linear space.
        img = img.applyingFilter("CILinearToSRGBToneCurve")
        if sat != 1 || con != 1 {
            img = img.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: sat, kCIInputContrastKey: con, kCIInputBrightnessKey: 0])
        }
        if let cube {
            img = img.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": 32, "inputCubeData": cube])
        }
        if blk != 0 || wm != 0 || tn != 0 {
            // Levels: crush (blk > 0) maps blk→0; lift (blk < 0) maps 0→-blk.
            let scale = blk > 0 ? 1 / (1 - blk) : 1 + blk
            let bias = blk > 0 ? -blk / (1 - blk) : -blk
            // Manual balance as channel gains (warm: more red, less blue; tint: less green = magenta),
            // normalised so brightness stays the same. Same pass as the levels.
            var (gr, gg, gb) = (1 + 0.12 * wm, 1 - 0.08 * tn, 1 - 0.12 * wm)
            let y = 0.2126 * gr + 0.7152 * gg + 0.0722 * gb
            gr /= y; gg /= y; gb /= y
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: scale * gr, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: scale * gg, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: scale * gb, w: 0),
                "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0)])
        }
        if let gain = vignetteGain(extent: e0) {
            img = img.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: gain]).cropped(to: e0)
        }
        // Dither before the 8-bit output, in sRGB (where the 8-bit steps are), so smooth gradients like a lit
        // wall don't break into bands.
        if let gain = faceLight(extent: e0, shown: shown, rotation: rot) {
            img = img.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: gain]).cropped(to: e0)
        }
        img = img.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: dither.cropped(to: e0)])
            .cropped(to: e0)
            .applyingFilter("CISRGBToneCurveToLinear")
        // Exactly 1920×1080 at the origin for the encoder (720p capture is scaled up, 4K already scaled down).
        let e = img.extent
        if e.width != CGFloat(HEVCEncoder.width) || e.height != CGFloat(HEVCEncoder.height) { img = Camera.fit(img) }
        else if e.minX != 0 || e.minY != 0 { img = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)) }
        if lock.withLock({ chartUntil }) > CACurrentMediaTime() { img = Camera.chart }
        if let m = lock.withLock({ depthUntil > CACurrentMediaTime() ? depthMap : nil }) {
            // left half: the depth itself (white = near); right half: what gets blurred (white = fully)
            let depthPic = Camera.depthPicture(m)
            if let w = weightImage(m, focus: focusDisparity > 0 ? focusDisparity : 1.5) {
                let e = w.extent
                let wPic = w.transformed(by: CGAffineTransform(scaleX: CGFloat(HEVCEncoder.width) / e.width, y: CGFloat(HEVCEncoder.height) / e.height))
                let right = CGRect(x: HEVCEncoder.width / 2, y: 0, width: HEVCEncoder.width / 2, height: HEVCEncoder.height)
                img = wPic.cropped(to: right).composited(over: depthPic)
            } else {
                img = depthPic
            }
        }
        let t0 = CACurrentMediaTime()
        // The picture is rendered once: by the HEVC encoder when the camera is in use; the JPEGs are then
        // made from that finished frame instead of running the whole chain (crop, colour, level) again.
        if wantH, let done = encoder.encode(img, pts: CMSampleBufferGetPresentationTimeStamp(sb)) {
            // The buffer holds sRGB values under a Rec.709 tag (as video wants it). Read by its tag, the JPEGs came
            // out lighter than the camera's picture (mid grey 128 → 139, measured with the test chart).
            img = CIImage(cvPixelBuffer: done, options: [.colorSpace: srgb])
        }
        if wantJ, let data = jpeg(img, quality: q) { onFrame?(data, false) }
        // Preview: a plain 1/3 scale (bilinear), so the whole picture is only evaluated at 640×360; Lanczos
        // needed the full 1080p frame first and cost ~4 ms for a small control-page picture.
        previewTick &+= 1
        // The control-page preview at half the frame rate: plenty to adjust settings by, half the JPEG work.
        if wantP, previewTick % 2 == 0, let data = jpeg(img.transformed(by: CGAffineTransform(scaleX: 1.0 / 3, y: 1.0 / 3)), quality: 0.5) {
            onFrame?(data, true) // control-page preview: 640×360, light enough not to crowd the camera's Wi‑Fi
        }
        let t1 = CACurrentMediaTime()
        let enc = (t1 - t0) * 1000
        updateStats { $0.encMs = $0.encMs * 0.9 + enc * 0.1 }
        let captured = CMSampleBufferGetPresentationTimeStamp(sb).seconds
        let hostNow = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        if captured.isFinite, hostNow > captured {
            let pipe = (hostNow - captured) * 1000
            updateStats { $0.pipeMs = $0.pipeMs * 0.9 + pipe * 0.1 }
        }
    }

    let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    func jpeg(_ img: CIImage, quality: Double) -> Data? {
        ci.jpegRepresentation(of: img, colorSpace: srgb,
                              options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
    }

}
