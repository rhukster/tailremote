import AppKit
import XCTest
@testable import TailRemote

final class CursorShapeTests: XCTestCase {
    @MainActor
    func testAllKnownSystemCursorsHaveDistinctDeterministicFingerprintsAndExpectedCSSNames() {
        _ = NSApplication.shared

        let cases: [(String, NSCursor, String)] = [
            ("arrow", .arrow, "default"),
            ("iBeam", .iBeam, "text"),
            ("iBeamCursorForVerticalLayout", .iBeamCursorForVerticalLayout, "text"),
            ("pointingHand", .pointingHand, "pointer"),
            ("openHand", .openHand, "grab"),
            ("closedHand", .closedHand, "grabbing"),
            ("resizeLeftRight", .resizeLeftRight, "ew-resize"),
            ("resizeLeft", .resizeLeft, "ew-resize"),
            ("resizeRight", .resizeRight, "ew-resize"),
            ("resizeUpDown", .resizeUpDown, "ns-resize"),
            ("resizeUp", .resizeUp, "ns-resize"),
            ("resizeDown", .resizeDown, "ns-resize"),
            ("crosshair", .crosshair, "crosshair"),
            ("operationNotAllowed", .operationNotAllowed, "not-allowed"),
        ]

        var seenFingerprints: Set<UInt64> = []
        for (label, cursor, expectedCSS) in cases {
            let first = MediaEngine.cursorFingerprint(cursor)
            let second = MediaEngine.cursorFingerprint(cursor)
            XCTAssertNotNil(first, "Expected non-nil fingerprint for \(label)")
            XCTAssertEqual(first, second, "Expected deterministic fingerprint for \(label)")
            if let fp = first {
                XCTAssertTrue(seenFingerprints.insert(fp).inserted, "Expected distinct fingerprint for \(label)")
            }
            XCTAssertEqual(MediaEngine.cursorShape(for: cursor), expectedCSS, "Unexpected CSS shape for \(label)")
        }

        XCTAssertEqual(seenFingerprints.count, cases.count)
    }

    @MainActor
    func testCurrentCursorShapeReturnsValidShape() {
        _ = NSApplication.shared
        let shape = MediaEngine.currentCursorShape()
        XCTAssertFalse(shape.isEmpty)
        if let current = NSCursor.currentSystem {
            XCTAssertEqual(shape, MediaEngine.cursorShape(for: current))
        }
    }

    @MainActor
    func testSameRawBytesWithDifferentColorSpaceDoNotCollide() throws {
        _ = NSApplication.shared

        let width = 16
        let height = 16
        let rgbRep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: width * 4,
            bitsPerPixel: 32
        ))
        let cmykRep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: false,
            isPlanar: false,
            colorSpaceName: .deviceCMYK,
            bytesPerRow: width * 4,
            bitsPerPixel: 32
        ))

        let byteCount = width * height * 4
        let rgbPtr = try XCTUnwrap(rgbRep.bitmapData)
        let cmykPtr = try XCTUnwrap(cmykRep.bitmapData)
        for i in 0..<byteCount {
            let value = UInt8(truncatingIfNeeded: (i &* 37) ^ 0x5A)
            rgbPtr[i] = value
            cmykPtr[i] = value
        }

        let rgbImage = NSImage(size: NSSize(width: width, height: height))
        rgbImage.addRepresentation(rgbRep)
        let cmykImage = NSImage(size: NSSize(width: width, height: height))
        cmykImage.addRepresentation(cmykRep)

        let rgbCursor = NSCursor(image: rgbImage, hotSpot: NSPoint(x: 4, y: 4))
        let cmykCursor = NSCursor(image: cmykImage, hotSpot: NSPoint(x: 4, y: 4))

        let rgbFP = try XCTUnwrap(MediaEngine.cursorFingerprint(rgbCursor))
        let cmykFP = try XCTUnwrap(MediaEngine.cursorFingerprint(cmykCursor))
        XCTAssertNotEqual(rgbFP, cmykFP)
    }

    @MainActor
    func testPlanarBitmapDifferingOnlyInPlane1DoesNotCollide() throws {
        _ = NSApplication.shared

        let width = 16
        let height = 16
        func makePlanarCursor(plane1Fill: UInt8) throws -> NSCursor {
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: true,
                colorSpaceName: .calibratedRGB,
                bytesPerRow: width,
                bitsPerPixel: 8
            ))
            var planes = [UnsafeMutablePointer<UInt8>?](repeating: nil, count: 5)
            planes.withUnsafeMutableBufferPointer { buf in
                rep.getBitmapDataPlanes(buf.baseAddress!)
            }
            let planeBytes = width * height
            for idx in 0..<4 {
                let ptr = try XCTUnwrap(planes[idx])
                let fill: UInt8 = (idx == 1) ? plane1Fill : UInt8(idx * 40)
                ptr.initialize(repeating: fill, count: planeBytes)
            }
            let image = NSImage(size: NSSize(width: width, height: height))
            image.addRepresentation(rep)
            return NSCursor(image: image, hotSpot: NSPoint(x: 2, y: 2))
        }

        let cursorA = try makePlanarCursor(plane1Fill: 0x11)
        let cursorB = try makePlanarCursor(plane1Fill: 0xEE)

        let fpA = try XCTUnwrap(MediaEngine.cursorFingerprint(cursorA))
        let fpB = try XCTUnwrap(MediaEngine.cursorFingerprint(cursorB))
        XCTAssertNotEqual(fpA, fpB)
    }

    @MainActor
    func testSameRepresentationAndHotSpotWithDifferentLogicalSizeDoNotCollide() throws {
        _ = NSApplication.shared

        let pixels = 32
        func makeSizedCursor(logicalSize: NSSize) throws -> NSCursor {
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixels,
                pixelsHigh: pixels,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .calibratedRGB,
                bytesPerRow: pixels * 4,
                bitsPerPixel: 32
            ))
            let ptr = try XCTUnwrap(rep.bitmapData)
            ptr.initialize(repeating: 0x7F, count: pixels * pixels * 4)
            let image = NSImage(size: logicalSize)
            image.addRepresentation(rep)
            return NSCursor(image: image, hotSpot: NSPoint(x: 8, y: 8))
        }

        let cursor32 = try makeSizedCursor(logicalSize: NSSize(width: 32, height: 32))
        let cursor64 = try makeSizedCursor(logicalSize: NSSize(width: 64, height: 64))

        let fp32 = try XCTUnwrap(MediaEngine.cursorFingerprint(cursor32))
        let fp64 = try XCTUnwrap(MediaEngine.cursorFingerprint(cursor64))
        XCTAssertNotEqual(fp32, fp64)
    }

    @MainActor
    func testModifyingLargerRepresentationOfPointingHandChangesFingerprintAndShape() throws {
        _ = NSApplication.shared

        let original = NSCursor.pointingHand
        let originalFP = try XCTUnwrap(MediaEngine.cursorFingerprint(original))
        XCTAssertEqual(MediaEngine.cursorShape(for: original), "pointer")

        let sourceReps = original.image.representations.compactMap { $0 as? NSBitmapImageRep }
        XCTAssertGreaterThanOrEqual(sourceReps.count, 2, "Expected pointingHand to have at least 2 bitmap representations")

        let largestIndex = try XCTUnwrap(
            sourceReps.indices.max(by: {
                (sourceReps[$0].pixelsWide * sourceReps[$0].pixelsHigh) <
                    (sourceReps[$1].pixelsWide * sourceReps[$1].pixelsHigh)
            })
        )

        let clonedImage = NSImage(size: original.image.size)
        for (idx, src) in sourceReps.enumerated() {
            let copy = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: src.pixelsWide,
                pixelsHigh: src.pixelsHigh,
                bitsPerSample: src.bitsPerSample,
                samplesPerPixel: src.samplesPerPixel,
                hasAlpha: src.hasAlpha,
                isPlanar: src.isPlanar,
                colorSpaceName: src.colorSpaceName,
                bitmapFormat: src.bitmapFormat,
                bytesPerRow: src.bytesPerRow,
                bitsPerPixel: src.bitsPerPixel
            ))
            let srcPtr = try XCTUnwrap(src.bitmapData)
            let dstPtr = try XCTUnwrap(copy.bitmapData)
            let byteCount = src.bytesPerRow * src.pixelsHigh
            dstPtr.initialize(from: srcPtr, count: byteCount)
            if idx == largestIndex {
                dstPtr[0] ^= 0xFF
            }
            clonedImage.addRepresentation(copy)
        }

        let modifiedCursor = NSCursor(image: clonedImage, hotSpot: original.hotSpot)
        let modifiedFP = try XCTUnwrap(MediaEngine.cursorFingerprint(modifiedCursor))
        XCTAssertNotEqual(modifiedFP, originalFP)
        XCTAssertNotEqual(MediaEngine.cursorShape(for: modifiedCursor), "pointer")
    }

    @MainActor
    func testSameRawBytesWithSRGBAndDisplayP3DoNotCollide() throws {
        _ = NSApplication.shared

        let width = 16
        let height = 16
        func makeTaggedCursor(colorSpace: NSColorSpace) throws -> NSCursor {
            let baseRep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .calibratedRGB,
                bytesPerRow: width * 4,
                bitsPerPixel: 32
            ))
            let ptr = try XCTUnwrap(baseRep.bitmapData)
            let byteCount = width * height * 4
            for i in 0..<byteCount {
                ptr[i] = UInt8(truncatingIfNeeded: (i &* 29) ^ 0xA5)
            }
            let taggedRep = try XCTUnwrap(baseRep.retagging(with: colorSpace))
            XCTAssertEqual(taggedRep.colorSpaceName, .calibratedRGB)
            let image = NSImage(size: NSSize(width: width, height: height))
            image.addRepresentation(taggedRep)
            return NSCursor(image: image, hotSpot: NSPoint(x: 4, y: 4))
        }

        let srgbCursor = try makeTaggedCursor(colorSpace: .sRGB)
        let p3Cursor = try makeTaggedCursor(colorSpace: .displayP3)

        let srgbFP = try XCTUnwrap(MediaEngine.cursorFingerprint(srgbCursor))
        let p3FP = try XCTUnwrap(MediaEngine.cursorFingerprint(p3Cursor))
        XCTAssertNotEqual(srgbFP, p3FP)
    }
}
