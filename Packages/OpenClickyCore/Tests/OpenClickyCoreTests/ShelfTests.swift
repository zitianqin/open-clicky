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
        let openFrame = ShelfGeometry.openShelfFrame(on: offCentreScreen, contentSize: CGSize(width: 320, height: 100), mode: .expanded)
        #expect(openFrame.midX == 400)
    }

    // A screen away from the global origin (an external display set as main, with the
    // built-in one beside it): the notch is found on that screen whether the system
    // gives the areas beside it in global coordinates or the screen's own.
    @Test func theNotchIsFoundOnAScreenAwayFromTheGlobalOrigin() throws {
        let screenFrame = CGRect(x: -1512, y: 300, width: 1512, height: 982)
        let globalAreasScreen = ShelfScreenMetrics(
            frame: screenFrame,
            visibleFrame: CGRect(x: -1512, y: 300, width: 1512, height: 949),
            safeAreaTopInset: 32,
            auxiliaryTopLeftArea: CGRect(x: -1512, y: 1250, width: 663.5, height: 32),
            auxiliaryTopRightArea: CGRect(x: -663.5, y: 1250, width: 663.5, height: 32)
        )
        let localAreasScreen = ShelfScreenMetrics(
            frame: screenFrame,
            visibleFrame: CGRect(x: -1512, y: 300, width: 1512, height: 949),
            safeAreaTopInset: 32,
            auxiliaryTopLeftArea: CGRect(x: 0, y: 950, width: 663.5, height: 32),
            auxiliaryTopRightArea: CGRect(x: 848.5, y: 950, width: 663.5, height: 32)
        )
        let expectedNotchRect = CGRect(x: -1512 + 663.5, y: 1250, width: 185, height: 32)
        #expect(globalAreasScreen.notchRect == expectedNotchRect)
        #expect(localAreasScreen.notchRect == expectedNotchRect)

        // The pill's limits are the screen's own edges too: a status can't push it off.
        for screenMetrics in [globalAreasScreen, localAreasScreen] {
            let speakingPill = try #require(ShelfGeometry.collapsedPillFrame(on: screenMetrics, statusGlyph: .speaking, isHovered: false))
            #expect(speakingPill == CGRect(x: expectedNotchRect.minX - ShelfGeometry.pillStatusWidthBesideNotch, y: 1250, width: 185 + ShelfGeometry.pillStatusWidthBesideNotch, height: 32))
            let openFrame = ShelfGeometry.openShelfFrame(on: screenMetrics, contentSize: CGSize(width: 340, height: 200), mode: .expanded)
            #expect(openFrame.midX == expectedNotchRect.midX)
            #expect(openFrame.maxY == expectedNotchRect.minY)
        }
    }

    @Test func theIdlePillIsTheNotch() throws {
        let notchRect = try #require(notchScreen.notchRect)
        #expect(ShelfGeometry.collapsedPillFrame(on: notchScreen, statusGlyph: nil, isHovered: false) == notchRect)
        #expect(ShelfGeometry.collapsedPillFrame(on: edgeScreen, statusGlyph: .speaking, isHovered: false) == nil)
    }

    // Each status widens the pill only on its glyph's side, so the menu bar items on
    // the other side stay uncovered: the voice on the left, the jobs on the right.
    @Test func aStatusWidensThePillOnlyOnItsGlyphsSide() throws {
        let notchRect = try #require(notchScreen.notchRect)
        let statusWidth = ShelfGeometry.pillStatusWidthBesideNotch
        for voiceGlyph in [ShelfStatusGlyph.listening, .thinking, .speaking] {
            #expect(voiceGlyph.pillSide == .leftOfNotch)
            let voicePill = try #require(ShelfGeometry.collapsedPillFrame(on: notchScreen, statusGlyph: voiceGlyph, isHovered: false))
            #expect(voicePill == CGRect(x: notchRect.minX - statusWidth, y: notchRect.minY, width: notchRect.width + statusWidth, height: notchRect.height))
        }
        for jobGlyph in [ShelfStatusGlyph.jobNeedsYou, .jobsWorking(count: 2)] {
            #expect(jobGlyph.pillSide == .rightOfNotch)
            let jobPill = try #require(ShelfGeometry.collapsedPillFrame(on: notchScreen, statusGlyph: jobGlyph, isHovered: false))
            #expect(jobPill == CGRect(x: notchRect.minX, y: notchRect.minY, width: notchRect.width + statusWidth, height: notchRect.height))
        }
    }

    // Hover makes the idle pill visible: a thin rim on each side without a status.
    @Test func hoverWidensThePillWhereItShowsNoStatus() throws {
        let notchRect = try #require(notchScreen.notchRect)
        let hoverWidth = ShelfGeometry.pillHoverWidthBesideNotch
        let hoveredIdlePill = try #require(ShelfGeometry.collapsedPillFrame(on: notchScreen, statusGlyph: nil, isHovered: true))
        #expect(hoveredIdlePill == notchRect.insetBy(dx: -hoverWidth, dy: 0))
        let hoveredJobsPill = try #require(ShelfGeometry.collapsedPillFrame(on: notchScreen, statusGlyph: .jobsWorking(count: 1), isHovered: true))
        #expect(hoveredJobsPill.minX == notchRect.minX - hoverWidth)
        #expect(hoveredJobsPill.maxX == notchRect.maxX + ShelfGeometry.pillStatusWidthBesideNotch)
    }

    // The open shelf hangs from the notch's bottom edge, so the menu bar strip beside
    // the notch is never covered, however wide the shelf.
    @Test func anOpenNotchShelfHangsCentredBelowTheMenuBarStrip() {
        let openFrame = ShelfGeometry.openShelfFrame(on: notchScreen, contentSize: CGSize(width: 340, height: 200), mode: .expanded)
        #expect(openFrame == CGRect(x: 756 - 170, y: 950 - 200, width: 340, height: 200))
        // Never narrower than the notch it hangs from.
        let narrowFrame = ShelfGeometry.openShelfFrame(on: notchScreen, contentSize: CGSize(width: 50, height: 200), mode: .peek)
        #expect(narrowFrame.width == 185)
        #expect(narrowFrame.maxY == 950)
    }

    @Test func theEdgeShelfSitsInTheTopRightCornerOfTheVisibleFrame() {
        let openFrame = ShelfGeometry.openShelfFrame(on: edgeScreen, contentSize: CGSize(width: 320, height: 200), mode: .collapsed)
        let margin = ShelfGeometry.screenEdgeMargin
        #expect(openFrame == CGRect(x: 1512 + 2560 - 320 - margin, y: 70 + 1345 - 200 - margin, width: 320, height: 200))
    }

    @Test func contentTallerThanTheScreenIsCapped() {
        let tallContent = CGSize(width: 320, height: 5000)
        let notchFrame = ShelfGeometry.openShelfFrame(on: notchScreen, contentSize: tallContent, mode: .expanded)
        #expect(notchFrame.height == 950 - ShelfGeometry.notchShelfBottomMargin)
        #expect(notchFrame.minY == ShelfGeometry.notchShelfBottomMargin)
        let edgeFrame = ShelfGeometry.openShelfFrame(on: edgeScreen, contentSize: tallContent, mode: .expanded)
        #expect(edgeFrame.height == 1345 - 2 * ShelfGeometry.screenEdgeMargin)
        #expect(edgeFrame.minY == 70 + ShelfGeometry.screenEdgeMargin)
    }

    // A peek is a glance: capped well short of the screen, from the notch and at the edge.
    @Test func aPeekIsCappedAtTheMaximumPeekHeight() {
        let tallContent = CGSize(width: 320, height: 5000)
        let notchPeek = ShelfGeometry.openShelfFrame(on: notchScreen, contentSize: tallContent, mode: .peek)
        #expect(notchPeek.height == ShelfGeometry.maximumPeekHeight)
        #expect(notchPeek.maxY == 950)
        let edgePeek = ShelfGeometry.openShelfFrame(on: edgeScreen, contentSize: tallContent, mode: .peek)
        #expect(edgePeek.height == ShelfGeometry.maximumPeekHeight)
        // Shorter content keeps its own height.
        let shortPeek = ShelfGeometry.openShelfFrame(on: notchScreen, contentSize: CGSize(width: 320, height: 120), mode: .peek)
        #expect(shortPeek.height == 120)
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

    @Test func withNothingToShowTheNotchShowsThePillAndTheEdgeNothing() throws {
        var shelfPresentation = ShelfPresentation()
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .collapsed)
        #expect(shelfPresentation.mode(anchor: .screenEdge) == .hidden)
        shelfPresentation.handle(.jobCardsChanged([try card(afterEvents: Self.running)]))
        #expect(shelfPresentation.mode(anchor: .screenEdge) == .collapsed)
    }

    @Test func aVoiceAnswerPeeksAndTheNextPressClosesIt() {
        var shelfPresentation = ShelfPresentation()
        shelfPresentation.handle(.answerStarted(origin: .voice))
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .peek)
        shelfPresentation.handle(.shortcutPressConfirmed)
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .collapsed)
    }

    @Test func aPeekClosesOnAnOutsideClickAndExpandsOnAClick() {
        var shelfPresentation = ShelfPresentation()
        shelfPresentation.handle(.answerStarted(origin: .suggestion))
        shelfPresentation.handle(.dismissRequested)
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .collapsed)

        shelfPresentation.handle(.answerStarted(origin: .voice))
        shelfPresentation.handle(.peekClicked)
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .expanded)
        // Once expanded, the next press and answer leave it expanded.
        shelfPresentation.handle(.shortcutPressConfirmed)
        shelfPresentation.handle(.answerStarted(origin: .voice))
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .expanded)
    }

    // During a call the caption already shows the answer: no peek, or the peek goes.
    @Test func anAnswerShownSilentlyDoesntPeek() {
        var shelfPresentation = ShelfPresentation()
        shelfPresentation.handle(.answerStarted(origin: .voice))
        shelfPresentation.handle(.answerShownSilently)
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .collapsed)

        // An expanded shelf stays: the answer is in the conversation it shows.
        shelfPresentation.handle(.pillClicked)
        shelfPresentation.handle(.answerStarted(origin: .voice))
        shelfPresentation.handle(.answerShownSilently)
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .expanded)
    }

    @Test func aJobNewlyNeedingYouExpandsTheShelfOnce() throws {
        let jobID = JobID(uuid: UUID())
        var shelfPresentation = ShelfPresentation()
        shelfPresentation.handle(.jobCardsChanged([try card(afterEvents: Self.running, jobID: jobID)]))
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .collapsed)

        let needingYouCard = try card(afterEvents: Self.needingYou, jobID: jobID)
        shelfPresentation.handle(.jobCardsChanged([needingYouCard]))
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .expanded)

        // Closed while the same job still waits: other changes don't reopen it.
        shelfPresentation.handle(.dismissRequested)
        shelfPresentation.handle(.jobCardsChanged([needingYouCard]))
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .collapsed)

        // A Jobs list click shows the cards.
        shelfPresentation.handle(.jobCardShowRequested)
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .expanded)
    }

    // A click on the pill with nothing to show leaves it closed, so a later answer
    // peeks instead of opening the whole shelf.
    @Test func anEmptyShelfNeverOpensOrRemembersBeingOpened() {
        var shelfPresentation = ShelfPresentation()
        shelfPresentation.handle(.pillClicked)
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .collapsed)
        shelfPresentation.handle(.answerStarted(origin: .voice))
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .peek)
    }

    // New chat and an agent switch both clear the conversation: a peek or an expanded
    // shelf closes, and the next answer peeks.
    @Test func clearingTheConversationClosesTheShelfAndTheNextAnswerPeeks() throws {
        var shelfPresentation = ShelfPresentation()
        shelfPresentation.handle(.answerStarted(origin: .voice))
        shelfPresentation.handle(.conversationCleared)
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .collapsed)

        shelfPresentation.handle(.answerStarted(origin: .voice))
        shelfPresentation.handle(.peekClicked)
        shelfPresentation.handle(.conversationCleared)
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .collapsed)
        shelfPresentation.handle(.answerStarted(origin: .voice))
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .peek)

        // With job cards still stacked, an expanded shelf closes too.
        shelfPresentation.handle(.jobCardsChanged([try card(afterEvents: Self.running)]))
        shelfPresentation.handle(.peekClicked)
        shelfPresentation.handle(.conversationCleared)
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .collapsed)
    }

    // The last card dismissed with no conversation leaves nothing to show: it closes.
    @Test func theLastCardGoingClosesAShelfWithNoConversation() throws {
        var shelfPresentation = ShelfPresentation()
        shelfPresentation.handle(.jobCardsChanged([try card(afterEvents: Self.needingYou)]))
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .expanded)
        shelfPresentation.handle(.jobCardsChanged([]))
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .collapsed)
        #expect(shelfPresentation.mode(anchor: .screenEdge) == .hidden)
        shelfPresentation.handle(.answerStarted(origin: .voice))
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .peek)

        // With a conversation it stays open: there's still something to show.
        shelfPresentation.handle(.peekClicked)
        shelfPresentation.handle(.jobCardsChanged([try card(afterEvents: Self.running)]))
        shelfPresentation.handle(.jobCardsChanged([]))
        #expect(shelfPresentation.mode(anchor: notchAnchor) == .expanded)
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
