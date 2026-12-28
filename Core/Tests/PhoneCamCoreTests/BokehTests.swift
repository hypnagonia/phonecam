import XCTest
@testable import PhoneCamCore

final class BokehTests: XCTestCase {
    func testOnlyWhatIsBehindTheFocusIsBlurred() {
        let face = 1 / 0.65
        XCTAssertEqual(Bokeh.weight(disparity: face, focus: face), 0)            // the face
        XCTAssertEqual(Bokeh.weight(disparity: 1 / 0.4, focus: face), 0)        // a microphone in front of it
        XCTAssertEqual(Bokeh.weight(disparity: 1 / 0.7, focus: face), 0)        // the back of the head
        XCTAssertEqual(Bokeh.weight(disparity: 1 / 0.8, focus: face), 0)        // the shoulders of someone leaning in
        XCTAssertEqual(Bokeh.weight(disparity: 1 / 3.0, focus: face), 1)        // the far wall
        let near = Bokeh.weight(disparity: 1 / 0.95, focus: face), far = Bokeh.weight(disparity: 1 / 1.15, focus: face)
        XCTAssertGreaterThan(near, 0); XCTAssertLessThan(near, far)              // it grows with the distance
    }

    func testTheMatrixLineIsTheSameWeight() {
        let f = 1.4, l = Bokeh.line(focus: f)
        for d in [0.2, 0.9, 1.1, 1.3, 2.0] {
            XCTAssertEqual(min(1, max(0, l.scale * d + l.offset)), Bokeh.weight(disparity: d, focus: f), accuracy: 1e-12)
        }
    }

    func testFocusFollowsCalmlyAndIgnoresNonsense() {
        XCTAssertEqual(Bokeh.follow(0, face: 1.5), 1.5)             // the first reading is taken at once
        XCTAssertEqual(Bokeh.follow(1.5, face: 2.5), 1.6, accuracy: 1e-9)
        XCTAssertEqual(Bokeh.follow(1.5, face: .nan), 1.5)
        XCTAssertEqual(Bokeh.follow(1.5, face: 0), 1.5)
    }

    func testRadiusStartsFromNothing() {
        XCTAssertEqual(Bokeh.radius(0), 0)
        XCTAssertLessThan(Bokeh.radius(0.05), 0.5)       // the first steps are small
        XCTAssertEqual(Bokeh.radius(1), 30)
        XCTAssertLessThan(Bokeh.radius(0.5), Bokeh.radius(0.6))
    }

    /// A 60×40 room: a wall at 3 m, you (a block) at 0.65 m, a boom two points thick that the sensor sees
    /// at 0.6 m next to you and loses toward the far end (fading to 1.1 m, well behind you), and a chair
    /// behind you at 1.5 m that touches your outline.
    private func room() -> (d: [Float], w: Int, h: Int) {
        let w = 60, h = 40
        var d = [Float](repeating: 1 / 3.0, count: w * h)
        for y in 15..<40 { for x in 25..<40 { d[y * w + x] = 1 / 0.65 } }            // you
        for y in 5..<15 { for x in 28..<52 { d[y * w + x] = 1 / 1.5 } }              // the chair's back, above and beside
        for x in 2..<25 { let t = Float(24 - x) / 22                                 // the boom, right to left
            let v = (1 / 0.6) * (1 - t) + 0.9 * t   // 0.6 m by the microphone, read as 1.1 m at the far end
            for y in 30..<32 { d[y * w + x] = v } }
        return (d, w, h)
    }

    func testAThinThingInFrontStaysSharpWhereTheSensorLosesIt() {
        let r = room(), wts = Bokeh.weights(disparity: r.d, width: r.w, height: r.h, focus: 1 / 0.65)
        for x in 3..<25 { XCTAssertEqual(wts[30 * r.w + x], 0, "boom at \(x)") }     // sharp along its whole length
        XCTAssertGreaterThan(Bokeh.weight(disparity: 0.9, focus: 1 / 0.65), 0.5)       // which by depth alone it would not be
        XCTAssertEqual(wts[20 * r.w + 30], 0)                                         // you
        XCTAssertEqual(wts[34 * r.w + 10], 1)                                         // the wall right under the boom
        XCTAssertEqual(wts[2 * r.w + 5], 1)                                           // the wall
    }

    func testWhatStandsBehindYouIsStillBlurred() {
        let r = room(), wts = Bokeh.weights(disparity: r.d, width: r.w, height: r.h, focus: 1 / 0.65)
        XCTAssertEqual(wts[10 * r.w + 45], 1)   // the chair beside you
        XCTAssertEqual(wts[14 * r.w + 30], 1)   // the chair right above your head, touching your outline
    }
}
