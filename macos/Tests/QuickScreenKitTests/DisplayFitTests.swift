import XCTest
import QuickScreenKit

final class DisplayFitTests: XCTestCase {
    func testLiveDisplayModeCannotInvalidateSavedProfiles() throws {
        let fit = try XCTUnwrap(DisplayTarget(hint: "5120x2160@75")?.fit())
        XCTAssertThrowsError(try JSONEncoder().encode(fit.preset))
        for preset in VirtualDisplayPreset.allCases {
            let data = try JSONEncoder().encode(preset)
            XCTAssertEqual(try JSONDecoder().decode(VirtualDisplayPreset.self, from: data), preset)
        }
    }

    func testDiscoveryDoesNotSortPortraitDisplayOrTrustInvalidSizes() throws {
        let device = try DiscoveredDevice.fromBonjour(instanceName: "Screen",host:"host",port:9870,
            txtRecord:["display_px":"1600x2560@75","max_res":"3840x2160@60"])
        XCTAssertEqual(device.displayHint?.width, 1600)
        XCTAssertEqual(device.displayHint?.height, 2560)
        let probe = BootstrapProbeMetadata(display_px:"3440x1440@60")
        let direct = BootstrapProbeMetadata.resolveProbedDevice(from:probe,
            endpoint:ResolvedEndpoint(host:"host",port:9870,source:.directAddress))
        XCTAssertEqual(direct.displayHint?.width, 3440)
        XCTAssertNil(DisplayTarget(hint:"-1x4096@60"))
    }

    func testScaleRespectsLogicalDesktopAndCodecWithoutStretching() throws {
        let target = DisplayTarget(id:"studio", width:5120,height:2880,logicalWidth:2560,logicalHeight:1440,hz:60)
        let auto = try XCTUnwrap(target.fit())
        XCTAssertEqual(auto.logicalWidth, 2560)
        XCTAssertEqual(auto.logicalHeight, 1440)
        XCTAssertEqual(auto.preset.backingPixelWidth, 5120)
        XCTAssertEqual(auto.preset.pixelWidth,5120)
        XCTAssertEqual(target.fit(shortEdge: 2160)?.width,3840)
        XCTAssertEqual(target.fit(cap: .init(width: 3840,height: 2160))?.width,3840)
        let wide = DisplayTarget(id:"wide",width:3440,height:1440,logicalWidth:3440,logicalHeight:1440,hz:75)
        let scaled = try XCTUnwrap(wide.fit(shortEdge:1080, scalePercent:200))
        XCTAssertEqual(scaled.width,2580)
        XCTAssertEqual(scaled.logicalWidth,1290)
        let capped = try XCTUnwrap(wide.fit(cap:.init(width:1920,height:1080,refreshRateHz:30)))
        XCTAssertEqual(capped.height,804)
        XCTAssertEqual(capped.hz,30)
        XCTAssertEqual(capped.preset.pixelWidth,1920)
    }

    func testAutomaticDesktopFitsActiveMonitorInsteadOfTheWindow() throws {
        for (w,h,x,y) in [(5120,2880,5120,2880),(3456,2234,3456,2234),(3440,1440,3440,1440),
                           (5120,1440,5120,1440),(2560,1600,2560,1600),(2880,5120,2880,5120),
                           (6016,3384,6016,3384),(7680,4320,7680,4320),(5121,2881,5120,2880),
                           (1440,2560,1440,2560),(1600,1200,1600,1200)] {
            let target = DisplayTarget(id:"test",width:w,height:h,logicalWidth:w,logicalHeight:h,hz:120)
            let fit = try XCTUnwrap(target.fit())
            XCTAssertEqual(fit.width, x)
            XCTAssertEqual(fit.height, y)
            XCTAssertEqual(fit.hz, 60)
        }
    }
}
