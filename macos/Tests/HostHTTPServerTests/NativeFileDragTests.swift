import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import TailRemote

final class NativeFileDragTests: XCTestCase {
    func testComputeDragGeometryClampsEdgesAndCorners() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let primaryHeight: CGFloat = 900

        let tl = NativeFileDrag.computeDragGeometry(
            normX: -0.25,
            normY: -0.5,
            displayBounds: bounds,
            primaryDisplayHeight: primaryHeight
        )
        XCTAssertEqual(tl.targetCG, CGPoint(x: 1, y: 1))
        XCTAssertGreaterThan(tl.startCG.x, tl.targetCG.x)
        XCTAssertGreaterThan(tl.startCG.y, tl.targetCG.y)
        XCTAssertTrue(bounds.contains(tl.startCG))
        XCTAssertEqual(tl.dragStepsCG.last, tl.targetCG)

        let br = NativeFileDrag.computeDragGeometry(
            normX: 1.5,
            normY: 1.5,
            displayBounds: bounds,
            primaryDisplayHeight: primaryHeight
        )
        XCTAssertEqual(br.targetCG, CGPoint(x: 1439, y: 899))
        XCTAssertLessThan(br.startCG.x, br.targetCG.x)
        XCTAssertLessThan(br.startCG.y, br.targetCG.y)
        XCTAssertTrue(bounds.contains(br.startCG))
        XCTAssertEqual(br.dragStepsCG.last, br.targetCG)

        let center = NativeFileDrag.computeDragGeometry(
            normX: 0.5,
            normY: 0.5,
            displayBounds: bounds,
            primaryDisplayHeight: primaryHeight,
            steps: 6
        )
        XCTAssertEqual(center.targetCG, CGPoint(x: 720, y: 450))
        XCTAssertEqual(center.startCG, CGPoint(x: 696, y: 426))
        XCTAssertEqual(center.dragStepsCG.count, 6)
        XCTAssertEqual(center.dragStepsCG.last, center.targetCG)
        XCTAssertEqual(center.panelFrameNS, NSRect(x: 690, y: 468, width: 12, height: 12))
    }

    func testComputeDragGeometrySupportsNegativeMultiDisplayOrigins() {
        let secondaryBounds = CGRect(x: -1920, y: -180, width: 1920, height: 1080)
        let primaryHeight: CGFloat = 900

        let geom = NativeFileDrag.computeDragGeometry(
            normX: 0.0,
            normY: 0.0,
            displayBounds: secondaryBounds,
            primaryDisplayHeight: primaryHeight
        )
        XCTAssertEqual(geom.targetCG, CGPoint(x: -1919, y: -179))
        XCTAssertGreaterThan(geom.startCG.x, secondaryBounds.minX)
        XCTAssertGreaterThan(geom.startCG.y, secondaryBounds.minY)
        XCTAssertTrue(secondaryBounds.contains(geom.startCG))
        XCTAssertEqual(geom.dragStepsCG.last, geom.targetCG)
        XCTAssertLessThan(geom.panelFrameNS.midX, 0)
        XCTAssertEqual(geom.panelFrameNS.midY, primaryHeight - geom.startCG.y, accuracy: 0.001)
    }

    @MainActor
    func testPerformDropReturnsFalseWithoutPostEventAccessAndInvokesFallback() async {
        var executorCalled = false
        var fallbackCalled = false
        let drag = NativeFileDrag(
            hasPostEventAccess: { false },
            displayBoundsProvider: { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) },
            primaryDisplayHeightProvider: { 900 },
            executor: { _, _, _ in
                executorCalled = true
                return .init(outcome: .dropped)
            }
        )

        let res = await drag.performDropWithFallback(
            urls: [URL(fileURLWithPath: "/tmp/sample.txt")],
            at: 0.5,
            normY: 0.5,
            displayID: CGMainDisplayID()
        ) {
            fallbackCalled = true
            return true
        }
        XCTAssertFalse(res.dropped)
        XCTAssertTrue(res.pasted)
        XCTAssertFalse(res.cancelled)
        XCTAssertFalse(executorCalled)
        XCTAssertTrue(fallbackCalled)
    }

    @MainActor
    func testPerformDropOutcomesAndFallbackSemantics() async {
        let sampleURL = URL(fileURLWithPath: "/tmp/sample.txt")

        // 1. Accepted (.dropped) -> skips fallback
        var acceptFallback = false
        let acceptDrag = NativeFileDrag(
            hasPostEventAccess: { true },
            displayBoundsProvider: { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) },
            primaryDisplayHeightProvider: { 900 },
            executor: { _, _, _ in .init(outcome: .dropped) }
        )
        let acceptRes = await acceptDrag.performDropWithFallback(urls: [sampleURL], at: 0.5, normY: 0.5, displayID: CGMainDisplayID()) {
            acceptFallback = true
            return true
        }
        XCTAssertEqual(acceptRes.dropped, true)
        XCTAssertEqual(acceptRes.pasted, true)
        XCTAssertFalse(acceptFallback)

        // 2. Rejected (.rejected) -> runs fallback
        var rejectFallback = false
        let rejectDrag = NativeFileDrag(
            hasPostEventAccess: { true },
            displayBoundsProvider: { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) },
            primaryDisplayHeightProvider: { 900 },
            executor: { _, _, _ in .init(outcome: .rejected) }
        )
        let rejectRes = await rejectDrag.performDropWithFallback(urls: [sampleURL], at: 0.5, normY: 0.5, displayID: CGMainDisplayID()) {
            rejectFallback = true
            return true
        }
        XCTAssertEqual(rejectRes.dropped, false)
        XCTAssertEqual(rejectRes.pasted, true)
        XCTAssertTrue(rejectFallback)

        // 3. Cancelled (.cancelled) -> skips fallback
        var cancelFallback = false
        let cancelDrag = NativeFileDrag(
            hasPostEventAccess: { true },
            displayBoundsProvider: { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) },
            primaryDisplayHeightProvider: { 900 },
            executor: { _, _, _ in .init(outcome: .cancelled) }
        )
        let cancelRes = await cancelDrag.performDropWithFallback(urls: [sampleURL], at: 0.5, normY: 0.5, displayID: CGMainDisplayID()) {
            cancelFallback = true
            return true
        }
        XCTAssertEqual(cancelRes.dropped, false)
        XCTAssertEqual(cancelRes.pasted, false)
        XCTAssertEqual(cancelRes.cancelled, true)
        XCTAssertFalse(cancelFallback)

        // 4. Indeterminate (timeout after mouseUp) -> skips fallback AND holds FIFO slot until live session settles
        var indeterminateFallback = false
        var lateSettledCallback: (@MainActor () -> Void)?
        var secondStarted = false
        var callCount = 0
        let indetDrag = NativeFileDrag(
            hasPostEventAccess: { true },
            displayBoundsProvider: { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) },
            primaryDisplayHeightProvider: { 900 },
            executor: { _, _, _ in
                callCount += 1
                if callCount == 1 {
                    return .init(outcome: .indeterminate) { onSettled in
                        lateSettledCallback = onSettled
                    }
                }
                secondStarted = true
                return .init(outcome: .dropped)
            }
        )
        let indetRes = await indetDrag.performDropWithFallback(urls: [sampleURL], at: 0.5, normY: 0.5, displayID: CGMainDisplayID()) {
            indeterminateFallback = true
            return true
        }
        XCTAssertEqual(indetRes.dropped, false)
        XCTAssertEqual(indetRes.pasted, false)
        XCTAssertEqual(indetRes.pending, true)
        XCTAssertFalse(indeterminateFallback)
        XCTAssertNotNil(lateSettledCallback)

        // Queue a second drag while the indeterminate live session has not yet settled.
        let secondTask = Task { @MainActor in
            await indetDrag.performDrop(urls: [sampleURL], at: 0.5, normY: 0.5, displayID: CGMainDisplayID())
        }
        await Task.yield()
        await Task.yield()
        XCTAssertFalse(secondStarted, "Queued drag must wait until indeterminate live OS drag session settles")

        // Now deliver the late endedAt:operation: callback -> slot releases and second drag runs.
        lateSettledCallback?()
        let secondOk = await secondTask.value
        XCTAssertTrue(secondOk)
        XCTAssertTrue(secondStarted)
    }

    @MainActor
    func testPerformDropSerializesConcurrentCallsAndFallbackUnderSameSlot() async {
        var events: [String] = []
        var firstEnteredCont: CheckedContinuation<Void, Never>?
        var firstReleaseCont: CheckedContinuation<Void, Never>?

        let drag = NativeFileDrag(
            hasPostEventAccess: { true },
            displayBoundsProvider: { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) },
            primaryDisplayHeightProvider: { 900 },
            executor: { urls, _, _ in
                let name = urls[0].lastPathComponent
                events.append("exec:\(name)")
                if name == "first.txt" {
                    firstEnteredCont?.resume()
                    firstEnteredCont = nil
                    await withCheckedContinuation { cont in
                        firstReleaseCont = cont
                    }
                    return .init(outcome: .rejected)
                }
                return .init(outcome: .dropped)
            }
        )

        let t1 = Task { @MainActor in
            await drag.performDropWithFallback(urls: [URL(fileURLWithPath: "/tmp/first.txt")], at: 0.2, normY: 0.2, displayID: CGMainDisplayID()) {
                events.append("fallback-start:first.txt")
                try? await Task.sleep(for: .milliseconds(15))
                events.append("fallback-end:first.txt")
                return true
            }
        }
        await withCheckedContinuation { cont in
            firstEnteredCont = cont
        }

        let t2 = Task { @MainActor in
            await drag.performDrop(urls: [URL(fileURLWithPath: "/tmp/second.txt")], at: 0.5, normY: 0.5, displayID: CGMainDisplayID())
        }
        await Task.yield()
        await Task.yield()

        let t3 = Task { @MainActor in
            await drag.performDrop(urls: [URL(fileURLWithPath: "/tmp/third.txt")], at: 0.8, normY: 0.8, displayID: CGMainDisplayID())
        }
        await Task.yield()
        await Task.yield()

        firstReleaseCont?.resume()
        firstReleaseCont = nil

        let r1 = await t1.value
        let r2 = await t2.value
        let r3 = await t3.value
        XCTAssertFalse(r1.dropped)
        XCTAssertTrue(r1.pasted)
        XCTAssertTrue(r2)
        XCTAssertTrue(r3)
        XCTAssertEqual(
            events,
            ["exec:first.txt", "fallback-start:first.txt", "fallback-end:first.txt", "exec:second.txt", "exec:third.txt"]
        )
    }

    @MainActor
    func testPerformDropCancellationWhileQueuedNeverStartsDragOrFallback() async {
        var executedFiles: [String] = []
        var cancelledFallbackCalled = false
        var firstEnteredCont: CheckedContinuation<Void, Never>?
        var firstReleaseCont: CheckedContinuation<Void, Never>?

        let drag = NativeFileDrag(
            hasPostEventAccess: { true },
            displayBoundsProvider: { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) },
            primaryDisplayHeightProvider: { 900 },
            executor: { urls, _, _ in
                let name = urls[0].lastPathComponent
                executedFiles.append(name)
                if name == "active.txt" {
                    firstEnteredCont?.resume()
                    firstEnteredCont = nil
                    await withCheckedContinuation { cont in
                        firstReleaseCont = cont
                    }
                }
                return .init(outcome: .dropped)
            }
        )

        let t1 = Task { @MainActor in
            await drag.performDrop(urls: [URL(fileURLWithPath: "/tmp/active.txt")], at: 0.3, normY: 0.3, displayID: CGMainDisplayID())
        }
        await withCheckedContinuation { cont in
            firstEnteredCont = cont
        }

        let t2 = Task { @MainActor in
            await drag.performDropWithFallback(urls: [URL(fileURLWithPath: "/tmp/cancelled.txt")], at: 0.5, normY: 0.5, displayID: CGMainDisplayID()) {
                cancelledFallbackCalled = true
                return true
            }
        }
        await Task.yield()
        await Task.yield()

        t2.cancel()
        let r2 = await t2.value
        XCTAssertFalse(r2.dropped)
        XCTAssertFalse(r2.pasted)
        XCTAssertTrue(r2.cancelled)
        XCTAssertFalse(cancelledFallbackCalled)
        XCTAssertEqual(executedFiles, ["active.txt"])

        firstReleaseCont?.resume()
        firstReleaseCont = nil
        let r1 = await t1.value
        XCTAssertTrue(r1)

        let r3 = await drag.performDrop(urls: [URL(fileURLWithPath: "/tmp/after.txt")], at: 0.7, normY: 0.7, displayID: CGMainDisplayID())
        XCTAssertTrue(r3)
        XCTAssertEqual(executedFiles, ["active.txt", "after.txt"])
    }

    @MainActor
    func testRunEventSequenceAlwaysPostsMouseUpWhenSessionFailsToStart() async {
        let geom = NativeFileDrag.computeDragGeometry(
            normX: 0.5,
            normY: 0.5,
            displayBounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            primaryDisplayHeight: 800,
            steps: 3
        )
        var postedTypes: [CGEventType] = []

        let outcome = await NativeFileDrag.runEventSequence(
            geometry: geom,
            postMouseEvent: { type, _, _ in
                postedTypes.append(type)
                return true
            },
            waitForSessionStart: { false },
            waitForSessionEnd: { .copy },
            stepDelayMs: 0,
            settleBeforeDownMs: 0,
            hoverBeforeUpMs: 0
        )

        XCTAssertEqual(outcome, .rejected)
        XCTAssertEqual(postedTypes, [.mouseMoved, .leftMouseDown, .leftMouseUp])
    }

    @MainActor
    func testRunEventSequenceCancellationAfterMouseDownPostsMouseUpAndAborts() async {
        let geom = NativeFileDrag.computeDragGeometry(
            normX: 0.5,
            normY: 0.5,
            displayBounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            primaryDisplayHeight: 800,
            steps: 4
        )
        var postedEvents: [(CGEventType, CGPoint)] = []
        var timeline: [String] = []
        var startedDragCont: CheckedContinuation<Void, Never>?

        let task = Task { @MainActor in
            await NativeFileDrag.runEventSequence(
                geometry: geom,
                postMouseEvent: { type, point, _ in
                    postedEvents.append((type, point))
                    if type == .leftMouseDown { timeline.append("mouseDown") }
                    if type == .leftMouseUp { timeline.append("mouseUp") }
                    if type == .leftMouseDragged, let cont = startedDragCont {
                        startedDragCont = nil
                        cont.resume()
                    }
                    return true
                },
                postCancelKey: {
                    timeline.append("escape")
                },
                waitForSessionStart: { true },
                waitForSessionEnd: { .copy },
                stepDelayMs: 60,
                settleBeforeDownMs: 0,
                hoverBeforeUpMs: 60
            )
        }

        await withCheckedContinuation { cont in
            startedDragCont = cont
        }
        task.cancel()
        let outcome = await task.value

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertTrue(postedEvents.contains { $0.0 == .leftMouseDown })
        let upEvents = postedEvents.filter { $0.0 == .leftMouseUp }
        XCTAssertEqual(upEvents.count, 1, "Must post exactly one leftMouseUp to avoid stuck mouse button")
        XCTAssertEqual(upEvents.first?.1, geom.startCG, "Cancelled drag should release at safe startCG, not targetCG")
        XCTAssertEqual(timeline, ["mouseDown", "escape", "mouseUp"], "Escape cancel key must be posted strictly before leftMouseUp")
    }

    @MainActor
    func testRunEventSequenceTimeoutAfterMouseUpReturnsIndeterminate() async {
        let geom = NativeFileDrag.computeDragGeometry(
            normX: 0.5,
            normY: 0.5,
            displayBounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            primaryDisplayHeight: 800,
            steps: 2
        )

        let outcome = await NativeFileDrag.runEventSequence(
            geometry: geom,
            postMouseEvent: { _, _, _ in true },
            waitForSessionStart: { true },
            waitForSessionEnd: { nil },
            stepDelayMs: 0,
            settleBeforeDownMs: 0,
            hoverBeforeUpMs: 0
        )

        XCTAssertEqual(outcome, .indeterminate)
    }

    @MainActor
    func testCancelledStartedSessionHoldsSlotUntilEndedCallbackFires() async {
        let sampleURL = URL(fileURLWithPath: "/tmp/sample.txt")
        var lateEndCallback: (@MainActor () -> Void)?
        var secondStarted = false
        var callCount = 0
        var firstEnteredCont: CheckedContinuation<Void, Never>?

        let drag = NativeFileDrag(
            hasPostEventAccess: { true },
            displayBoundsProvider: { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) },
            primaryDisplayHeightProvider: { 900 },
            executor: { _, _, _ in
                callCount += 1
                if callCount == 1 {
                    firstEnteredCont?.resume()
                    firstEnteredCont = nil
                    try? await Task.sleep(for: .milliseconds(40))
                    // Simulate a live drag session that was started and cancelled before endedAt:operation: arrived.
                    return .init(outcome: .cancelled) { onSettled in
                        lateEndCallback = onSettled
                    }
                }
                secondStarted = true
                return .init(outcome: .dropped)
            }
        )

        var fallbackCalled = false
        let t1 = Task { @MainActor in
            await drag.performDropWithFallback(urls: [sampleURL], at: 0.5, normY: 0.5, displayID: CGMainDisplayID()) {
                fallbackCalled = true
                return true
            }
        }
        await withCheckedContinuation { cont in
            firstEnteredCont = cont
        }
        t1.cancel()
        let r1 = await t1.value
        XCTAssertTrue(r1.cancelled)
        XCTAssertFalse(r1.dropped)
        XCTAssertFalse(r1.pasted)
        XCTAssertFalse(fallbackCalled)
        XCTAssertNotNil(lateEndCallback)

        // Queue second drag while cancelled live session has not yet delivered endedAt:operation:.
        let t2 = Task { @MainActor in
            await drag.performDrop(urls: [sampleURL], at: 0.5, normY: 0.5, displayID: CGMainDisplayID())
        }
        await Task.yield()
        await Task.yield()
        XCTAssertFalse(secondStarted, "Queued drag must NOT start until cancelled started session reports endedAt:operation:")

        // Deliver late endedAt:operation: callback -> slot releases and second drag runs.
        lateEndCallback?()
        let r2 = await t2.value
        XCTAssertTrue(r2)
        XCTAssertTrue(secondStarted)
    }

    @MainActor
    func testLateStartedSessionAfterStartTimeoutPromotesToIndeterminateAndHoldsSlot() async {
        let sampleURL = URL(fileURLWithPath: "/tmp/late-start.txt")
        var lateEndCallback: (@MainActor () -> Void)?
        var secondStarted = false
        var callCount = 0

        // Verify pure promotion rule directly: .rejected + started + !ended => .indeterminate; .cancelled stays .cancelled.
        XCTAssertEqual(
            NativeFileDrag.resolveLiveOutcome(sequenceOutcome: .rejected, hasStarted: true, hasEnded: false),
            .indeterminate
        )
        XCTAssertEqual(
            NativeFileDrag.resolveLiveOutcome(sequenceOutcome: .cancelled, hasStarted: true, hasEnded: false),
            .cancelled
        )
        XCTAssertEqual(
            NativeFileDrag.resolveLiveOutcome(sequenceOutcome: .rejected, hasStarted: false, hasEnded: false),
            .rejected
        )

        let drag = NativeFileDrag(
            hasPostEventAccess: { true },
            displayBoundsProvider: { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) },
            primaryDisplayHeightProvider: { 900 },
            executor: { _, geom, _ in
                callCount += 1
                if callCount == 1 {
                    // Simulate start timeout returning .rejected while AppKit session started late and has not ended yet.
                    let seqOutcome = await NativeFileDrag.runEventSequence(
                        geometry: geom,
                        postMouseEvent: { _, _, _ in true },
                        waitForSessionStart: { false },
                        waitForSessionEnd: { nil },
                        stepDelayMs: 0,
                        settleBeforeDownMs: 0,
                        hoverBeforeUpMs: 0
                    )
                    XCTAssertEqual(seqOutcome, .rejected)
                    let effective = NativeFileDrag.resolveLiveOutcome(
                        sequenceOutcome: seqOutcome,
                        hasStarted: true,
                        hasEnded: false
                    )
                    return .init(outcome: effective) { onSettled in
                        lateEndCallback = onSettled
                    }
                }
                secondStarted = true
                return .init(outcome: .dropped)
            }
        )

        var fallbackCalled = false
        let r1 = await drag.performDropWithFallback(urls: [sampleURL], at: 0.5, normY: 0.5, displayID: CGMainDisplayID()) {
            fallbackCalled = true
            return true
        }
        XCTAssertFalse(r1.dropped)
        XCTAssertFalse(r1.pasted)
        XCTAssertFalse(r1.cancelled)
        XCTAssertTrue(r1.pending)
        XCTAssertFalse(fallbackCalled, "Late-started unresolved session must NOT run clipboard fallback")
        XCTAssertNotNil(lateEndCallback)

        let t2 = Task { @MainActor in
            await drag.performDrop(urls: [sampleURL], at: 0.5, normY: 0.5, displayID: CGMainDisplayID())
        }
        await Task.yield()
        await Task.yield()
        XCTAssertFalse(secondStarted, "Queued drag must wait until late-started session fires endedAt:operation:")

        lateEndCallback?()
        let r2 = await t2.value
        XCTAssertTrue(r2)
        XCTAssertTrue(secondStarted)
    }

    @MainActor
    func testRunEventSequenceFailedMouseUpAtTargetRetriesReleaseAtStartCG() async {
        let geom = NativeFileDrag.computeDragGeometry(
            normX: 0.5,
            normY: 0.5,
            displayBounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            primaryDisplayHeight: 800,
            steps: 2
        )
        var mouseUpAttempts: [CGPoint] = []

        let outcome = await NativeFileDrag.runEventSequence(
            geometry: geom,
            postMouseEvent: { type, point, _ in
                if type == .leftMouseUp {
                    mouseUpAttempts.append(point)
                    // Fail at targetCG, succeed on deferred release at startCG.
                    return point == geom.startCG
                }
                return true
            },
            waitForSessionStart: { true },
            waitForSessionEnd: { .copy },
            stepDelayMs: 0,
            settleBeforeDownMs: 0,
            hoverBeforeUpMs: 0
        )

        XCTAssertEqual(outcome, .indeterminate)
        XCTAssertEqual(mouseUpAttempts, [geom.targetCG, geom.startCG])
    }

    @MainActor
    func testHostControllerPreservesGeneralPasteboardOnAcceptedNativeDragAndFallsBackOnRejection() async throws {
        let fm = FileManager.default
        let clipDir = fm.temporaryDirectory.appendingPathComponent("TailRemoteClipboard", isDirectory: true)
        try fm.createDirectory(at: clipDir, withIntermediateDirectories: true)
        let testFileName = "native-drag-unit-\(UUID().uuidString).txt"
        let testFileURL = clipDir.appendingPathComponent(testFileName)
        try Data("native-drag-payload".utf8).write(to: testFileURL)
        defer { try? fm.removeItem(at: testFileURL) }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let sentinel = "TAILREMOTE_UNIT_SENTINEL_\(UUID().uuidString)"
        pb.clearContents()
        pb.setString(sentinel, forType: .string)

        // 1. Accepted native drag leaves pasteboard untouched and never calls pasteAtAction.
        let hostAccept = HostController()
        hostAccept.transfer.pasteboard = pb
        var draggedURLs: [URL] = []
        var acceptPasteCalled = false
        hostAccept.pasteAtAction = { _, _, _ in
            acceptPasteCalled = true
            return true
        }
        hostAccept.nativeFileDrag = NativeFileDrag(
            hasPostEventAccess: { true },
            displayBoundsProvider: { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) },
            primaryDisplayHeightProvider: { 900 },
            executor: { urls, _, _ in
                draggedURLs = urls
                return .init(outcome: .dropped)
            }
        )

        let body = try JSONSerialization.data(withJSONObject: [
            "files": [testFileName],
            "paste": true,
            "x": 0.42,
            "y": 0.68,
        ])
        let req = HostRequest(
            method: "POST",
            path: "/api/clipboard",
            body: body,
            local: true,
            direct: false,
            directToken: nil,
            clientIP: nil,
            hostHeader: "127.0.0.1:17581",
            query: [:]
        )

        let acceptResp = await hostAccept.handle(req)
        XCTAssertEqual(acceptResp.status, 200)
        let acceptJSON = try JSONObject.decode(acceptResp.body)
        XCTAssertEqual(acceptJSON["pasted"] as? Bool, true)
        XCTAssertEqual(acceptJSON["dropped"] as? Bool, true)
        XCTAssertEqual(draggedURLs.map(\.lastPathComponent), [testFileName])
        XCTAssertFalse(acceptPasteCalled)
        XCTAssertEqual(pb.string(forType: .string), sentinel, "Pasteboard must remain untouched after accepted native drag")

        // 2. Rejected native drag falls back to writing file URLs to isolated pasteboard and invoking injected pasteAtAction.
        let hostReject = HostController()
        hostReject.transfer.pasteboard = pb
        var pasteArgs: (Double, Double, CGDirectDisplayID)?
        hostReject.pasteAtAction = { x, y, displayID in
            pasteArgs = (x, y, displayID)
            return true
        }
        hostReject.nativeFileDrag = NativeFileDrag(
            hasPostEventAccess: { true },
            displayBoundsProvider: { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) },
            primaryDisplayHeightProvider: { 900 },
            executor: { _, _, _ in .init(outcome: .rejected) }
        )

        let rejectResp = await hostReject.handle(req)
        XCTAssertEqual(rejectResp.status, 200)
        let rejectJSON = try JSONObject.decode(rejectResp.body)
        XCTAssertEqual(rejectJSON["dropped"] as? Bool, false)
        XCTAssertEqual(rejectJSON["pasted"] as? Bool, true)
        XCTAssertEqual(pasteArgs?.0 ?? -1, 0.42, accuracy: 0.0001)
        XCTAssertEqual(pasteArgs?.1 ?? -1, 0.68, accuracy: 0.0001)
        XCTAssertEqual(pasteArgs?.2, CGMainDisplayID())
        let pastedURLs = pb.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        XCTAssertEqual(
            pastedURLs.map { $0.resolvingSymlinksInPath().path },
            [testFileURL.resolvingSymlinksInPath().path]
        )

        // 3. Indeterminate native drag returns pending=true without touching pasteboard or invoking pasteAtAction.
        pb.clearContents()
        pb.setString(sentinel, forType: .string)
        let hostPending = HostController()
        hostPending.transfer.pasteboard = pb
        var pendingPasteCalled = false
        hostPending.pasteAtAction = { _, _, _ in
            pendingPasteCalled = true
            return true
        }
        hostPending.nativeFileDrag = NativeFileDrag(
            hasPostEventAccess: { true },
            displayBoundsProvider: { _ in CGRect(x: 0, y: 0, width: 1440, height: 900) },
            primaryDisplayHeightProvider: { 900 },
            executor: { _, _, _ in .init(outcome: .indeterminate) }
        )

        let pendingResp = await hostPending.handle(req)
        XCTAssertEqual(pendingResp.status, 200)
        let pendingJSON = try JSONObject.decode(pendingResp.body)
        XCTAssertEqual(pendingJSON["pasted"] as? Bool, false)
        XCTAssertEqual(pendingJSON["dropped"] as? Bool, false)
        XCTAssertEqual(pendingJSON["pending"] as? Bool, true)
        XCTAssertFalse(pendingPasteCalled)
        XCTAssertEqual(pb.string(forType: .string), sentinel)
    }
}
