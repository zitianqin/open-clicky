import CoreGraphics
import Foundation
import Testing
@testable import OpenClickyCore

struct ShelfGeometryTests {
    // Measured on a 14-inch MacBook Pro (macOS 27.2): the notch spans 663.5–848.5, 32 pt tall.
    private let notchScreen = ShelfScreenMetrics(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 949),
        safeAreaTopInset: 32,
        auxiliaryTopLeftArea: CGRect(x: 0, y: 950, width: 663.5, height: 32),
        auxiliaryTopRightArea: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)
    )
    // An external display to the right of the built-in one, without a notch.
    private let edgeScreen = ShelfScreenMetrics(
        frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1512, y: 70, width: 2560, height: 1345),
        safeAreaTopInset: 0,
        auxiliaryTopLeftArea: nil,
        auxiliaryTopRightArea: nil
    )

    @Test func theNotchComesFromTheAreasBesideItAndTheInset() {
        #expect(ShelfGeometry.anchor(for: notchScreen) == .notch(notchRect: CGRect(x: 663.5, y: 950, width: 185, height: 32)))
        #expect(ShelfGeometry.anchor(for: edgeScreen) == .screenEdge)
    }

    // Uneven areas beside the notch (not centred on the screen) still give the gap between them.
    @Test func anOffCentreNotchIsFoundWhereItIs() {
        let offCentreScreen = ShelfScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 1000, height: 600),
            visibleFrame: CGRect(x: 0, y: 0, width: 1000, height: 570),
            safeAreaTopInset: 30,
            auxiliaryTopLeftArea: CGRect(x: 0, y: 570, width: 300, height: 30),
            auxiliaryTopRightArea: CGRect(x: 500, y: 570, width: 500, height: 30)
        )
        #expect(offCentreScreen.notchRect == CGRect(x: 300, y: 570, width: 200, height: 30))
        let openFrame = ShelfGeometry.openShelfFrame(on: offCentreScreen, contentSize: CGSize(width: 320, height: 100))
        #expect(openFrame.midX == 400)
    }

    @Test func theIdlePillIsTheNotchAndAStatusWidensItOnBothSides() throws {
        let notchRect = try #require(notchScreen.notchRect)
        #expect(ShelfGeometry.collapsedPillFrame(on: notchScreen, isShowingStatus: false) == notchRect)
        let statusPill = try #require(ShelfGeometry.collapsedPillFrame(on: notchScreen, isShowingStatus: true))
        #expect(statusPill == notchRect.insetBy(dx: -ShelfGeometry.pillStatusWidthBesideNotch, dy: 0))
        #expect(ShelfGeometry.collapsedPillFrame(on: edgeScreen, isShowingStatus: true) == nil)
    }

    @Test func anOpenNotchShelfHangsCentredFromTheTop() {
        let openFrame = ShelfGeometry.openShelfFrame(on: notchScreen, contentSize: CGSize(width: 340, height: 300))
        #expect(openFrame == CGRect(x: 756 - 170, y: 982 - 300, width: 340, height: 300))
        // Never narrower than the notch it hangs from.
        let narrowFrame = ShelfGeometry.openShelfFrame(on: notchScreen, contentSize: CGSize(width: 50, height: 300))
        #expect(narrowFrame.width == 185)
        #expect(ShelfGeometry.contentTopInset(on: notchScreen) == 32)
    }

    @Test func theEdgeShelfSitsInTheTopRightCornerOfTheVisibleFrame() {
        let openFrame = ShelfGeometry.openShelfFrame(on: edgeScreen, contentSize: CGSize(width: 320, height: 200))
        let margin = ShelfGeometry.screenEdgeMargin
        #expect(openFrame == CGRect(x: 1512 + 2560 - 320 - margin, y: 70 + 1345 - 200 - margin, width: 320, height: 200))
        #expect(ShelfGeometry.contentTopInset(on: edgeScreen) == 0)
    }

    @Test func contentTallerThanTheScreenIsCapped() {
        let tallContent = CGSize(width: 320, height: 5000)
        let notchFrame = ShelfGeometry.openShelfFrame(on: notchScreen, contentSize: tallContent)
        #expect(notchFrame.height == 982 - ShelfGeometry.notchShelfBottomMargin)
        #expect(notchFrame.minY == ShelfGeometry.notchShelfBottomMargin)
        let edgeFrame = ShelfGeometry.openShelfFrame(on: edgeScreen, contentSize: tallContent)
        #expect(edgeFrame.height == 1345 - 2 * ShelfGeometry.screenEdgeMargin)
        #expect(edgeFrame.minY == 70 + ShelfGeometry.screenEdgeMargin)
    }
}

struct ShelfPresentationTests {
    private let notchAnchor = ShelfAnchor.notch(notchRect: CGRect(x: 663.5, y: 950, width: 185, height: 32))

    private func card(afterEvents events: [JobLifecycleEvent], jobID: JobID = JobID(uuid: UUID())) throws -> JobCardPresentation {
        var jobRecord = JobRecord(id: jobID, title: "Report", brief: "Write it.", agentKind: .claudeCode, modelIdentifier: "", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        for event in events {
            try jobRecord.applyLifecycleEvent(event, at: Date(timeIntervalSince1970: 1_800_000_000))
        }
        return JobCardPresentation(jobRecord: jobRecord)
    }

    private static let running: [JobLifecycleEvent] = [.slotGranted, .sessionStarted]
    private static let needingYou = running + [.approvalRequested(JobApprovalRequest(requestID: "r1", toolName: "WebFetch", displayName: "Fetch", inputSummary: "Read a page", toolInput: .object([:]), target: .url("https://example.com")))]

    @Test func withNothingToShowTheNotchShowsThePillAndTheEdgeNothing() {
        let shelfPresentation = ShelfPresentation()
        #expect(shelfPresentation.mode(anchor: notchAnchor, hasConversation: false, hasJobCards: false) == .collapsed)
        #expect(shelfPresentation.mode(anchor: .screenEdge, hasConversation: false, hasJobCards: false) == .hidden)
        #expect(shelfPresentation.mode(anchor: .screenEdge, hasConversation: true, hasJobCards: true) == .collapsed)
    }

    @Test func aVoiceAnswerPeeksAndTheNextPressClosesIt() {
        var shelfPresentation = ShelfPresentation()
        shelfPresentation.handle(.answerStarted(origin: .voice))
        #expect(shelfPresentation.mode(anchor: notchAnchor, hasConversation: true, hasJobCards: false) == .peek)
        shelfPresentation.handle(.shortcutPressConfirmed)
        #expect(shelfPresentation.mode(anchor: notchAnchor, hasConversation: true, hasJobCards: false) == .collapsed)
    }

    @Test func aPeekClosesOnAnOutsideClickAndExpandsOnAClick() {
        var shelfPresentation = ShelfPresentation()
        shelfPresentation.handle(.answerStarted(origin: .suggestion))
        shelfPresentation.handle(.dismissRequested)
        #expect(shelfPresentation.mode(anchor: notchAnchor, hasConversation: true, hasJobCards: false) == .collapsed)

        shelfPresentation.handle(.answerStarted(origin: .voice))
        shelfPresentation.handle(.peekClicked)
        #expect(shelfPresentation.mode(anchor: notchAnchor, hasConversation: true, hasJobCards: false) == .expanded)
        // Once expanded, the next press and answer leave it expanded.
        shelfPresentation.handle(.shortcutPressConfirmed)
        shelfPresentation.handle(.answerStarted(origin: .voice))
        #expect(shelfPresentation.mode(anchor: notchAnchor, hasConversation: true, hasJobCards: false) == .expanded)
    }

    @Test func aJobNewlyNeedingYouExpandsTheShelfOnce() throws {
        let jobID = JobID(uuid: UUID())
        var shelfPresentation = ShelfPresentation()
        shelfPresentation.handle(.jobCardsChanged([try card(afterEvents: Self.running, jobID: jobID)]))
        #expect(shelfPresentation.mode(anchor: notchAnchor, hasConversation: false, hasJobCards: true) == .collapsed)

        let needingYouCard = try card(afterEvents: Self.needingYou, jobID: jobID)
        shelfPresentation.handle(.jobCardsChanged([needingYouCard]))
        #expect(shelfPresentation.mode(anchor: notchAnchor, hasConversation: false, hasJobCards: true) == .expanded)

        // Closed while the same job still waits: other changes don't reopen it.
        shelfPresentation.handle(.dismissRequested)
        shelfPresentation.handle(.jobCardsChanged([needingYouCard]))
        #expect(shelfPresentation.mode(anchor: notchAnchor, hasConversation: false, hasJobCards: true) == .collapsed)

        // A Jobs list click shows the cards.
        shelfPresentation.handle(.jobCardShowRequested)
        #expect(shelfPresentation.mode(anchor: notchAnchor, hasConversation: false, hasJobCards: true) == .expanded)
    }

    @Test func clearingTheConversationEndsThePeekAndAnEmptyShelfNeverOpens() {
        var shelfPresentation = ShelfPresentation()
        shelfPresentation.handle(.answerStarted(origin: .voice))
        shelfPresentation.handle(.conversationCleared)
        #expect(shelfPresentation.mode(anchor: notchAnchor, hasConversation: true, hasJobCards: false) == .collapsed)

        shelfPresentation.handle(.pillClicked)
        #expect(shelfPresentation.mode(anchor: notchAnchor, hasConversation: false, hasJobCards: false) == .collapsed)
    }

    @Test func thePillShowsTheVoiceFirstThenANeedThenTheWorkingCount() throws {
        let workingCards = [try card(afterEvents: Self.running), try card(afterEvents: Self.running)]
        #expect(ShelfPresentation.statusGlyph(voiceActivity: .idle, stackedJobCards: []) == nil)
        #expect(ShelfPresentation.statusGlyph(voiceActivity: .idle, stackedJobCards: workingCards) == .jobsWorking(count: 2))
        let withNeed = workingCards + [try card(afterEvents: Self.needingYou)]
        #expect(ShelfPresentation.statusGlyph(voiceActivity: .idle, stackedJobCards: withNeed) == .jobNeedsYou)
        #expect(ShelfPresentation.statusGlyph(voiceActivity: .listening, stackedJobCards: withNeed) == .listening)
        #expect(ShelfPresentation.statusGlyph(voiceActivity: .thinking, stackedJobCards: []) == .thinking)
        #expect(ShelfPresentation.statusGlyph(voiceActivity: .speaking, stackedJobCards: []) == .speaking)
    }
}
