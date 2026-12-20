import XCTest
import CoreBridge

final class VideoPolicyTests: XCTestCase {
    func testOversizedKeyframesThroughBridge() {
        var plan = SoftwareVideoPolicy()
        for (size, expected) in [(0,0),(2059000,0),(2059000,20),(2059000,20),(2059000,24),(120000,20),(120000,0)] {
            plan.step(fps: 24, bitrate: 24000, aboveHD: true, automatic: false, keyframeBytes: size)
            XCTAssertEqual(plan.minQP,expected)
            XCTAssertEqual(plan.gop,expected == 0 ? 96 : (expected == 20 ? 144 : 192))
        }
    }

    func testRefreshFollowsChangedInterval() {
        var plan = SoftwareVideoPolicy()
        for _ in 0..<3 {
            plan.step(fps: 20, bitrate: 24000, aboveHD: true, automatic: false, keyframeBytes: 2200000)
        }
        XCTAssertFalse(plan.refreshDue(distance: 80))
        XCTAssertTrue(plan.refreshDue(distance: 120))
    }

    func testFixedRatePersistsAcrossFeedbackAndUnlocks() {
        var p = SoftwareVideoPolicy()
        for fps in [15,20,24,30] {
            for _ in 0..<100 {
                p.step(fps: 60, bitrate: 24000, aboveHD: true, automatic: false, workUs: 90000, fixedFPS: fps)
                XCTAssertEqual(p.fps, fps)
                XCTAssertFalse(p.reduced)
            }
        }
        for _ in 0..<32 { p.step(fps: 60, bitrate: 24000, aboveHD: true, automatic: false, workUs: 90000) }
        XCTAssertEqual(p.fps,24)
    }

    func testSoftwarePolicyAcrossBridge() {
        var p = SoftwareVideoPolicy()
        func step(_ work: UInt64, _ auto: Bool = true) {
            p.step(fps: 60, bitrate: 36000, aboveHD: true, automatic: auto, workUs: work)
        }
        step(0)
        XCTAssertEqual(p.fps, 30)
        XCTAssertEqual(p.burst, 1_000_000)
        for expected in [24,20,15] {
            for _ in 0..<32 { step(82000) }
            XCTAssertEqual(p.fps, expected)
            XCTAssertFalse(p.reduced)
        }
        for _ in 0..<64 { step(82000) }
        XCTAssertTrue(p.reduced)
        step(0,false)
        XCTAssertFalse(p.reduced)
        for _ in 0..<96 { step(20000,false) }
        XCTAssertEqual(p.fps,20)
    }
}
