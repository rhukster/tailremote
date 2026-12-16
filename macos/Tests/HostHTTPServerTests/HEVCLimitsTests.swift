import Foundation
import XCTest
@testable import TailRemote

final class HEVCLimitsTests: XCTestCase {
    func testVerifiedClientLevelOverridesConservativeSDPLevel93() {
        let fmtp = "level-id=93;profile-id=1;tier-flag=0;tx-mode=SRST"
        let clamped = TailRTCSession.resolveHEVCLimits(fmtp: fmtp)
        XCTAssertEqual(clamped.maxBlocksPerFrame, CaptureLimits.hevcLevels[93]!.maxBlocksPerFrame)
        let clampedSize = MediaCapture.fittedPixelSize(width: 2940, height: 1912, fps: 60, limits: clamped)
        XCTAssertEqual(clampedSize.0, 922)
        XCTAssertEqual(clampedSize.1, 598)

        let upgraded = TailRTCSession.resolveHEVCLimits(fmtp: fmtp, verifiedClientLevel: 153)
        XCTAssertEqual(upgraded.maxBlocksPerFrame, CaptureLimits.hevcLevels[153]!.maxBlocksPerFrame)
        XCTAssertEqual(upgraded.maxBlocksPerSecond, CaptureLimits.hevcLevels[153]!.maxBlocksPerSecond)
        let fullSize = MediaCapture.fittedPixelSize(width: 2940, height: 1912, fps: 60, limits: upgraded)
        XCTAssertEqual(fullSize.0, 2940)
        XCTAssertEqual(fullSize.1, 1912)
    }

    func testResolveHEVCLimitsPrefersHigherOfSDPAndClientLevelAndIgnoresInvalid() {
        let higherSDP = TailRTCSession.resolveHEVCLimits(fmtp: "level-id=180;profile-id=1", verifiedClientLevel: 153)
        XCTAssertEqual(higherSDP.maxBlocksPerFrame, CaptureLimits.hevcLevels[180]!.maxBlocksPerFrame)

        let invalidClient = TailRTCSession.resolveHEVCLimits(fmtp: "level-id=93;profile-id=1", verifiedClientLevel: 999)
        XCTAssertEqual(invalidClient.maxBlocksPerFrame, CaptureLimits.hevcLevels[93]!.maxBlocksPerFrame)

        let missingSDP = TailRTCSession.resolveHEVCLimits(fmtp: "", verifiedClientLevel: 123)
        XCTAssertEqual(missingSDP.maxBlocksPerFrame, CaptureLimits.hevcLevels[123]!.maxBlocksPerFrame)
        XCTAssertEqual(missingSDP.maxBlocksPerSecond, CaptureLimits.hevcLevels[123]!.maxBlocksPerSecond)
    }

    func testFittedPixelSizeRespectsViewportMaxSize() {
        let level6 = CaptureLimits.hevcLevels[183]!

        // 5K HiDPI (5120x2880) downscaled to 3840x1600 ultrawide -> exact 16:9 fit 2816x1584
        let ultrawide = MediaCapture.fittedPixelSize(width: 5120, height: 2880, fps: 60, limits: level6, maxSize: (3840, 1600))
        XCTAssertEqual(ultrawide.0, 2816)
        XCTAssertEqual(ultrawide.1, 1584)

        // Preserves source 16:9 ratio when both viewport cap and HEVC level 5.0 (150) apply
        let level5 = CaptureLimits.hevcLevels[150]!
        let combined = MediaCapture.fittedPixelSize(width: 5120, height: 2880, fps: 60, limits: level5, maxSize: (3840, 1600))
        XCTAssertEqual(combined.0, 2784)
        XCTAssertEqual(combined.1, 1566)

        // 5K HiDPI downscaled to 4K (3840x2160) -> exact 3840x2160
        let fourK = MediaCapture.fittedPixelSize(width: 5120, height: 2880, fps: 60, limits: level6, maxSize: (3840, 2160))
        XCTAssertEqual(fourK.0, 3840)
        XCTAssertEqual(fourK.1, 2160)

        // Exact match -> no downscale
        let exact = MediaCapture.fittedPixelSize(width: 5120, height: 2880, fps: 60, limits: level6, maxSize: (5120, 2880))
        XCTAssertEqual(exact.0, 5120)
        XCTAssertEqual(exact.1, 2880)

        // Smaller source -> never upscales
        let noUpscale = MediaCapture.fittedPixelSize(width: 2560, height: 1440, fps: 60, limits: level6, maxSize: (3840, 2160))
        XCTAssertEqual(noUpscale.0, 2560)
        XCTAssertEqual(noUpscale.1, 1440)

        // nil maxSize -> unchanged existing behavior
        let uncapped = MediaCapture.fittedPixelSize(width: 5120, height: 2880, fps: 60, limits: level6, maxSize: nil)
        XCTAssertEqual(uncapped.0, 5120)
        XCTAssertEqual(uncapped.1, 2880)
    }
}
