import XCTest

@testable import BurstClustering

final class PagerPositionTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    /// Stacks (newest first): c | burst b3 b2 b1 | a
    private var order: CullOrder {
        CullOrder(
            photos: [("a", t0), ("b1", t0 + 10), ("b2", t0 + 10.1), ("b3", t0 + 10.2), ("c", t0 + 20)],
            bursts: [("b1", ["b1", "b2", "b3"])], settings: .init(direction: .newestFirst, bestFirst: false))
    }

    func testStartsOnTheTappedPhotoMidBurst() {
        let position = PagerPosition(photoID: "b2", in: order, now: t0)
        XCTAssertEqual(position.stackID, "b1")
        XCTAssertEqual(position.currentPhotoID(in: order), "b2")
        XCTAssertEqual(position.pendingPhotoID(inStack: "b1"), "b2")  // the view must scroll there
    }

    func testReportsBeforeLandingDontOverrideAFreshMove() {
        var position = PagerPosition(photoID: "b2", in: order, now: t0)
        // The stack appears at its top before the seed scroll runs.
        position.reportShown("b3", inStack: "b1", now: t0 + 0.05)
        XCTAssertEqual(position.currentPhotoID(in: order), "b2")
        position.reportShown("b2", inStack: "b1", now: t0 + 0.2)
        XCTAssertNil(position.pendingPhotoID(inStack: "b1"))
        XCTAssertEqual(position.currentPhotoID(in: order), "b2")
    }

    func testAMoveThatNeverLandsExpiresToWhatsOnScreen() {
        var position = PagerPosition(photoID: "c", in: order, now: t0)
        position.move(to: "b2", in: order, now: t0)
        position.reportShown("b3", inStack: "b1", now: t0 + 0.1)
        position.expirePending(now: t0 + 1)
        XCTAssertEqual(position.currentPhotoID(in: order), "b3")  // indicator = screen
    }

    func testSwipesUpdateTheCurrentFrame() {
        var position = PagerPosition(photoID: "b3", in: order, now: t0)
        XCTAssertNil(position.pendingPhotoID(inStack: "b1"))  // top frame: nothing to scroll
        position.reportShown("b2", inStack: "b1", now: t0 + 1)
        XCTAssertEqual(position.currentPhotoID(in: order), "b2")
    }

    func testMoveWithinStackVersusAcross() {
        var position = PagerPosition(photoID: "b3", in: order, now: t0)
        XCTAssertTrue(position.move(to: "b2", in: order, now: t0))  // scroll the stack
        XCTAssertEqual(position.currentPhotoID(in: order), "b2")  // at once, for quick taps
        XCTAssertFalse(position.move(to: "a", in: order, now: t0))  // page over
        XCTAssertEqual(position.stackID, "a")
    }

    func testPagingBackShowsWhatTheStackStillShows() {
        var position = PagerPosition(photoID: "b3", in: order, now: t0)
        position.reportShown("b1", inStack: "b1", now: t0)
        position.pageChanged(to: "a", in: order, now: t0)
        XCTAssertEqual(position.currentPhotoID(in: order), "a")
        position.pageChanged(to: "b1", in: order, now: t0)
        XCTAssertEqual(position.currentPhotoID(in: order), "b1")
        XCTAssertNil(position.pendingPhotoID(inStack: "b1"))  // still shown: nothing to scroll
    }

    func testPagingBackToARebuiltStackResumesMidBurst() {
        var position = PagerPosition(photoID: "b3", in: order, now: t0)
        position.reportShown("b2", inStack: "b1", now: t0)
        position.pageChanged(to: "a", in: order, now: t0)
        // The stack's page was discarded; rebuilt, it reports its top.
        position.reportShown("b3", inStack: "b1", now: t0 + 1)
        position.pageChanged(to: "b1", in: order, now: t0 + 2)
        XCTAssertEqual(position.pendingPhotoID(inStack: "b1"), "b2")  // the view scrolls back
        XCTAssertEqual(position.currentPhotoID(in: order), "b2")
    }

    func testReconcileFollowsThePhotoIntoANewStack() {
        var position = PagerPosition(photoID: "c", in: order, now: t0)
        // c becomes the newest frame of a burst led by "b1".
        let regrouped = CullOrder(
            photos: [("a", t0), ("b1", t0 + 10), ("c", t0 + 10.5)],
            bursts: [("b1", ["b1", "c"])], settings: .init(direction: .newestFirst, bestFirst: false))
        position.reconcile(from: order, to: regrouped)
        XCTAssertEqual(position.stackID, "b1")
    }

    func testAnotherBurstReRankedStartsOverAtItsNewTop() {
        // On photo "c"; the burst next door showed b2 when b1 became best.
        var position = PagerPosition(photoID: "c", in: order, now: t0)
        position.reportShown("b2", inStack: "b1", now: t0)
        let reRanked = CullOrder(
            photos: [("a", t0), ("b1", t0 + 10), ("b2", t0 + 10.1), ("b3", t0 + 10.2), ("c", t0 + 20)],
            bursts: [("b1", ["b1", "b2", "b3"])], settings: .init(direction: .newestFirst, bestFirst: true),
            best: ["b1": "b1"])
        XCTAssertEqual(position.reconcile(from: order, to: reRanked), ["b1"])
        XCTAssertEqual(position.photoID(inStack: "b1", in: reRanked), "b1")  // its new top, not b2
        XCTAssertEqual(position.currentPhotoID(in: reRanked), "c")
    }

    func testTheBurstOnScreenIsLeftAlone() {
        var position = PagerPosition(photoID: "b3", in: order, now: t0)
        position.reportShown("b2", inStack: "b1", now: t0)
        let appended = CullOrder(
            photos: [
                ("a", t0), ("b1", t0 + 10), ("b2", t0 + 10.1), ("b3", t0 + 10.2), ("b4", t0 + 10.3), ("c", t0 + 20),
            ],
            bursts: [("b1", ["b1", "b2", "b3", "b4"])], settings: .init(direction: .newestFirst, bestFirst: false))
        XCTAssertEqual(position.reconcile(from: order, to: appended), [])
        XCTAssertEqual(position.currentPhotoID(in: appended), "b2")
    }

    func testReconcileKeepsCurrentPhotoWhenMergedIntoNonFirstSlotOfNewStack() {
        // Repro: viewing single photo "c" (never reported via ScrollView) when
        // an older "c0" and newer "c2" arrive to form burst "c0" = ["c2", "c", "c0"].
        // reconcile moved stackID to "c0" without setting pending/shown, so
        // currentPhotoID jumped from "c" to "c2".
        let before = CullOrder(
            photos: [("a", t0), ("c", t0 + 20)],
            bursts: [], settings: .init(direction: .newestFirst, bestFirst: false))
        var position = PagerPosition(photoID: "c", in: before, now: t0)
        XCTAssertEqual(position.currentPhotoID(in: before), "c")

        let after = CullOrder(
            photos: [("a", t0), ("c0", t0 + 19.9), ("c", t0 + 20.0), ("c2", t0 + 20.1)],
            bursts: [("c0", ["c0", "c", "c2"])], settings: .init(direction: .newestFirst, bestFirst: false))
        position.reconcile(from: before, to: after)
        XCTAssertEqual(position.stackID, "c0")
        XCTAssertEqual(position.currentPhotoID(in: after), "c")
        XCTAssertEqual(position.pendingPhotoID(inStack: "c0"), "c")
    }

    func testReconcileKeepsCurrentPhotoAcrossDirectionFlipWithoutPriorReport() {
        var position = PagerPosition(photoID: "b3", in: order, now: t0)
        // Before any ScrollView report lands, user flips direction to oldestFirst:
        // stack "b1" becomes ["b1", "b2", "b3"], where "b3" is now index 2.
        let flipped = CullOrder(
            photos: [("a", t0), ("b1", t0 + 10), ("b2", t0 + 10.1), ("b3", t0 + 10.2), ("c", t0 + 20)],
            bursts: [("b1", ["b1", "b2", "b3"])], settings: .init(direction: .oldestFirst, bestFirst: false))
        position.reconcile(from: order, to: flipped)
        XCTAssertEqual(position.currentPhotoID(in: flipped), "b3")
        XCTAssertEqual(position.pendingPhotoID(inStack: "b1"), "b3")
    }

    func testReconcileAdvancesToNextSurvivingPhotoWhenFilteredOut() {
        // Stacks (newest first): c | burst b3 b2 b1 | a
        // Viewing rated b3 & b2 when "Unrated Only" turns on (leaving c, b1, a):
        // must land on b1 (the next surviving photo), NOT snap back to stack 0 ("c").
        var position = PagerPosition(photoID: "b3", in: order, now: t0)
        let unrated = CullOrder(
            photos: [("a", t0), ("b1", t0 + 10), ("c", t0 + 20)],
            bursts: [("b1", ["b1", "b2", "b3"])], settings: .init(direction: .newestFirst, bestFirst: false))
        position.reconcile(from: order, to: unrated, now: t0 + 1)
        XCTAssertEqual(position.stackID, "b1")
        XCTAssertEqual(position.currentPhotoID(in: unrated), "b1")
    }

    func testReconcileMidBurstFilteredOutLandsOnNextBurstMember() {
        // Viewing b2 mid-burst when b2 alone is filtered out (leaving b3, b1):
        // lands on b1 (member index 1 of stack "b1") rather than snapping to b3.
        var position = PagerPosition(photoID: "b3", in: order, now: t0)
        position.reportShown("b2", inStack: "b1", now: t0)
        let withoutB2 = CullOrder(
            photos: [("a", t0), ("b1", t0 + 10), ("b3", t0 + 10.2), ("c", t0 + 20)],
            bursts: [("b1", ["b1", "b2", "b3"])], settings: .init(direction: .newestFirst, bestFirst: false))
        position.reconcile(from: order, to: withoutB2, now: t0 + 1)
        XCTAssertEqual(position.stackID, "b1")
        XCTAssertEqual(position.currentPhotoID(in: withoutB2), "b1")
        XCTAssertEqual(position.pendingPhotoID(inStack: "b1"), "b1")
    }

    func testReconcileTailFilteredOutAndEmptyToRestored() {
        // Viewing tail photo "a" when "a" is filtered out: lands on nearest
        // preceding survivor "b1", not stack 0 ("c").
        var position = PagerPosition(photoID: "a", in: order, now: t0)
        let withoutA = CullOrder(
            photos: [("b1", t0 + 10), ("b2", t0 + 10.1), ("b3", t0 + 10.2), ("c", t0 + 20)],
            bursts: [("b1", ["b1", "b2", "b3"])], settings: .init(direction: .newestFirst, bestFirst: false))
        position.reconcile(from: order, to: withoutA, now: t0 + 1)
        XCTAssertEqual(position.currentPhotoID(in: withoutA), "b1")
        XCTAssertEqual(position.pendingPhotoID(inStack: "b1"), "b1")

        // All photos filtered out (0 unrated left), then filter turned back off:
        position.reconcile(from: withoutA, to: .empty, now: t0 + 2)
        XCTAssertEqual(position.stackID, "")
        XCTAssertNil(position.currentPhotoID(in: .empty))

        position.reconcile(from: .empty, to: order, now: t0 + 3)
        XCTAssertEqual(position.stackID, "c")
        XCTAssertEqual(position.currentPhotoID(in: order), "c")
    }
}
