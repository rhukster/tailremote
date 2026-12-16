import XCTest
@testable import TailRemote

final class PlatformDisplaysTests: XCTestCase {
    @MainActor
    func testNormalizedVirtualLogicalSizeScalesPhoneRequestsToDesktopFloor() {
        let portraitAndroid = PlatformDisplays.normalizedVirtualLogicalSize(width: 420, height: 933, hiDPI: true)
        XCTAssertEqual(portraitAndroid?.width, 640)
        XCTAssertEqual(portraitAndroid?.height, 1422)

        let landscapeAndroid = PlatformDisplays.normalizedVirtualLogicalSize(width: 933, height: 420, hiDPI: true)
        XCTAssertEqual(landscapeAndroid?.width, 1332)
        XCTAssertEqual(landscapeAndroid?.height, 600)

        let portraitIPhone = PlatformDisplays.normalizedVirtualLogicalSize(width: 390, height: 844, hiDPI: true)
        XCTAssertEqual(portraitIPhone?.width, 640)
        XCTAssertEqual(portraitIPhone?.height, 1386)
    }

    @MainActor
    func testNormalizedVirtualLogicalSizePreservesDesktopAndRejectsOutOfRange() {
        let ipad = PlatformDisplays.normalizedVirtualLogicalSize(width: 1024, height: 1366, hiDPI: true)
        XCTAssertEqual(ipad?.width, 1024)
        XCTAssertEqual(ipad?.height, 1366)

        let mac = PlatformDisplays.normalizedVirtualLogicalSize(width: 1728, height: 1117, hiDPI: true)
        XCTAssertEqual(mac?.width, 1728)
        XCTAssertEqual(mac?.height, 1117)

        XCTAssertNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 0, height: 800, hiDPI: true))
        XCTAssertNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 5000, height: 1000, hiDPI: true))
        XCTAssertNotNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 5000, height: 1000, hiDPI: false))

        // Extreme narrow/wide requests whose proportional scaled size exceeds limit are rejected.
        XCTAssertNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 100, height: 1000, hiDPI: true))
        XCTAssertNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 1000, height: 100, hiDPI: true))
        XCTAssertEqual(PlatformDisplays.normalizedVirtualLogicalSize(width: 100, height: 1000, hiDPI: false)?.height, 6400)
        XCTAssertEqual(PlatformDisplays.normalizedVirtualLogicalSize(width: 1000, height: 100, hiDPI: false)?.width, 6000)
        XCTAssertNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 100, height: 1500, hiDPI: false))
        XCTAssertNil(PlatformDisplays.normalizedVirtualLogicalSize(width: 1500, height: 100, hiDPI: false))
    }
}
