import AVFoundation
import CoreImage
import QuartzCore
import PhoneCamCore

/// The background behind you: blurred by how far back it is, and a little calmer in colour and light, so you
/// stand out from the room the way a fast lens makes you. Needs the Depth lens (the main camera with the LiDAR).
extension Camera {
    /// videoQueue: where the focus is (1 / m): the depth at the middle of the face, followed calmly.
    private func updateFocus(_ map: CVPixelBuffer) {
        let (rect, t) = lock.withLock { (faceRect, faceRectTime) }
        guard let rect, CACurrentMediaTime() - t < 1 else { return }
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map), row = CVPixelBufferGetBytesPerRow(map)
        guard let base = CVPixelBufferGetBaseAddress(map) else { return }
        var v: [Float] = []
        for dy in -2...2 {
            for dx in -2...2 {
                let x = Int(rect.midX * CGFloat(w)) + dx * 2, y = Int(rect.midY * CGFloat(h)) + dy * 2
                guard x >= 0, x < w, y >= 0, y < h else { continue }
                let d = (base + y * row).assumingMemoryBound(to: Float32.self)[x]
                if d.isFinite, d > 0 { v.append(d) }
            }
        }
        guard v.count > 8 else { return }
        focusDisparity = Bokeh.follow(focusDisparity, face: Double(v.sorted()[v.count / 2]))
    }

    /// videoQueue: the weights of a depth map as a one-channel picture of the same size.
    func weightImage(_ map: CVPixelBuffer, focus: Double) -> CIImage? {
        CVPixelBufferLockBaseAddress(map, .readOnly)
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map), row = CVPixelBufferGetBytesPerRow(map)
        var d = [Float](repeating: 0, count: w * h)
        if let base = CVPixelBufferGetBaseAddress(map) {
            for y in 0..<h { memcpy(&d[y * w], base + y * row, w * MemoryLayout<Float>.size) }
        }
        CVPixelBufferUnlockBaseAddress(map, .readOnly)
        let wts = Bokeh.weights(disparity: d, width: w, height: h, focus: focus)
        let data = wts.withUnsafeBufferPointer { Data(buffer: $0) }
        let one = CIImage(bitmapData: data, bytesPerRow: w * MemoryLayout<Float>.size, size: CGSize(width: w, height: h),
                          format: .Rf, colorSpace: nil)
        // one channel: spread to grey, so every filter that reads a mask sees the same value
        let k = CIVector(x: 1, y: 0, z: 0, w: 0)
        return one.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": k, "inputGVector": k, "inputBVector": k, "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
            // (the matrix makes everything opaque, the emptiness around the picture too: without this crop the
            // image has no size, every scale computed from it is zero, and nothing gets blurred)
            .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    }

    /// videoQueue: `img` (developed, still in sensor orientation, cropped and scaled by `place`) with its
    /// background blurred and toned. `sensor` is the size of the camera's frame, which the depth map covers.
    func withBackground(_ img: CIImage, place: (CIImage) -> CIImage, sensor: CGSize) -> CIImage {
        let (amount, sat, light, depth) = lock.withLock { (bokeh, bgSat, bgLight, depthMap) }
        guard let depth, amount > 0.01 || abs(sat) > 0.01 || abs(light) > 0.01 else { return img }
        updateFocus(depth)
        // How blurred each point is, 0…1, at the depth map's own size (see Bokeh.weights for what stays sharp)…
        guard let weight = weightImage(depth, focus: focusDisparity > 0 ? focusDisparity : 1.5) else { return img }
        let small = weight
        // …laid over the picture the way the picture itself was cropped and scaled, then sharpened along the
        // picture's own edges (the depth map is 320×180: stretched as it is, your outline would be a soft blob).
        let e = img.extent
        let full = weight.transformed(by: CGAffineTransform(scaleX: sensor.width / small.extent.width, y: sensor.height / small.extent.height))
        // Refined at a quarter of the picture's size and stretched back: at full size this step alone took 10 ms
        // of a frame, and the blur hides the difference. The guide is gamma-encoded, so a dark shirt and a dark
        // room stay apart (in linear light both are next to zero and the blur ran over the shoulders).
        let eighth = place(full).transformed(by: CGAffineTransform(scaleX: 0.125, y: 0.125))
        let guide = img.applyingFilter("CILinearToSRGBToneCurve").transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
        let mask = guide.applyingFilter("CIEdgePreserveUpsampleFilter", parameters: [
            "inputSmallImage": eighth, "inputSpatialSigma": 2.0, "inputLumaSigma": 0.1])
            .transformed(by: CGAffineTransform(scaleX: 4, y: 4)).cropped(to: e)
        var out = img
        if amount > 0.01 {
            // Blurred at half size (a quarter of the pixels, half the radius: the blur at full size cost more than
            // everything else in the frame together) and laid over the sharp picture by the same mask, so what is
            // in focus keeps every pixel of its detail.
            let half = CGAffineTransform(scaleX: 0.5, y: 0.5)
            let soft = img.transformed(by: half).clampedToExtent().applyingFilter("CIMaskedVariableBlur", parameters: [
                "inputMask": mask.transformed(by: half), "inputRadius": Bokeh.radius(amount) / 2])
                .transformed(by: CGAffineTransform(scaleX: 2, y: 2)).cropped(to: e)
            out = soft.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: img, kCIInputMaskImageKey: mask])
        }
        if abs(sat) > 0.01 || abs(light) > 0.01 {
            let toned = out.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + sat])
                .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: light])
            out = toned.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: mask])
        }
        return out
    }
}
