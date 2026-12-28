import Foundation

/// Background blur from a depth map: how much of it a point gets, by how far behind the focus it lies.
///
/// Distances are compared as disparity (1 / metres), as a lens does: one metre more matters a lot at arm's
/// length and hardly at all across the room. Only what is behind the focus is blurred: what is in front (a
/// microphone, a hand) stays sharp, because the depth map is far too coarse (320×180) to cut thin things out
/// cleanly, and a half-blurred microphone in front of a face looks like a fault, not like a lens.
public enum Bokeh {
    /// This much behind the focus still counts as in focus, as a share of the focus's disparity: your whole body,
    /// not only the face. With a face at 0.65 m that is everything up to 0.83 m. (At 8 % the shoulders of someone
    /// leaning toward the camera were already half blurred.)
    public static let margin = 0.22
    /// Full blur is reached this much further back, also as a share: a face at 0.65 m → from about 1.35 m.
    public static let span = 0.30

    /// 0 = sharp … 1 = fully blurred, for a point at `disparity` with the focus at `focus` (both 1 / m).
    public static func weight(disparity: Double, focus: Double) -> Double {
        min(1, max(0, (focus * (1 - margin) - disparity) / (focus * span)))
    }

    /// The same as a scale and an offset for a colour matrix: weight = clamp(scale · disparity + offset).
    public static func line(focus: Double) -> (scale: Double, offset: Double) { (-1 / (focus * span), (1 - margin) / span) }

    /// The blur's radius in pixels of a 1080p picture for the Blur slider (0…1). From nothing, and gently at
    /// first: it used to start at 8 px the moment the slider left zero, which made its first step the biggest.
    public static func radius(_ amount: Double) -> Double { 30 * pow(min(1, max(0, amount)), 1.5) }

    /// The weight of every point of a depth map (`disparity`, row by row, 1 / m), with thin things in front of
    /// you kept sharp even where the sensor loses them.
    ///
    /// A LiDAR does not see a thin rod (a microphone boom) along its whole length: where it loses it, the map
    /// fades into the wall behind, and the rod got the wall's blur. But the rod still stands out a little from
    /// what is around it, and it leads without a break to a part that was measured as near. So: whatever is
    /// in focus is a seed; from the seeds the "sharp" label spreads along points that stand out from their
    /// surroundings (thin things: `ridge` above the farthest point within `reach`), as long as the depth changes
    /// gradually from one point to the next. A chair behind you does not qualify: between you and it the depth
    /// jumps.
    public static func weights(disparity d: [Float], width w: Int, height h: Int, focus: Double) -> [Float] {
        precondition(d.count == w * h)
        let reach = 5, ridge: Float = 0.04, step: Float = 0.10
        // the farthest point within `reach` (a minimum of disparity), rows then columns
        var rowMin = [Float](repeating: 0, count: w * h), far = rowMin
        for y in 0..<h {
            for x in 0..<w {
                var m = Float.infinity
                for k in max(0, x - reach)...min(w - 1, x + reach) { m = min(m, d[y * w + k]) }
                rowMin[y * w + x] = m
            }
        }
        for y in 0..<h {
            for x in 0..<w {
                var m = Float.infinity
                for k in max(0, y - reach)...min(h - 1, y + reach) { m = min(m, rowMin[k * w + x]) }
                far[y * w + x] = m
            }
        }
        var out = [Float](repeating: 0, count: w * h)
        var sharp = [Bool](repeating: false, count: w * h)
        var queue: [Int] = []
        queue.reserveCapacity(w * h / 4)
        for i in 0..<(w * h) {
            let v = d[i]
            guard v.isFinite, v > 0 else { out[i] = 1; continue } // nothing measured: treat as far
            out[i] = Float(weight(disparity: Double(v), focus: focus))
            if out[i] == 0 { sharp[i] = true; queue.append(i) }
        }
        let around = [(1, 0), (-1, 0), (0, 1), (0, -1), (1, 1), (1, -1), (-1, 1), (-1, -1)]
        var head = 0
        while head < queue.count {
            let i = queue[head]; head += 1
            let x = i % w, y = i / w
            for (dx, dy) in around {
                let nx = x + dx, ny = y + dy
                guard nx >= 0, nx < w, ny >= 0, ny < h else { continue }
                let j = ny * w + nx
                guard !sharp[j], d[j].isFinite, d[j] - far[j] > ridge, abs(d[j] - d[i]) < step * max(d[i], 0.5) else { continue }
                sharp[j] = true; out[j] = 0; queue.append(j)
            }
        }
        return out
    }

    /// The focus follows the face calmly: a tenth of the way per frame, so a glance aside does not pump the blur.
    public static func follow(_ focus: Double, face: Double) -> Double {
        guard face.isFinite, face > 0.1, face < 10 else { return focus }
        return focus <= 0 ? face : focus + (face - focus) * 0.1
    }
}
