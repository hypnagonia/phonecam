import AVFoundation
import CoreImage
import QuartzCore
import CoreMotion
import PhoneCamCore

/// Orientation, levelling, face following and auto-frame.
extension Camera {
    /// Gravity → roll of the phone around the camera axis, relative to the nearest upright orientation.
    /// About 10 updates a second, smoothed; nothing when the phone lies flat.
    func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 0.1
        motion.startDeviceMotionUpdates(to: OperationQueue()) { [weak self] m, _ in
            guard let self, let g = m?.gravity, abs(g.z) < 0.9 else { return }
            let phi = atan2(g.y, g.x)
            let d = Level.roll(phi: phi)                      // leveling: at most ±15°
            let settled = self.orientation.update(phi: phi)   // a new mount only after ~1 s of clear samples
            let phiDeg = phi * 180 / .pi
            self.lock.withLock {
                self.tilt += (d - self.tilt) * 0.05 // ~2 s to settle: the horizon doesn't wobble with sensor noise
                self.gravityDeg = phiDeg
                if self.autoRot, let r = settled, self.rotation != r { self.rotation = r }
            }
        }
    }

    // MARK: face following

    /// Runs on `queue`. Metadata face bounds use the same normalized sensor
    /// coordinates as focus/exposure points of interest.
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        let area = { (o: AVMetadataObject) in o.bounds.width * o.bounds.height }
        let found = objects.compactMap { $0 as? AVMetadataFaceObject }
        guard let face = found.max(by: { area($0) < area($1) }) else {
            // No face: aim auto-frame at the head of the largest body (its top part, as shown on screen).
            if let body = objects.filter({ $0.type == .humanBody }).max(by: { area($0) < area($1) }) {
                let r = lock.withLock { rotation }
                let b = body.bounds
                let corners = [CGPoint(x: b.minX, y: b.minY), CGPoint(x: b.maxX, y: b.maxY)].map { FrameMath.toDisplay($0, rotation: r) }
                let top = min(corners[0].y, corners[1].y), height = abs(corners[0].y - corners[1].y)
                let head = FrameMath.toSensor(u: (corners[0].x + corners[1].x) / 2, v: top + height * 0.15, rotation: r)
                lock.withLock { trackPoint = head; trackTime = now }
            }
            return
        }
        faceSeen = now
        lock.withLock {
            faceRect = face.bounds; faceRectTime = now
            trackPoint = CGPoint(x: face.bounds.midX, y: face.bounds.midY); trackTime = now
        }
        guard followFace else {
            if lock.withLock({ faceMetering }) { lock.withLock { faceMetering = false }; applyBias() }
            return
        }
        let c = CGPoint(x: face.bounds.midX, y: face.bounds.midY)
        if let last = lastFacePoint, hypot(c.x - last.x, c.y - last.y) < 0.04, now - lastFaceTime < 2 { return }
        guard now - lastFaceTime > 0.4 else { return }
        lastFacePoint = c
        lastFaceTime = now
        var metered: Bool? // nil: exposure is locked or manual just now, nothing changes
        withDevice { d in
            // iOS 26: the camera can meter and focus on a rectangle, so it is given the face itself. With only a
            // point it still weighed the scene around it, and a face in front of a window came out dark; exposed
            // for by the sensor, it needs no lifting afterwards (which lifts noise and haze with it).
            var box: CGRect?
            if #available(iOS 26.0, *) { box = face.bounds.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)) }
            func sized(_ r: CGRect, atLeast m: CGSize) -> CGRect {
                let w = min(1, max(r.width, m.width)), h = min(1, max(r.height, m.height))
                return CGRect(x: min(1 - w, max(0, r.midX - w / 2)), y: min(1 - h, max(0, r.midY - h / 2)), width: w, height: h)
            }
            if d.isFocusModeSupported(.continuousAutoFocus) {
                if #available(iOS 26.0, *), let box, d.isFocusRectOfInterestSupported {
                    d.focusRectOfInterest = sized(box, atLeast: d.minFocusRectOfInterestSize)
                    d.focusMode = .continuousAutoFocus
                } else if d.isFocusPointOfInterestSupported {
                    d.focusPointOfInterest = c
                    d.focusMode = .continuousAutoFocus
                }
            }
            if d.exposureMode != .custom, d.exposureMode != .locked {
                if #available(iOS 26.0, *), let box, d.isExposureRectOfInterestSupported {
                    d.exposureRectOfInterest = sized(box, atLeast: d.minExposureRectOfInterestSize)
                    d.exposureMode = .continuousAutoExposure
                    metered = true
                } else if d.isExposurePointOfInterestSupported {
                    d.exposurePointOfInterest = c
                    d.exposureMode = .continuousAutoExposure
                    metered = false
                }
            }
        }
        if let metered, metered != lock.withLock({ faceMetering }) {
            lock.withLock { faceMetering = metered }
            applyBias()
        }
    }

    // MARK: auto-frame

    /// videoQueue: crop window (sensor-normalized, top-left origin) that keeps the face
    /// horizontally centred with the eyes a bit above the middle. Moves like a camera operator:
    /// starts only after a clear offset, eases in, stops when close.
    func framingWindow(rotation: Int, zoom: Double, sensorAspect: Double) -> CGRect {
        let ws = FrameMath.windowSize(rotation: rotation, zoom: zoom, sensorAspect: sensorAspect)
        let (pt, t) = lock.withLock { (trackPoint, trackTime) }
        var goal = frameCenter
        if let pt, CACurrentMediaTime() - t < 2 {
            // Where the face centre should sit inside the window, in sensor orientation.
            let spot = FrameMath.toSensor(u: 0.5, v: 0.45, rotation: rotation)
            goal = CGPoint(x: pt.x - ws.w * (spot.x - 0.5), y: pt.y - ws.h * (spot.y - 0.5))
        }
        let hw = ws.w / 2, hh = ws.h / 2
        goal.x = min(1 - hw, max(hw, goal.x))
        goal.y = min(1 - hh, max(hh, goal.y))
        frameCenter.x = min(1 - hw, max(hw, frameCenter.x)) // zoom or orientation may have changed
        frameCenter.y = min(1 - hh, max(hh, frameCenter.y))
        // Like a calm camera operator: the aim is smoothed (face detection jitters); the frame stays put for moves
        // under 12 % of it and for anything you hold for less than 1.2 s (leaning in, a gesture); then it eases
        // over ~4 s, never faster than 10 % of the frame per second. All in time, not frames (30 or 60 fps alike).
        let now = CACurrentMediaTime()
        let dt = framingLast > 0 ? min(0.2, now - framingLast) : 1.0 / 30
        framingLast = now
        var aim = framingGoal ?? goal
        let ka = 1 - exp(-dt / 0.5)
        aim.x += (goal.x - aim.x) * ka
        aim.y += (goal.y - aim.y) * ka
        framingGoal = aim
        let size = max(ws.w, ws.h)
        let dist = hypot(aim.x - frameCenter.x, aim.y - frameCenter.y)
        if dist > size * 0.12 {
            if framingOutSince == nil { framingOutSince = now }
            if now - (framingOutSince ?? now) >= 1.2 { framingMoving = true }
        } else {
            framingOutSince = nil
        }
        if dist < size * 0.03 { framingMoving = false }
        if framingMoving {
            let k = 1 - exp(-dt / 4.0)
            var step = CGPoint(x: (aim.x - frameCenter.x) * k, y: (aim.y - frameCenter.y) * k)
            let len = hypot(step.x, step.y), cap = size * 0.10 * dt
            if len > cap { step = CGPoint(x: step.x * cap / len, y: step.y * cap / len) }
            frameCenter.x += step.x
            frameCenter.y += step.y
        }
        return CGRect(x: frameCenter.x - hw, y: frameCenter.y - hh, width: ws.w, height: ws.h)
    }

    /// Rotate around the centre and zoom just enough that no empty corners show; same size out.
    static func leveled(_ img: CIImage, angle a: Double) -> CIImage {
        let e = img.extent
        let zoom = Level.zoom(width: e.width, height: e.height, angle: a)
        let t = CGAffineTransform(translationX: e.midX, y: e.midY)
            .rotated(by: a)
            .scaledBy(x: zoom, y: zoom)
            .translatedBy(x: -e.midX, y: -e.midY)
        return img.transformed(by: t).cropped(to: e)
    }

    /// Scale so the long side is 1920 and both sides are whole even pixels (1920×1080 for 16:9).
    static func fit(_ img: CIImage) -> CIImage {
        let e = img.extent
        let long = max(e.width, e.height)
        let outW = (e.width / long * 1920 / 2).rounded() * 2
        let outH = (e.height / long * 1920 / 2).rounded() * 2
        return img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: outW / e.width, y: outH / e.height)))
            .cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
    }
}
