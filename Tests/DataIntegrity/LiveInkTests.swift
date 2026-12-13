import DocumentCore
import InkEngine
import InkGeometry
import XCTest

final class LiveInkTests: XCTestCase {
    func testDisplayedTipAndFrozenGeometrySurviveLiftAndLateEstimates() throws {
        for kind: BrushKind? in [nil,.fountain,.ballpoint,.highlighter] {
            let brush = Brush(kind:kind)
            var raw = [Sample(Point(8,15),0,pressure:0.2),Sample(Point(18,12),0.01,pressure:0.65),
                       Sample(Point(24,17),0.02,pressure:0.8)]
            var ink = LiveInk()
            try ink.update(raw,brush:brush,color:.blue,lifting:false,pointTolerance:0.25)
            let visible = try XCTUnwrap(ink.visible)
            raw.append(Sample(Point(24.1,17),0.03,pressure:0))
            try ink.update(raw,brush:brush,color:.blue,lifting:true,pointTolerance:0.25)
            raw[1].pressure = 0.3
            raw[1].point = Point(17.5,11.8)
            let final = try XCTUnwrap(ink.freeze(recording:raw))
            XCTAssertEqual(final.id,visible.id)
            XCTAssertEqual(final.raw,raw)
            XCTAssertEqual(final.center,visible.center)
            XCTAssertEqual(final.frozenPath,visible.frozenPath)
            XCTAssertEqual(final.frozenColor,visible.frozenColor)
            let cold = try JSONDecoder().decode(Stroke.self,from:JSONEncoder().encode(final))
            XCTAssertEqual(cold,final)
        }
    }

    func testFinalMotionIsRepresentedAndStationaryDotsStayVisible() throws {
        var ink = LiveInk()
        let dot = [Sample(Point(19,24),0)]
        try ink.update(dot,brush:Brush(),color:.red,lifting:false,pointTolerance:0.25)
        let visibleDot = try XCTUnwrap(ink.visible)
        XCTAssertFalse(visibleDot.frozenPath.isEmpty)
        try ink.update(dot,brush:Brush(),color:.red,lifting:true,pointTolerance:0.25)
        XCTAssertEqual(ink.freeze(recording:dot),visibleDot)
        let trail = dot + [Sample(Point(21,26),0.01),Sample(Point(33,38),0.02)]
        try ink.update(trail,brush:Brush(),color:.red,lifting:true,pointTolerance:0.25)
        let final = try XCTUnwrap(ink.freeze(recording:trail))
        XCTAssertEqual(final.center.last,trail.last?.point)
        XCTAssertEqual(final.outline,try NativePenModel().stroke(trail,brush:Brush()).outline)
    }
}
