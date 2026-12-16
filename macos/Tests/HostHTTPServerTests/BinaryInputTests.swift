import AppKit
import Foundation
import XCTest
@testable import TailRemote

final class BinaryInputTests: XCTestCase {
    func testDecodeMouseMove() {
        // type=0x01, mods=0x05 (Shift|Alt), x=0x8000 (32768), y=0xFFFF (65535), seq=0x01020304
        let bytes: [UInt8] = [
            0x01,
            0x05,
            0x00, 0x80,
            0xFF, 0xFF,
            0x04, 0x03, 0x02, 0x01,
        ]
        let frame = BinaryInputFrame.decode(Data(bytes))
        XCTAssertEqual(frame, .mouseMove(modifiers: 0x05, x: 32768, y: 65535, seq: 0x01020304))
    }

    func testDecodeMouseDownAndUp() {
        // mousedown: type=0x02, mods=0x08 (Meta), button=2 (right), x=0x0000, y=0x4000, seq=42
        let downBytes: [UInt8] = [
            0x02,
            0x08,
            0x02,
            0x00, 0x00,
            0x00, 0x40,
            0x2A, 0x00, 0x00, 0x00,
        ]
        XCTAssertEqual(
            BinaryInputFrame.decode(Data(downBytes)),
            .mouseButton(down: true, modifiers: 0x08, button: 2, x: 0, y: 16384, seq: 42)
        )

        // mouseup: type=0x03, mods=0x00, button=0 (left), x=0x1234, y=0x5678, seq=43
        let upBytes: [UInt8] = [
            0x03,
            0x00,
            0x00,
            0x34, 0x12,
            0x78, 0x56,
            0x2B, 0x00, 0x00, 0x00,
        ]
        XCTAssertEqual(
            BinaryInputFrame.decode(Data(upBytes)),
            .mouseButton(down: false, modifiers: 0x00, button: 0, x: 0x1234, y: 0x5678, seq: 43)
        )
    }

    private static func makeMoveFrame(mods: UInt8 = 0, x: UInt16, y: UInt16, seq: UInt32) -> Data {
        var data = Data([0x01, mods])
        var xLE = x.littleEndian
        var yLE = y.littleEndian
        var seqLE = seq.littleEndian
        withUnsafeBytes(of: &xLE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &yLE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &seqLE) { data.append(contentsOf: $0) }
        return data
    }

    private static func makeButtonFrame(down: Bool, mods: UInt8 = 0, button: UInt8 = 0, x: UInt16, y: UInt16, seq: UInt32) -> Data {
        var data = Data([down ? 0x02 : 0x03, mods, button])
        var xLE = x.littleEndian
        var yLE = y.littleEndian
        var seqLE = seq.littleEndian
        withUnsafeBytes(of: &xLE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &yLE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &seqLE) { data.append(contentsOf: $0) }
        return data
    }

    private static func makeWheelFrame(mods: UInt8 = 0, isPixel: Bool = true, hasCoords: Bool = true, x: UInt16 = 0, y: UInt16 = 0, dx: Float, dy: Float) -> Data {
        let flags: UInt8 = (isPixel ? 1 : 0) | (hasCoords ? 2 : 0)
        var data = Data([0x04, mods, flags])
        var xLE = x.littleEndian
        var yLE = y.littleEndian
        var dxLE = dx.bitPattern.littleEndian
        var dyLE = dy.bitPattern.littleEndian
        withUnsafeBytes(of: &xLE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &yLE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &dxLE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &dyLE) { data.append(contentsOf: $0) }
        return data
    }

    func testDecodeWheelFractionalAndFlags() {
        let pixelFrame = Self.makeWheelFrame(
            mods: 0x02,
            isPixel: true,
            hasCoords: true,
            x: 0x8000,
            y: 0x4000,
            dx: -12.5,
            dy: 3.25
        )

        XCTAssertEqual(pixelFrame.count, 15)
        XCTAssertEqual(
            BinaryInputFrame.decode(pixelFrame),
            .wheel(modifiers: 0x02, isPixel: true, hasCoords: true, x: 0x8000, y: 0x4000, dx: -12.5, dy: 3.25)
        )

        // flags=0 -> line units, no coords
        var lineFrame = pixelFrame
        lineFrame[2] = 0x00
        XCTAssertEqual(
            BinaryInputFrame.decode(lineFrame),
            .wheel(modifiers: 0x02, isPixel: false, hasCoords: false, x: 0x8000, y: 0x4000, dx: -12.5, dy: 3.25)
        )
    }

    func testDecodeWheelRejectsNonFiniteFloats() {
        let nanFrame = Self.makeWheelFrame(dx: .nan, dy: 0)
        XCTAssertNil(BinaryInputFrame.decode(nanFrame))

        let infFrame = Self.makeWheelFrame(dx: 0, dy: .infinity)
        XCTAssertNil(BinaryInputFrame.decode(infFrame))
    }

    func testDecodeKeyDownAndUp() {
        let downCode = Array("KeyA".utf8)
        let downBytes: [UInt8] = [0x05, 0x09, 0x01, UInt8(downCode.count)] + downCode
        XCTAssertEqual(
            BinaryInputFrame.decode(Data(downBytes)),
            .key(down: true, modifiers: 0x09, isRepeat: true, code: "KeyA")
        )

        let upCode = Array("ShiftLeft".utf8)
        let upBytes: [UInt8] = [0x06, 0x00, 0x00, UInt8(upCode.count)] + upCode
        XCTAssertEqual(
            BinaryInputFrame.decode(Data(upBytes)),
            .key(down: false, modifiers: 0x00, isRepeat: false, code: "ShiftLeft")
        )
    }

    func testDecodeRejectsInvalidAndJSONPayloads() {
        // Empty
        XCTAssertNil(BinaryInputFrame.decode(Data()))
        // JSON payload starts with '{' (0x7B)
        XCTAssertNil(BinaryInputFrame.decode(Data("{\"type\":\"pointer\"}".utf8)))
        // Plain control strings
        XCTAssertNil(BinaryInputFrame.decode(Data("request-keyframe".utf8)))
        XCTAssertNil(BinaryInputFrame.decode(Data("video-ready".utf8)))
        // Unknown tags
        XCTAssertNil(BinaryInputFrame.decode(Data([0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0])))
        XCTAssertNil(BinaryInputFrame.decode(Data([0x07, 0, 0, 0, 0, 0, 0, 0, 0, 0])))
        // Truncated / oversized fixed frames
        XCTAssertNil(BinaryInputFrame.decode(Data([0x01, 0, 0, 0, 0, 0, 0, 0, 0])))
        XCTAssertNil(BinaryInputFrame.decode(Data([0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])))
        XCTAssertNil(BinaryInputFrame.decode(Data([0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0])))
        XCTAssertNil(BinaryInputFrame.decode(Data([0x04, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0])))
        XCTAssertNil(BinaryInputFrame.decode(Data([0x04, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])))
        XCTAssertNil(BinaryInputFrame.decode(Data([0x04, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])))
        // Invalid key codeLen (0, truncated, trailing garbage, invalid UTF-8)
        XCTAssertNil(BinaryInputFrame.decode(Data([0x05, 0, 0, 0])))
        XCTAssertNil(BinaryInputFrame.decode(Data([0x05, 0, 0, 4, 0x4B, 0x65])))
        XCTAssertNil(BinaryInputFrame.decode(Data([0x05, 0, 0, 2, 0x4B, 0x65, 0x79])))
        XCTAssertNil(BinaryInputFrame.decode(Data([0x05, 0, 0, 2, 0xFF, 0xFE])))
    }

    @MainActor
    func testStaleMoveRejectedWhileButtonHeld() {
        var posted: [CGEvent] = []
        let session = PlatformInputSession(bounds: CGRect(x: 0, y: 0, width: 1001, height: 1001)) {
            posted.append($0)
        }

        // mousedown seq=11 arrives on ordered channel
        session.handleDirect(Self.makeButtonFrame(down: true, button: 0, x: 0x8000, y: 0x8000, seq: 11))
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(posted[0].type, .leftMouseDown)

        // Stale unordered hover mousemove seq=10 arrives while left button is held: must be rejected!
        session.handleDirect(Self.makeMoveFrame(x: 0x1000, y: 0x1000, seq: 10))
        XCTAssertEqual(posted.count, 1)

        // Duplicate seq=11 while button held: also rejected
        session.handleDirect(Self.makeMoveFrame(x: 0x2000, y: 0x2000, seq: 11))
        XCTAssertEqual(posted.count, 1)

        // Fresh drag mousemove seq=12 arrives: accepted as leftMouseDragged
        session.handleDirect(Self.makeMoveFrame(x: 0xC000, y: 0xC000, seq: 12))
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(posted[1].type, .leftMouseDragged)
        XCTAssertEqual(posted[1].location.x, Double(0xC000) / 65535.0 * 1000.0, accuracy: 0.5)
        XCTAssertEqual(posted[1].location.y, Double(0xC000) / 65535.0 * 1000.0, accuracy: 0.5)
    }

    @MainActor
    func testPointerSeqWraparound() {
        var posted: [CGEvent] = []
        let session = PlatformInputSession(bounds: CGRect(x: 0, y: 0, width: 1001, height: 1001)) {
            posted.append($0)
        }

        // First seq at 0xFFFF_FFFF is always accepted
        session.handleDirect(Self.makeMoveFrame(x: 0x1000, y: 0x1000, seq: 0xFFFF_FFFF))
        XCTAssertEqual(posted.count, 1)

        // Wraparound 0xFFFF_FFFF -> 1 must be accepted
        session.handleDirect(Self.makeMoveFrame(x: 0x2000, y: 0x2000, seq: 1))
        XCTAssertEqual(posted.count, 2)

        // Delayed pre-wraparound frame 0xFFFF_FFFF must be rejected
        session.handleDirect(Self.makeMoveFrame(x: 0x3000, y: 0x3000, seq: 0xFFFF_FFFF))
        XCTAssertEqual(posted.count, 2)

        // Older button seq=0xFFFF_FFFE executes but must NOT regress lastPointerSeq below 1
        session.handleDirect(Self.makeButtonFrame(down: true, button: 0, x: 0x2000, y: 0x2000, seq: 0xFFFF_FFFE))
        XCTAssertEqual(posted.count, 3)
        XCTAssertEqual(posted[2].type, .leftMouseDown)

        // Reject repeated seq=1 at lastPointerSeq=1
        session.handleDirect(Self.makeMoveFrame(x: 0x4000, y: 0x4000, seq: 1))
        XCTAssertEqual(posted.count, 3)

        // seq=2 is newer, accepted as drag
        session.handleDirect(Self.makeMoveFrame(x: 0x5000, y: 0x5000, seq: 2))
        XCTAssertEqual(posted.count, 4)
        XCTAssertEqual(posted[3].type, .leftMouseDragged)

        // Also verify button-initiated wraparound (button seq=0xFFFF_FFFF -> move seq=1)
        var posted2: [CGEvent] = []
        let session2 = PlatformInputSession(bounds: CGRect(x: 0, y: 0, width: 1001, height: 1001)) {
            posted2.append($0)
        }
        session2.handleDirect(Self.makeButtonFrame(down: true, button: 0, x: 0x1000, y: 0x1000, seq: 0xFFFF_FFFF))
        session2.handleDirect(Self.makeMoveFrame(x: 0x2000, y: 0x2000, seq: 1))
        XCTAssertEqual(posted2.count, 2)
        XCTAssertEqual(posted2[1].type, .leftMouseDragged)
    }

    @MainActor
    func testBinaryWheelAppliesCoordinates() {
        var posted: [CGEvent] = []
        let session = PlatformInputSession(bounds: CGRect(x: 100, y: 200, width: 1001, height: 501)) {
            posted.append($0)
        }

        // Wheel with hasCoords=true must apply (x, y) to scroll event location
        session.handleDirect(Self.makeWheelFrame(
            mods: 0x01,
            isPixel: true,
            hasCoords: true,
            x: 0x8000,
            y: 0x4000,
            dx: -12.5,
            dy: 3.25
        ))
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(posted[0].type, .scrollWheel)
        let expectedX = 100.0 + Double(0x8000) / 65535.0 * 1000.0
        let expectedY = 200.0 + Double(0x4000) / 65535.0 * 500.0
        XCTAssertEqual(posted[0].location.x, expectedX, accuracy: 0.5)
        XCTAssertEqual(posted[0].location.y, expectedY, accuracy: 0.5)

        // Wheel with hasCoords=false falls back to lastPointerLocation
        session.handleDirect(Self.makeWheelFrame(
            mods: 0x00,
            isPixel: false,
            hasCoords: false,
            x: 0,
            y: 0,
            dx: 0,
            dy: 5
        ))
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(posted[1].type, .scrollWheel)
        XCTAssertEqual(posted[1].location.x, expectedX, accuracy: 0.5)
        XCTAssertEqual(posted[1].location.y, expectedY, accuracy: 0.5)
    }

    private static func makeKeyFrame(down: Bool, mods: UInt8 = 0, isRepeat: Bool = false, code: String) -> Data {
        let codeBytes = Array(code.utf8)
        return Data([down ? 0x05 : 0x06, mods, isRepeat ? 0x01 : 0x00, UInt8(codeBytes.count)] + codeBytes)
    }

    @MainActor
    func testArrowKeyPreservesNativeClassificationFlagsOnBinaryAndJSONPaths() throws {
        var posted: [CGEvent] = []
        let session = PlatformInputSession(bounds: CGRect(x: 0, y: 0, width: 1001, height: 1001)) {
            posted.append($0)
        }

        let arrows: [(code: String, keyCode: Int64)] = [
            ("ArrowLeft", 0x7B),
            ("ArrowRight", 0x7C),
            ("ArrowDown", 0x7D),
            ("ArrowUp", 0x7E),
        ]
        let ctrlArrowFlags: CGEventFlags = [.maskControl, .maskNumericPad, .maskSecondaryFn]

        for arrow in arrows {
            posted.removeAll()
            session.handleDirect(Self.makeKeyFrame(down: true, mods: 0x02, code: arrow.code))
            session.handleDirect(Self.makeKeyFrame(down: false, mods: 0x02, code: arrow.code))
            XCTAssertEqual(posted.count, 2)
            XCTAssertEqual(posted[0].type, .keyDown)
            XCTAssertEqual(posted[1].type, .keyUp)
            XCTAssertEqual(posted[0].getIntegerValueField(.keyboardEventKeycode), arrow.keyCode)
            XCTAssertEqual(posted[1].getIntegerValueField(.keyboardEventKeycode), arrow.keyCode)
            XCTAssertEqual(posted[0].flags, ctrlArrowFlags)
            XCTAssertEqual(posted[1].flags, ctrlArrowFlags)

            posted.removeAll()
            let downJSON = try JSONSerialization.data(withJSONObject: [
                "type": "key", "action": "down", "code": arrow.code, "modifiers": 2,
            ])
            let upJSON = try JSONSerialization.data(withJSONObject: [
                "type": "key", "action": "up", "code": arrow.code, "modifiers": 2,
            ])
            session.handleDirect(downJSON)
            session.handleDirect(upJSON)
            XCTAssertEqual(posted.count, 2)
            XCTAssertEqual(posted[0].type, .keyDown)
            XCTAssertEqual(posted[1].type, .keyUp)
            XCTAssertEqual(posted[0].getIntegerValueField(.keyboardEventKeycode), arrow.keyCode)
            XCTAssertEqual(posted[1].getIntegerValueField(.keyboardEventKeycode), arrow.keyCode)
            XCTAssertEqual(posted[0].flags, ctrlArrowFlags)
            XCTAssertEqual(posted[1].flags, ctrlArrowFlags)
        }

        // Plain arrow and Ctrl+Shift+Arrow
        posted.removeAll()
        session.handleDirect(Self.makeKeyFrame(down: true, mods: 0x00, code: "ArrowLeft"))
        session.handleDirect(Self.makeKeyFrame(down: true, mods: 0x03, code: "ArrowRight"))
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(posted[0].flags, [.maskNumericPad, .maskSecondaryFn])
        XCTAssertEqual(posted[1].flags, [.maskShift, .maskControl, .maskNumericPad, .maskSecondaryFn])
    }

    @MainActor
    func testKeyClassificationOrdinaryModifiersAndUntrustedBits() throws {
        var posted: [CGEvent] = []
        let session = PlatformInputSession(bounds: CGRect(x: 0, y: 0, width: 1001, height: 1001)) {
            posted.append($0)
        }

        // Ordinary key: no classification bits leaked
        session.handleDirect(Self.makeKeyFrame(down: true, mods: 0x00, code: "KeyA"))
        session.handleDirect(Self.makeKeyFrame(down: true, mods: 0x02, code: "KeyA"))
        // Function, numpad, and help keys preserve their native classification flags
        session.handleDirect(Self.makeKeyFrame(down: true, mods: 0x00, code: "F11"))
        session.handleDirect(Self.makeKeyFrame(down: true, mods: 0x00, code: "Numpad0"))
        session.handleDirect(Self.makeKeyFrame(down: true, mods: 0x00, code: "Insert"))
        // Untrusted high modifier bits on binary and JSON must be ignored
        session.handleDirect(Self.makeKeyFrame(down: true, mods: 0xE0, code: "KeyA"))
        let highBitsJSON = try JSONSerialization.data(withJSONObject: [
            "type": "key", "action": "down", "code": "KeyA", "modifiers": 0x800000,
        ])
        session.handleDirect(highBitsJSON)

        XCTAssertEqual(posted.count, 7)
        XCTAssertEqual(posted[0].flags, [])
        XCTAssertEqual(posted[1].flags, [.maskControl])
        XCTAssertEqual(posted[2].flags, [.maskSecondaryFn])
        XCTAssertEqual(posted[3].flags, [.maskNumericPad])
        XCTAssertEqual(posted[4].flags, [.maskHelp, .maskSecondaryFn])
        XCTAssertEqual(posted[5].flags, [])
        XCTAssertEqual(posted[6].flags, [])

        // Modifier press/release (.flagsChanged) for ControlLeft and Fn
        posted.removeAll()
        session.handleDirect(Self.makeKeyFrame(down: true, mods: 0x02, code: "ControlLeft"))
        session.handleDirect(Self.makeKeyFrame(down: false, mods: 0x00, code: "ControlLeft"))
        session.handleDirect(Self.makeKeyFrame(down: true, mods: 0x00, code: "Fn"))
        session.handleDirect(Self.makeKeyFrame(down: false, mods: 0x00, code: "Fn"))
        XCTAssertEqual(posted.count, 4)
        XCTAssertEqual(posted[0].type, .flagsChanged)
        XCTAssertEqual(posted[0].flags, [.maskControl])
        XCTAssertEqual(posted[1].type, .flagsChanged)
        XCTAssertEqual(posted[1].flags, [])
        XCTAssertEqual(posted[2].type, .flagsChanged)
        XCTAssertEqual(posted[2].flags, [.maskSecondaryFn])
        XCTAssertEqual(posted[3].type, .flagsChanged)
        XCTAssertEqual(posted[3].flags, [])
    }

    @MainActor
    func testBinaryFrameToLegacyJSONAllOpcodesAndSessionRoundTrip() throws {
        var legacyPosted: [CGEvent] = []
        let legacySession = PlatformInputSession(bounds: CGRect(x: 10, y: 20, width: 1001, height: 501)) {
            legacyPosted.append($0)
        }
        var binaryPosted: [CGEvent] = []
        let binarySession = PlatformInputSession(bounds: CGRect(x: 10, y: 20, width: 1001, height: 501)) {
            binaryPosted.append($0)
        }
        var state = PrivilegedInputClient.LegacySessionState()

        func parseDualEnvelope(_ frame: Data) throws -> (payloadObj: [String: Any], legacyData: Data, binaryData: Data) {
            let line = try XCTUnwrap(PrivilegedInputClient.buildForwardLine(
                sessionID: "s1",
                display: 1,
                data: frame,
                state: &state
            ))
            XCTAssertTrue(line.hasSuffix("\n"))
            let outer = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            let b64 = try XCTUnwrap(outer["payloadB64"] as? String)
            let binaryData = try XCTUnwrap(Data(base64Encoded: b64))
            XCTAssertEqual(binaryData, frame)
            let payloadObj = try XCTUnwrap(outer["payload"] as? [String: Any])
            let legacyData = try JSONSerialization.data(withJSONObject: payloadObj)
            return (payloadObj, legacyData, binaryData)
        }

        // Coordinate-free wheel before any pointer event resolves current cursor into display bounds and scales line deltas
        let initialWheel = Self.makeWheelFrame(mods: 0x00, isPixel: false, hasCoords: false, x: 0, y: 0, dx: 0, dy: 5)
        let (initWheelObj, initWheelLegacy, initWheelBinary) = try parseDualEnvelope(initialWheel)
        let initX = try XCTUnwrap(initWheelObj["x"] as? Double)
        let initY = try XCTUnwrap(initWheelObj["y"] as? Double)
        XCTAssertTrue(initX >= 0.0 && initX <= 1.0)
        XCTAssertTrue(initY >= 0.0 && initY <= 1.0)
        XCTAssertEqual(try XCTUnwrap(initWheelObj["dy"] as? Double), 50.0, accuracy: 1e-6)
        legacySession.handleDirect(initWheelLegacy)
        binarySession.handleDirect(initWheelBinary)
        XCTAssertEqual(legacyPosted.last?.type, .scrollWheel)
        XCTAssertEqual(binaryPosted.last?.type, .scrollWheel)
        XCTAssertEqual(legacyPosted.last?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), -50)

        // 0x01: mouse move (no buttons held)
        legacyPosted.removeAll()
        binaryPosted.removeAll()
        let moveFrame = Self.makeMoveFrame(mods: 0x05, x: 0x8000, y: 0x4000, seq: 101)
        let (moveObj, moveLegacy, moveBinary) = try parseDualEnvelope(moveFrame)
        XCTAssertEqual(moveObj["type"] as? String, "pointer")
        XCTAssertEqual(moveObj["action"] as? String, "move")
        XCTAssertEqual(moveObj["buttons"] as? Int, 0)
        XCTAssertEqual(try XCTUnwrap(moveObj["x"] as? Double), Double(0x8000) / 65535.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(moveObj["y"] as? Double), Double(0x4000) / 65535.0, accuracy: 1e-6)
        XCTAssertEqual(moveObj["modifiers"] as? Int, 0x05)
        XCTAssertEqual(moveObj["seq"] as? Int, 101)
        legacySession.handleDirect(moveLegacy)
        binarySession.handleDirect(moveBinary)
        XCTAssertEqual(legacyPosted.count, 1)
        XCTAssertEqual(legacyPosted[0].type, .mouseMoved)
        XCTAssertEqual(legacyPosted[0].location.x, 10.0 + Double(0x8000) / 65535.0 * 1000.0, accuracy: 0.5)
        XCTAssertEqual(legacyPosted[0].location.y, 20.0 + Double(0x4000) / 65535.0 * 500.0, accuracy: 0.5)
        XCTAssertEqual(legacyPosted[0].flags, [.maskShift, .maskAlternate])
        XCTAssertEqual(binaryPosted.count, 1)
        XCTAssertEqual(binaryPosted[0].type, .mouseMoved)

        // 0x02: left mouse down -> 0x01 drag move preserves buttons=1 -> 0x03 left mouse up clears buttons
        legacyPosted.removeAll()
        binaryPosted.removeAll()
        let leftDown = Self.makeButtonFrame(down: true, mods: 0x08, button: 0, x: 0x4000, y: 0xC000, seq: 102)
        let (downObj, downLegacy, downBinary) = try parseDualEnvelope(leftDown)
        XCTAssertEqual(downObj["action"] as? String, "down")
        XCTAssertEqual(downObj["button"] as? Int, 0)
        legacySession.handleDirect(downLegacy)
        binarySession.handleDirect(downBinary)
        XCTAssertEqual(legacyPosted.last?.type, .leftMouseDown)
        XCTAssertEqual(binaryPosted.last?.type, .leftMouseDown)

        let dragMove = Self.makeMoveFrame(mods: 0x00, x: 0x6000, y: 0xC000, seq: 103)
        let (dragObj, dragLegacy, dragBinary) = try parseDualEnvelope(dragMove)
        XCTAssertEqual(dragObj["buttons"] as? Int, 1)
        legacySession.handleDirect(dragLegacy)
        binarySession.handleDirect(dragBinary)
        XCTAssertEqual(legacyPosted.last?.type, .leftMouseDragged)
        XCTAssertEqual(binaryPosted.last?.type, .leftMouseDragged)

        let leftUp = Self.makeButtonFrame(down: false, mods: 0x00, button: 0, x: 0x6000, y: 0xC000, seq: 104)
        let (upObj, upLegacy, upBinary) = try parseDualEnvelope(leftUp)
        XCTAssertEqual(upObj["action"] as? String, "up")
        XCTAssertEqual(upObj["button"] as? Int, 0)
        XCTAssertEqual(upObj["clickCount"] as? Int, 1)
        legacySession.handleDirect(upLegacy)
        binarySession.handleDirect(upBinary)
        XCTAssertEqual(legacyPosted.last?.type, .leftMouseUp)
        XCTAssertEqual(binaryPosted.last?.type, .leftMouseUp)

        // Multi-click: rapid double-click at same point increments clickCount to 2 on both down and up
        var clickState = PrivilegedInputClient.LegacySessionState()
        let click1Down = Self.makeButtonFrame(down: true, button: 0, x: 0x5000, y: 0x5000, seq: 200)
        let click1Up = Self.makeButtonFrame(down: false, button: 0, x: 0x5000, y: 0x5000, seq: 201)
        let click2Down = Self.makeButtonFrame(down: true, button: 0, x: 0x5010, y: 0x5010, seq: 202)
        let click2Up = Self.makeButtonFrame(down: false, button: 0, x: 0x5010, y: 0x5010, seq: 203)
        let c1DownJSON = try XCTUnwrap(PrivilegedInputClient.binaryFrameToLegacyJSON(click1Down, state: &clickState, now: 10.0))
        let c1DownObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(c1DownJSON.utf8)) as? [String: Any])
        XCTAssertEqual(c1DownObj["clickCount"] as? Int, 1)
        _ = try XCTUnwrap(PrivilegedInputClient.binaryFrameToLegacyJSON(click1Up, state: &clickState, now: 10.05))
        let c2DownJSON = try XCTUnwrap(PrivilegedInputClient.binaryFrameToLegacyJSON(click2Down, state: &clickState, now: 10.20))
        let c2DownObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(c2DownJSON.utf8)) as? [String: Any])
        XCTAssertEqual(c2DownObj["clickCount"] as? Int, 2)
        let c2UpJSON = try XCTUnwrap(PrivilegedInputClient.binaryFrameToLegacyJSON(click2Up, state: &clickState, now: 10.25))
        let c2UpObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(c2UpJSON.utf8)) as? [String: Any])
        XCTAssertEqual(c2UpObj["clickCount"] as? Int, 2)
        var clickPosted: [CGEvent] = []
        let clickSession = PlatformInputSession(bounds: CGRect(x: 10, y: 20, width: 1001, height: 501)) {
            clickPosted.append($0)
        }
        clickSession.handleDirect(Data(c2DownJSON.utf8))
        XCTAssertEqual(clickPosted.last?.getIntegerValueField(.mouseEventClickState), 2)

        // Right (button=2 -> mask 2) and middle (button=1 -> mask 4) button drag masks
        let rightDown = Self.makeButtonFrame(down: true, mods: 0x00, button: 2, x: 0x2000, y: 0x2000, seq: 105)
        _ = try parseDualEnvelope(rightDown)
        let (rightDragObj, rightDragLegacy, _) = try parseDualEnvelope(Self.makeMoveFrame(x: 0x3000, y: 0x2000, seq: 106))
        XCTAssertEqual(rightDragObj["buttons"] as? Int, 2)
        legacySession.handleDirect(rightDragLegacy)
        XCTAssertEqual(legacyPosted.last?.type, .rightMouseDragged)
        _ = try parseDualEnvelope(Self.makeButtonFrame(down: false, button: 2, x: 0x3000, y: 0x2000, seq: 107))

        let midDown = Self.makeButtonFrame(down: true, mods: 0x00, button: 1, x: 0x5000, y: 0x5000, seq: 108)
        _ = try parseDualEnvelope(midDown)
        let (midDragObj, midDragLegacy, _) = try parseDualEnvelope(Self.makeMoveFrame(x: 0x5000, y: 0x6000, seq: 109))
        XCTAssertEqual(midDragObj["buttons"] as? Int, 4)
        legacySession.handleDirect(midDragLegacy)
        XCTAssertEqual(legacyPosted.last?.type, .otherMouseDragged)
        _ = try parseDualEnvelope(Self.makeButtonFrame(down: false, button: 1, x: 0x5000, y: 0x6000, seq: 110))

        // 0x04: wheel with coords updates lastPoint, then coordinate-free wheel reuses lastPoint
        legacyPosted.removeAll()
        binaryPosted.removeAll()
        let wheelFrame = Self.makeWheelFrame(mods: 0x02, isPixel: true, hasCoords: true, x: 0x8000, y: 0x4000, dx: -12.5, dy: 3.25)
        let (wheelObj, wheelLegacy, wheelBinary) = try parseDualEnvelope(wheelFrame)
        XCTAssertEqual(wheelObj["type"] as? String, "wheel")
        XCTAssertEqual(try XCTUnwrap(wheelObj["x"] as? Double), Double(0x8000) / 65535.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(wheelObj["y"] as? Double), Double(0x4000) / 65535.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(wheelObj["dx"] as? Double), -12.5, accuracy: 1e-5)
        XCTAssertEqual(try XCTUnwrap(wheelObj["dy"] as? Double), 3.25, accuracy: 1e-5)
        XCTAssertEqual(wheelObj["modifiers"] as? Int, 0x02)
        legacySession.handleDirect(wheelLegacy)
        binarySession.handleDirect(wheelBinary)
        XCTAssertEqual(legacyPosted.count, 1)
        XCTAssertEqual(legacyPosted[0].type, .scrollWheel)
        XCTAssertEqual(legacyPosted[0].flags, [.maskControl])
        XCTAssertEqual(binaryPosted.count, 1)
        XCTAssertEqual(binaryPosted[0].type, .scrollWheel)

        let wheelNoCoords = Self.makeWheelFrame(mods: 0x00, isPixel: false, hasCoords: false, x: 0, y: 0, dx: 0, dy: 5)
        let (wheelNoCoordsObj, wheelNoCoordsLegacy, wheelNoCoordsBinary) = try parseDualEnvelope(wheelNoCoords)
        XCTAssertEqual(try XCTUnwrap(wheelNoCoordsObj["x"] as? Double), Double(0x8000) / 65535.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(wheelNoCoordsObj["y"] as? Double), Double(0x4000) / 65535.0, accuracy: 1e-6)
        legacySession.handleDirect(wheelNoCoordsLegacy)
        binarySession.handleDirect(wheelNoCoordsBinary)
        XCTAssertEqual(legacyPosted.count, 2)
        XCTAssertEqual(binaryPosted.count, 2)

        // 0x05: key down (with repeat)
        legacyPosted.removeAll()
        binaryPosted.removeAll()
        let keyDownFrame = Self.makeKeyFrame(down: true, mods: 0x09, isRepeat: true, code: "KeyA")
        let (keyDownObj, keyDownLegacy, keyDownBinary) = try parseDualEnvelope(keyDownFrame)
        XCTAssertEqual(keyDownObj["type"] as? String, "key")
        XCTAssertEqual(keyDownObj["action"] as? String, "down")
        XCTAssertEqual(keyDownObj["code"] as? String, "KeyA")
        XCTAssertEqual(keyDownObj["modifiers"] as? Int, 0x09)
        XCTAssertEqual(keyDownObj["repeat"] as? Bool, true)
        legacySession.handleDirect(keyDownLegacy)
        binarySession.handleDirect(keyDownBinary)
        XCTAssertEqual(legacyPosted.count, 1)
        XCTAssertEqual(legacyPosted[0].type, .keyDown)
        XCTAssertEqual(legacyPosted[0].getIntegerValueField(.keyboardEventKeycode), 0x00)
        XCTAssertEqual(legacyPosted[0].getIntegerValueField(.keyboardEventAutorepeat), 1)
        XCTAssertEqual(legacyPosted[0].flags, [.maskShift, .maskCommand])
        XCTAssertEqual(binaryPosted.count, 1)
        XCTAssertEqual(binaryPosted[0].type, .keyDown)

        // 0x06: key up
        legacyPosted.removeAll()
        binaryPosted.removeAll()
        let keyUpFrame = Self.makeKeyFrame(down: false, mods: 0x00, isRepeat: false, code: "Enter")
        let (keyUpObj, keyUpLegacy, keyUpBinary) = try parseDualEnvelope(keyUpFrame)
        XCTAssertEqual(keyUpObj["type"] as? String, "key")
        XCTAssertEqual(keyUpObj["action"] as? String, "up")
        XCTAssertEqual(keyUpObj["code"] as? String, "Enter")
        XCTAssertEqual(keyUpObj["modifiers"] as? Int, 0x00)
        XCTAssertEqual(keyUpObj["repeat"] as? Bool, false)
        legacySession.handleDirect(keyUpLegacy)
        binarySession.handleDirect(keyUpBinary)
        XCTAssertEqual(legacyPosted.count, 1)
        XCTAssertEqual(legacyPosted[0].type, .keyUp)
        XCTAssertEqual(legacyPosted[0].getIntegerValueField(.keyboardEventKeycode), 0x24)
        XCTAssertEqual(binaryPosted.count, 1)
        XCTAssertEqual(binaryPosted[0].type, .keyUp)

        // Unknown / invalid opcodes return nil from legacy conversion and emit payloadB64 only
        var unusedState = PrivilegedInputClient.LegacySessionState()
        XCTAssertNil(PrivilegedInputClient.binaryFrameToLegacyJSON(Data(), state: &unusedState))
        XCTAssertNil(PrivilegedInputClient.binaryFrameToLegacyJSON(Data([0x07, 0, 0, 0, 0]), state: &unusedState))
        XCTAssertNil(PrivilegedInputClient.binaryFrameToLegacyJSON(Data([0x01, 0, 0]), state: &unusedState))
        let unknownFrame = Data([0x07, 0x01, 0x02])
        let fallbackLine = try XCTUnwrap(PrivilegedInputClient.buildForwardLine(
            sessionID: "s1",
            display: 1,
            data: unknownFrame,
            state: &unusedState
        ))
        let fallbackOuter = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(fallbackLine.utf8)) as? [String: Any])
        XCTAssertEqual(fallbackOuter["payloadB64"] as? String, unknownFrame.base64EncodedString())
        XCTAssertNil(fallbackOuter["payload"])
    }

    @MainActor
    func testSideMouseButtonsBinaryJsonDragReleaseAndPrivilegedMask() throws {
        var posted: [CGEvent] = []
        let session = PlatformInputSession(bounds: CGRect(x: 0, y: 0, width: 1001, height: 1001)) {
            posted.append($0)
        }

        // Binary down, drag, up for buttons 3 (Back) and 4 (Forward)
        for button: UInt8 in [3, 4] {
            posted.removeAll()
            session.handleDirect(Self.makeButtonFrame(down: true, button: button, x: 0x8000, y: 0x8000, seq: 0))
            session.handleDirect(Self.makeMoveFrame(x: 0x9000, y: 0x9000, seq: 0))
            session.handleDirect(Self.makeButtonFrame(down: false, button: button, x: 0x9000, y: 0x9000, seq: 0))
            XCTAssertEqual(posted.count, 3)
            XCTAssertEqual(posted[0].type, .otherMouseDown)
            XCTAssertEqual(posted[0].getIntegerValueField(.mouseEventButtonNumber), Int64(button))
            XCTAssertEqual(posted[1].type, .otherMouseDragged)
            XCTAssertEqual(posted[1].getIntegerValueField(.mouseEventButtonNumber), Int64(button))
            XCTAssertEqual(posted[2].type, .otherMouseUp)
            XCTAssertEqual(posted[2].getIntegerValueField(.mouseEventButtonNumber), Int64(button))
        }

        // JSON down, drag, up for buttons 3 and 4
        for (button, mask) in [(3, 8), (4, 16)] {
            posted.removeAll()
            let downJSON = Data("{\"type\":\"pointer\",\"action\":\"down\",\"x\":0.5,\"y\":0.5,\"button\":\(button),\"buttons\":\(mask)}".utf8)
            let moveJSON = Data("{\"type\":\"pointer\",\"action\":\"move\",\"x\":0.6,\"y\":0.6,\"buttons\":\(mask)}".utf8)
            let upJSON = Data("{\"type\":\"pointer\",\"action\":\"up\",\"x\":0.6,\"y\":0.6,\"button\":\(button),\"buttons\":0}".utf8)
            session.handleDirect(downJSON)
            session.handleDirect(moveJSON)
            session.handleDirect(upJSON)
            XCTAssertEqual(posted.count, 3)
            XCTAssertEqual(posted[0].type, .otherMouseDown)
            XCTAssertEqual(posted[0].getIntegerValueField(.mouseEventButtonNumber), Int64(button))
            XCTAssertEqual(posted[1].type, .otherMouseDragged)
            XCTAssertEqual(posted[1].getIntegerValueField(.mouseEventButtonNumber), Int64(button))
            XCTAssertEqual(posted[2].type, .otherMouseUp)
            XCTAssertEqual(posted[2].getIntegerValueField(.mouseEventButtonNumber), Int64(button))
        }

        // Invalid button 5 rejected on both binary and JSON
        posted.removeAll()
        session.handleDirect(Self.makeButtonFrame(down: true, button: 5, x: 0x8000, y: 0x8000, seq: 0))
        session.handleDirect(Data("{\"type\":\"pointer\",\"action\":\"down\",\"x\":0.5,\"y\":0.5,\"button\":5}".utf8))
        XCTAssertTrue(posted.isEmpty)

        // releaseHeld() releases held side buttons 3 and 4 with distinct button numbers
        session.handleDirect(Self.makeButtonFrame(down: true, button: 3, x: 0x8000, y: 0x8000, seq: 0))
        session.handleDirect(Self.makeButtonFrame(down: true, button: 4, x: 0x8000, y: 0x8000, seq: 0))
        posted.removeAll()
        session.releaseHeld()
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(posted[0].type, .otherMouseUp)
        XCTAssertEqual(posted[0].getIntegerValueField(.mouseEventButtonNumber), 3)
        XCTAssertEqual(posted[1].type, .otherMouseUp)
        XCTAssertEqual(posted[1].getIntegerValueField(.mouseEventButtonNumber), 4)

        // PrivilegedInputClient legacy JSON tracks button masks 8 and 16
        var state = PrivilegedInputClient.LegacySessionState()
        for (button, mask) in [(UInt8(3), 8), (UInt8(4), 16)] {
            let downPayload = try XCTUnwrap(PrivilegedInputClient.binaryFrameToLegacyJSON(
                Self.makeButtonFrame(down: true, button: button, x: 0x8000, y: 0x8000, seq: 0),
                state: &state
            ))
            let downObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(downPayload.utf8)) as? [String: Any])
            XCTAssertEqual(downObj["button"] as? Int, Int(button))
            XCTAssertEqual(state.buttons, mask)

            let movePayload = try XCTUnwrap(PrivilegedInputClient.binaryFrameToLegacyJSON(
                Self.makeMoveFrame(x: 0x9000, y: 0x9000, seq: 0),
                state: &state
            ))
            let moveObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(movePayload.utf8)) as? [String: Any])
            XCTAssertEqual(moveObj["buttons"] as? Int, mask)

            let upPayload = try XCTUnwrap(PrivilegedInputClient.binaryFrameToLegacyJSON(
                Self.makeButtonFrame(down: false, button: button, x: 0x9000, y: 0x9000, seq: 0),
                state: &state
            ))
            let upObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(upPayload.utf8)) as? [String: Any])
            XCTAssertEqual(upObj["button"] as? Int, Int(button))
            XCTAssertEqual(state.buttons, 0)
        }
    }

    @MainActor
    func testResolvePointerMoveEdgeSnappingAndDeltas() {
        let bounds = CGRect(x: 100, y: 50, width: 1440, height: 900)

        let interior = PlatformInputSession.resolvePointerMove(
            point: CGPoint(x: 520, y: 310),
            normalizedX: (520 - bounds.minX) / (bounds.width - 1),
            normalizedY: (310 - bounds.minY) / (bounds.height - 1),
            previous: CGPoint(x: 500, y: 300),
            bounds: bounds
        )
        XCTAssertEqual(interior.point, CGPoint(x: 520, y: 310))
        XCTAssertEqual(interior.deltaX, 20)
        XCTAssertEqual(interior.deltaY, 10)

        let bottom = PlatformInputSession.resolvePointerMove(
            point: CGPoint(x: 520, y: bounds.maxY - 1),
            normalizedX: 0.5,
            normalizedY: 1.0,
            previous: CGPoint(x: 520, y: bounds.maxY - 1),
            bounds: bounds
        )
        XCTAssertEqual(bottom.point, CGPoint(x: 520, y: bounds.maxY - 1))
        XCTAssertEqual(bottom.deltaX, 0)
        XCTAssertEqual(bottom.deltaY, 4)

        let left = PlatformInputSession.resolvePointerMove(
            point: CGPoint(x: bounds.minX, y: 400),
            normalizedX: 0.0,
            normalizedY: 0.5,
            previous: CGPoint(x: bounds.minX, y: 400),
            bounds: bounds
        )
        XCTAssertEqual(left.point, CGPoint(x: bounds.minX, y: 400))
        XCTAssertEqual(left.deltaX, -4)
        XCTAssertEqual(left.deltaY, 0)

        let right = PlatformInputSession.resolvePointerMove(
            point: CGPoint(x: bounds.maxX - 1, y: 400),
            normalizedX: 1.0,
            normalizedY: 0.5,
            previous: CGPoint(x: bounds.maxX - 1, y: 400),
            bounds: bounds
        )
        XCTAssertEqual(right.point, CGPoint(x: bounds.maxX - 1, y: 400))
        XCTAssertEqual(right.deltaX, 4)
        XCTAssertEqual(right.deltaY, 0)

        let inwardFromLeft = PlatformInputSession.resolvePointerMove(
            point: CGPoint(x: bounds.minX + 1.4, y: 400),
            normalizedX: 1.4 / (bounds.width - 1),
            normalizedY: 0.5,
            previous: CGPoint(x: bounds.minX, y: 400),
            bounds: bounds
        )
        XCTAssertEqual(inwardFromLeft.point, CGPoint(x: bounds.minX + 1.4, y: 400))
        XCTAssertEqual(inwardFromLeft.deltaX, 1)
        XCTAssertEqual(inwardFromLeft.deltaY, 0)

        let inwardFromBottom = PlatformInputSession.resolvePointerMove(
            point: CGPoint(x: 520, y: bounds.maxY - 2),
            normalizedX: 0.5,
            normalizedY: (bounds.height - 2) / (bounds.height - 1),
            previous: CGPoint(x: 520, y: bounds.maxY - 1),
            bounds: bounds
        )
        XCTAssertEqual(inwardFromBottom.point, CGPoint(x: 520, y: bounds.maxY - 2))
        XCTAssertEqual(inwardFromBottom.deltaX, 0)
        XCTAssertEqual(inwardFromBottom.deltaY, -1)

        var posted: [CGEvent] = []
        let session = PlatformInputSession(bounds: bounds) { posted.append($0) }
        session.handleDirect(Self.makeMoveFrame(x: 0x8000, y: 0xFFFF, seq: 1))
        session.handleDirect(Self.makeMoveFrame(x: 0x8000, y: 0xFFFF, seq: 2))
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(posted[1].type, .mouseMoved)
        XCTAssertEqual(posted[1].location.y, bounds.maxY - 1, accuracy: 0.01)
        XCTAssertEqual(posted[1].getIntegerValueField(.mouseEventDeltaY), 4)
    }

    @MainActor
    func testContextMenuAndIntlHashKeyCodeMapping() {
        var posted: [CGEvent] = []
        let session = PlatformInputSession(bounds: CGRect(x: 0, y: 0, width: 1001, height: 1001)) {
            posted.append($0)
        }
        for (code, expected) in [("ContextMenu", Int64(0x6E)), ("IntlHash", Int64(0x2A)), ("Backslash", Int64(0x2A))] {
            posted.removeAll()
            session.handleDirect(Self.makeKeyFrame(down: true, code: code))
            session.handleDirect(Self.makeKeyFrame(down: false, code: code))
            XCTAssertEqual(posted.count, 2)
            XCTAssertEqual(posted[0].type, .keyDown)
            XCTAssertEqual(posted[1].type, .keyUp)
            XCTAssertEqual(posted[0].getIntegerValueField(.keyboardEventKeycode), expected)
            XCTAssertEqual(posted[1].getIntegerValueField(.keyboardEventKeycode), expected)
        }
    }
}
