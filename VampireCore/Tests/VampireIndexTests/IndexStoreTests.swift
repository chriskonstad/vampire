import CullIntent
import GRDB
import SonyMakerNotes
import XCTest

@testable import VampireIndex

final class IndexStoreTests: XCTestCase {
    var store: IndexStore!

    override func setUpWithError() throws {
        store = try IndexStore()  // in-memory
    }

    func record(_ id: String, date: TimeInterval = 0, indexed: Bool = false) -> AssetIndexRecord {
        var record = AssetIndexRecord(
            assetID: id,
            creationDate: Date(timeIntervalSince1970: 1_750_000_000 + date),
            pixelWidth: 9504,
            pixelHeight: 6336,
            isRAW: true,
            indexedAt: indexed ? Date(timeIntervalSince1970: 1_750_100_000) : nil
        )
        if indexed { record.indexVersion = IndexStore.currentIndexVersion }
        return record
    }

    // MARK: - Asset round-trips

    func testUpsertAndFetchRoundTrip() throws {
        var input = record("asset-1", indexed: true)
        input.cameraModel = "ILCE-7RM5"
        input.focusImageWidth = 9504
        input.focusImageHeight = 6336
        input.focusX = 4000
        input.focusY = 3000
        input.featurePrint = [0.25, -1.5, 3.0]
        input.bestFaceQuality = 0.87
        input.faceCount = 2

        try store.upsert(input)
        let fetched = try XCTUnwrap(try store.asset(id: "asset-1"))

        XCTAssertEqual(fetched, input)
        XCTAssertEqual(
            fetched.focusLocation,
            FocusLocation(imageWidth: 9504, imageHeight: 6336, x: 4000, y: 3000)
        )
        XCTAssertEqual(fetched.featurePrint, [0.25, -1.5, 3.0])
    }

    func testUpsertOverwrites() throws {
        try store.upsert(record("a"))
        var updated = record("a", indexed: true)
        updated.faceCount = 3
        try store.upsert(updated)

        XCTAssertEqual(try store.asset(id: "a")?.faceCount, 3)
        XCTAssertEqual(try store.allAssets().count, 1)
    }

    func testAllAssetsOrderedByCreationDate() throws {
        try store.upsert([record("later", date: 100), record("earlier", date: 0)])
        XCTAssertEqual(try store.allAssets().map(\.assetID), ["earlier", "later"])
    }

    func testIndexedAssetIDsForResume() throws {
        try store.upsert([record("done", indexed: true), record("pending")])
        XCTAssertEqual(try store.indexedAssetIDs(), ["done"])

        // Rows from an older extraction pipeline re-index automatically.
        var stale = record("stale", indexed: true)
        stale.indexVersion = IndexStore.currentIndexVersion - 1
        try store.upsert(stale)
        XCTAssertEqual(try store.indexedAssetIDs(), ["done"])
        XCTAssertEqual(try store.indexedAssetIDs(minimumVersion: 0), ["done", "stale"])
    }

    // MARK: - Faces

    func testFacesReplaceAndQualityOrdering() throws {
        try store.upsert(record("a", indexed: true))
        try store.replaceFaces(
            [
                FaceRecord(assetID: "a", x: 0.1, y: 0.1, width: 0.2, height: 0.2, captureQuality: 0.3),
                FaceRecord(assetID: "a", x: 0.5, y: 0.5, width: 0.2, height: 0.2, captureQuality: 0.9),
            ], forAsset: "a")

        let faces = try store.faces(forAsset: "a")
        XCTAssertEqual(faces.map(\.captureQuality), [0.9, 0.3])

        // Re-index replaces rather than accumulates.
        try store.replaceFaces(
            [FaceRecord(assetID: "a", x: 0, y: 0, width: 0.1, height: 0.1, captureQuality: 0.5)],
            forAsset: "a"
        )
        XCTAssertEqual(try store.faces(forAsset: "a").count, 1)
    }

    func testFacesByQualityAcrossAssets() throws {
        try store.upsert([record("a", indexed: true), record("b", indexed: true)])
        try store.replaceFaces(
            [FaceRecord(assetID: "a", x: 0, y: 0, width: 0.1, height: 0.1, captureQuality: 0.4)],
            forAsset: "a"
        )
        try store.replaceFaces(
            [FaceRecord(assetID: "b", x: 0, y: 0, width: 0.1, height: 0.1, captureQuality: 0.95)],
            forAsset: "b"
        )

        let top = try store.facesByQuality(limit: 1)
        XCTAssertEqual(top.first?.assetID, "b")
    }

    func testDeleteCascadesFaces() throws {
        try store.upsert(record("a", indexed: true))
        try store.replaceFaces(
            [FaceRecord(assetID: "a", x: 0, y: 0, width: 0.1, height: 0.1, captureQuality: 0.5)],
            forAsset: "a"
        )
        try store.deleteAssets(ids: ["a"])
        XCTAssertTrue(try store.faces(forAsset: "a").isEmpty)
        XCTAssertNil(try store.asset(id: "a"))
    }

    // MARK: - Sessions

    func testSessionCreateListResume() throws {
        let early = try store.createSession(
            name: "Beach", assetIDs: ["a", "b"],
            createdAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        let late = try store.createSession(
            name: "Wedding", assetIDs: ["c"],
            createdAt: Date(timeIntervalSince1970: 1_750_100_000)
        )

        XCTAssertEqual(try store.allSessions().map(\.name), ["Wedding", "Beach"])
        XCTAssertEqual(Set(try store.assetIDs(inSession: early.id)), ["a", "b"])

        // Reopening an old session moves it to the top of the resume list.
        try store.markSessionOpened(id: early.id, at: Date(timeIntervalSince1970: 1_750_200_000))
        XCTAssertEqual(try store.allSessions().map(\.name), ["Beach", "Wedding"])
        _ = late
    }

    func testSessionKindPersistsAndDefaultsToLibrary() throws {
        let library = try store.createSession(name: "Beach", assetIDs: ["a"])
        let camera = try store.createSession(name: "A7RV", assetIDs: ["camera:1-1-1"], kind: .camera)
        let byID = Dictionary(uniqueKeysWithValues: try store.allSessions().map { ($0.id, $0.kind) })
        XCTAssertEqual(byID[library.id], .library)
        XCTAssertEqual(byID[camera.id], .camera)
        XCTAssertEqual(try store.sessionSummaries().first { $0.id == camera.id }?.record.kind, .camera)
    }

    func testSessionStateIsIsolatedPerSession() throws {
        let s1 = try store.createSession(name: "One", assetIDs: ["a", "b"])
        let s2 = try store.createSession(name: "Two", assetIDs: ["a", "b"])

        // Same asset, different verdicts in different sessions.
        let log1 = try store.makeIntentLog(forSession: s1.id)
        log1.set(.reject, for: "a")
        let log2 = try store.makeIntentLog(forSession: s2.id)
        log2.set(.keep, for: "a")

        XCTAssertEqual(try store.makeIntentLog(forSession: s1.id).verdict(for: "a"), .reject)
        XCTAssertEqual(try store.makeIntentLog(forSession: s2.id).verdict(for: "a"), .keep)

        // Same assets, different burst slicing per session.
        try store.assignBurstGroups(["a": "a", "b": "a"], inSession: s1.id)
        try store.assignBurstGroups(["a": nil, "b": nil], inSession: s2.id)
        let summaries = try store.sessionSummaries()
        XCTAssertEqual(summaries.count, 2)
        XCTAssertEqual(summaries.map(\.assetCount), [2, 2])
    }

    func testIntentLogResumesAcrossRelaunch() throws {
        let session = try store.createSession(name: "Shoot", assetIDs: ["a", "b", "c"])

        // Sitting 1: cull a few frames.
        let log1 = try store.makeIntentLog(forSession: session.id)
        log1.set(.reject, for: "a")
        log1.set(.keep, for: "b")
        log1.set(.maybe, for: "c")
        log1.undo()  // c cleared

        // Sitting 2 (relaunch): same store, same session.
        let log2 = try store.makeIntentLog(forSession: session.id)
        XCTAssertEqual(log2.verdicts, ["a": .reject, "b": .keep])
        XCTAssertTrue(log2.canRedo)
        log2.redo()
        XCTAssertEqual(log2.verdict(for: "c"), .maybe)
    }

    func testBatchedIntentsUndoAsOneStepAfterRelaunch() throws {
        let session = try store.createSession(name: "Burst", assetIDs: ["a", "b", "c"])
        let log1 = try store.makeIntentLog(forSession: session.id)
        log1.set(.keep, for: "a")
        log1.set([("b", .reject), ("c", .reject)])

        let log2 = try store.makeIntentLog(forSession: session.id)
        log2.undo()
        XCTAssertEqual(log2.verdicts, ["a": .keep])
    }

    func testDeleteSessionRemovesMembershipAndJournalOnly() throws {
        try store.upsert(record("a", indexed: true))
        let session = try store.createSession(name: "Gone", assetIDs: ["a"])
        try store.makeIntentLog(forSession: session.id).set(.reject, for: "a")

        try store.deleteSession(id: session.id)
        XCTAssertTrue(try store.allSessions().isEmpty)
        XCTAssertTrue(try store.assetIDs(inSession: session.id).isEmpty)
        XCTAssertTrue(try store.loadIntentRecords(forSession: session.id).isEmpty)
        // The shared asset index survives.
        XCTAssertNotNil(try store.asset(id: "a"))
    }

    /// Shots that left the camera card drop their decisions; the rest of the
    /// session's journal — including other sessions' — is untouched.
    func testRemoveIntentsForAssetsInSession() throws {
        let card = try store.createSession(name: "Card", assetIDs: ["a", "b"], kind: .camera)
        let other = try store.createSession(name: "Other", assetIDs: ["a"])
        let cardLog = try store.makeIntentLog(forSession: card.id)
        cardLog.set(.keep, for: "a")
        cardLog.set(.reject, for: "b")
        try store.makeIntentLog(forSession: other.id).set(.keep, for: "a")

        try store.removeIntents(forAssets: ["a"], inSession: card.id)

        let replayed = try store.makeIntentLog(forSession: card.id)
        XCTAssertNil(replayed.verdict(for: "a"))
        XCTAssertEqual(replayed.verdict(for: "b"), .reject)
        XCTAssertEqual(try store.makeIntentLog(forSession: other.id).verdict(for: "a"), .keep)
    }

    func testRenameSession() throws {
        let session = try store.createSession(name: "Untitled", assetIDs: ["a"])
        try store.renameSession(id: session.id, name: "Tide pools")
        XCTAssertEqual(try store.allSessions().first?.name, "Tide pools")
    }

    func testAddAssetsToSessionIgnoresDuplicates() throws {
        let session = try store.createSession(name: "S", assetIDs: ["a", "b"])
        try store.addAssets(["b", "c", "d"], toSession: session.id)
        XCTAssertEqual(Set(try store.assetIDs(inSession: session.id)), ["a", "b", "c", "d"])

        // Existing membership (and its burst assignment) survives a re-add.
        try store.assignBurstGroups(["a": "a", "b": "a"], inSession: session.id)
        try store.addAssets(["a"], toSession: session.id)
        XCTAssertEqual(Set(try store.assetIDs(inSession: session.id)), ["a", "b", "c", "d"])
    }

    func testRemoveAssetsFromSession() throws {
        let session = try store.createSession(name: "S", assetIDs: ["a", "b", "c"])
        try store.removeAssets(["a", "c"], fromSession: session.id)
        XCTAssertEqual(try store.assetIDs(inSession: session.id), ["b"])
    }

    func testClearIntentLogAfterApply() throws {
        let session = try store.createSession(name: "S", assetIDs: ["a"])
        let log = try store.makeIntentLog(forSession: session.id)
        log.set(.reject, for: "a")
        try store.clearIntentLog(forSession: session.id)

        let fresh = try store.makeIntentLog(forSession: session.id)
        XCTAssertTrue(fresh.verdicts.isEmpty)
        XCTAssertFalse(fresh.canUndo)
    }

    func testFocusFrameSizeRoundTrip() throws {
        var input = record("a", indexed: true)
        input.focusImageWidth = 9504
        input.focusImageHeight = 6336
        input.focusX = 4870
        input.focusY = 2072
        input.focusFrameWidth = 297
        input.focusFrameHeight = 297
        try store.upsert(input)

        let focus = try XCTUnwrap(try store.asset(id: "a")?.focusLocation)
        XCTAssertEqual(focus.frameWidth, 297)
        XCTAssertNotNil(focus.normalizedFrame)
    }

    // MARK: - Migrations

    func testV1DatabaseUpgradesInPlaceKeepingRows() throws {
        // Simulate a device that ran the app before FocusFrameSize existed:
        // migrate only to v1, write a row, then reopen through IndexStore.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vampire-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("index.sqlite").path

        let v1Queue = try DatabaseQueue(path: path)
        try IndexStore.migrator.migrate(v1Queue, upTo: "v1")
        try v1Queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO asset_index
                        (assetID, pixelWidth, pixelHeight, isRAW, faceCount, indexedAt)
                    VALUES ('old-asset', 9504, 6336, 1, 0, ?)
                    """,
                arguments: [Date(timeIntervalSince1970: 1_750_000_000)]
            )
        }
        try v1Queue.close()

        let upgraded = try IndexStore(path: path)
        let fetched = try XCTUnwrap(try upgraded.asset(id: "old-asset"))
        XCTAssertNil(fetched.focusFrameWidth)  // new column, backfilled on re-index
        // Pre-signal rows survive but drop out of the resume set: the indexer
        // re-processes them to fill in the HUD signals.
        XCTAssertTrue(try upgraded.indexedAssetIDs().isEmpty)
        XCTAssertEqual(try upgraded.indexedAssetIDs(minimumVersion: 0), ["old-asset"])
    }

    func testFeaturePrintBytesRoundTripExactly() {
        let values: [Float] = [0, -0, .pi, -1e-30, 1e30, .greatestFiniteMagnitude]
        XCTAssertEqual(floats(from: data(from: values)), values)
    }

    func testScaleTo4000PhotosBatchFetchAndPruneExceedsSQLiteVariableLimit() throws {
        // 4,000 61MP photos: batch upsert, scoped fetch, and 2,500-reject
        // removal (well past SQLite's historical 999 bind-parameter cap) must
        // succeed quickly while keeping keepers and maybes intact.
        let ids = (0..<4000).map { String(format: "camera:DSC%05d.ARW@%lld", $0, 1_750_000_000_000 + Int64($0) * 100) }
        let records = ids.enumerated().map { idx, id in record(id, date: Double(idx) * 0.1, indexed: true) }
        try store.upsert(records)

        let session = try store.createSession(name: "4K Card", assetIDs: ids, kind: .camera)
        let fetched = try store.assets(ids: Array(ids.prefix(2500)))
        XCTAssertEqual(fetched.count, 2500)

        let log = try store.makeIntentLog(forSession: session.id)
        let rejects = Array(ids[0..<2500])
        let keeps = Array(ids[2500..<3500])
        let maybes = Array(ids[3500..<3700])
        for id in rejects { log.set(.reject, for: id) }
        for id in keeps { log.set(.keep, for: id) }
        for id in maybes { log.set(.maybe, for: id) }

        try store.removeIntents(forAssets: rejects, inSession: session.id)
        try store.removeAssets(rejects, fromSession: session.id)
        try store.deleteAssets(ids: rejects)

        let reloaded = try store.makeIntentLog(forSession: session.id)
        XCTAssertEqual(reloaded.counts[.keep], 1000)
        XCTAssertEqual(reloaded.counts[.maybe], 200)
        XCTAssertNil(reloaded.counts[.reject])
        XCTAssertEqual(try store.assetIDs(inSession: session.id).count, 1500)
    }
}

/// Pure signal math (exposure histogram, blink counting, IoU) — the numbers
/// the UI reads from the index. Synthetic inputs; no Vision anywhere.
final class SignalAnalysisTests: XCTestCase {
    func testClosedEyesCountsOnlyBelowThreshold() {
        let faces = [
            FaceRecord(assetID: "a", x: 0, y: 0, width: 0.1, height: 0.1, captureQuality: nil, eyesOpen: 0.1),
            FaceRecord(assetID: "a", x: 0.2, y: 0, width: 0.1, height: 0.1, captureQuality: nil, eyesOpen: 0.2),
            FaceRecord(assetID: "a", x: 0.4, y: 0, width: 0.1, height: 0.1, captureQuality: nil, eyesOpen: 0.5),
            // nil openness counts as open
            FaceRecord(assetID: "a", x: 0.6, y: 0, width: 0.1, height: 0.1, captureQuality: nil, eyesOpen: nil),
        ]
        XCTAssertEqual(SignalAnalysis.closedEyes(faces: faces), 1)
    }

    func testOverlapRatioIdenticalAndDisjoint() {
        let r = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        XCTAssertEqual(SignalAnalysis.overlapRatio(r, r), 1, accuracy: 0.001)
        let disjoint = CGRect(x: 0.6, y: 0.6, width: 0.1, height: 0.1)
        XCTAssertEqual(SignalAnalysis.overlapRatio(r, disjoint), 0)
    }

    func testOverlapRatioPartial() {
        let a = CGRect(x: 0, y: 0, width: 0.5, height: 0.5)
        let b = CGRect(x: 0.25, y: 0, width: 0.5, height: 0.5)
        // intersection 0.25*0.5=0.125; union 0.25+0.25-0.125=0.375
        XCTAssertEqual(SignalAnalysis.overlapRatio(a, b), 0.125 / 0.375, accuracy: 0.001)
    }

    func testClosedEyesBoundaryAtThreshold() {
        func face(_ eyesOpen: Double?) -> FaceRecord {
            FaceRecord(
                assetID: "a", x: 0, y: 0, width: 0.1, height: 0.1,
                captureQuality: nil, eyesOpen: eyesOpen
            )
        }
        // `<` means open: exactly at the threshold does NOT count as closed.
        XCTAssertEqual(
            SignalAnalysis.closedEyes(faces: [face(SignalAnalysis.blinkThreshold)]), 0)
        XCTAssertEqual(
            SignalAnalysis.closedEyes(
                faces: [face(SignalAnalysis.blinkThreshold - 0.001)]), 1)
        XCTAssertEqual(
            SignalAnalysis.closedEyes(
                faces: [face(SignalAnalysis.blinkThreshold + 0.001)]), 0)
        // Mixed: only the strictly-below face counts.
        XCTAssertEqual(
            SignalAnalysis.closedEyes(
                faces: [
                    face(SignalAnalysis.blinkThreshold - 0.01),
                    face(SignalAnalysis.blinkThreshold),
                    face(SignalAnalysis.blinkThreshold + 0.01),
                ]), 1)
    }

    func testOverlapRatioDegenerateRects() {
        let r = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        XCTAssertEqual(
            SignalAnalysis.overlapRatio(r, CGRect(x: 0.1, y: 0.2, width: 0, height: 0.4)), 0)
        XCTAssertEqual(
            SignalAnalysis.overlapRatio(r, CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0)), 0)
        XCTAssertEqual(SignalAnalysis.overlapRatio(r, .null), 0)
        XCTAssertEqual(SignalAnalysis.overlapRatio(.null, .null), 0)
        XCTAssertEqual(SignalAnalysis.overlapRatio(.zero, .zero), 0)
        // Negative dimensions must not produce NaN or a negative ratio.
        XCTAssertEqual(
            SignalAnalysis.overlapRatio(
                r, CGRect(x: 0.1, y: 0.2, width: -0.3, height: 0.4)), 0)
        XCTAssertEqual(
            SignalAnalysis.overlapRatio(
                r, CGRect(x: 0.1, y: 0.2, width: 0.3, height: -0.4)), 0)
    }

    /// Pure CoreGraphics: synthetic solid images must land in the right buckets.
    func testExposureStatsBlackAndWhite() throws {
        let black = solidImage(r: 0, g: 0, b: 0)
        let blackStats = try XCTUnwrap(SignalAnalysis.exposureStats(of: black))
        XCTAssertGreaterThan(blackStats.crushed, 0.9)
        XCTAssertLessThan(blackStats.clipped, 0.1)

        let white = solidImage(r: 255, g: 255, b: 255)
        let whiteStats = try XCTUnwrap(SignalAnalysis.exposureStats(of: white))
        XCTAssertGreaterThan(whiteStats.clipped, 0.9)
        XCTAssertLessThan(whiteStats.crushed, 0.1)
        XCTAssertGreaterThan(whiteStats.mean, 0.9)
    }

    func testExposureStatsMidGrey() throws {
        let grey = solidImage(r: 128, g: 128, b: 128)
        let stats = try XCTUnwrap(SignalAnalysis.exposureStats(of: grey))
        XCTAssertLessThan(stats.clipped, 0.1)
        XCTAssertLessThan(stats.crushed, 0.1)
        // sRGB round-trips shift flat 128 up a little (~0.57), so allow room.
        XCTAssertEqual(stats.mean, 0.5, accuracy: 0.1)
    }

    func testExposureStatsHalfBlackHalfWhite() throws {
        let split = halfBlackHalfWhiteImage()
        let stats = try XCTUnwrap(SignalAnalysis.exposureStats(of: split))
        XCTAssertGreaterThan(stats.clipped, 0.3)
        XCTAssertGreaterThan(stats.crushed, 0.3)
        XCTAssertEqual(stats.mean, 0.5, accuracy: 0.1)
    }

    func testEyeOpennessIsRotationInvariantForTiltedHead() {
        // Repro: axis-aligned bbox height/width reported a completely closed
        // eye tilted by 25° as wide open (tan 25° ≈ 0.46 > 0.30).
        func rotate(_ pts: [CGPoint], degrees: Double) -> [CGPoint] {
            let rad = degrees * .pi / 180
            let c = cos(rad)
            let s = sin(rad)
            return pts.map { p in
                let dx = p.x - 0.5
                let dy = p.y - 0.5
                return CGPoint(x: 0.5 + dx * c - dy * s, y: 0.5 + dx * s + dy * c)
            }
        }
        // 6-point eye contour: left corner, 2 upper lid, right corner, 2 lower lid.
        let closedHorizontal: [CGPoint] = [
            CGPoint(x: 0.2, y: 0.50),
            CGPoint(x: 0.4, y: 0.515),
            CGPoint(x: 0.6, y: 0.515),
            CGPoint(x: 0.8, y: 0.50),
            CGPoint(x: 0.6, y: 0.485),
            CGPoint(x: 0.4, y: 0.485),
        ]
        let openHorizontal: [CGPoint] = [
            CGPoint(x: 0.2, y: 0.50),
            CGPoint(x: 0.4, y: 0.60),
            CGPoint(x: 0.6, y: 0.60),
            CGPoint(x: 0.8, y: 0.50),
            CGPoint(x: 0.6, y: 0.40),
            CGPoint(x: 0.4, y: 0.40),
        ]
        let closedTilted = rotate(closedHorizontal, degrees: 28)
        let openTilted = rotate(openHorizontal, degrees: 28)

        let closedScore = try! XCTUnwrap(SignalAnalysis.eyeOpenness(of: closedTilted))
        let openScore = try! XCTUnwrap(SignalAnalysis.eyeOpenness(of: openTilted))
        XCTAssertLessThan(closedScore, SignalAnalysis.blinkThreshold)
        XCTAssertGreaterThan(openScore, 0.5)
    }

    func testBestMemberRankingPrefersIndexedGroupPortraitOverUnindexedOrFaceless() {
        // Repro: (closedEyesCount ?? 0) == 0 gave unindexed stubs and 0-face
        // shots a higher leading tuple element than a 4-person group portrait
        // where 1 background face blinked.
        var groupWithOneBlink = AssetIndexRecord(
            assetID: "group", creationDate: nil, pixelWidth: 9504, pixelHeight: 6336,
            isRAW: true, indexedAt: Date(), bestFaceQuality: 0.88, faceCount: 4)
        groupWithOneBlink.closedEyesCount = 1
        groupWithOneBlink.aestheticScore = 0.7

        let unindexedStub = AssetIndexRecord(
            assetID: "stub", creationDate: nil, pixelWidth: 9504, pixelHeight: 6336,
            isRAW: true, indexedAt: nil)

        var missedFaces = AssetIndexRecord(
            assetID: "floor", creationDate: nil, pixelWidth: 9504, pixelHeight: 6336,
            isRAW: true, indexedAt: Date(), faceCount: 0)
        missedFaces.closedEyesCount = 0
        missedFaces.aestheticScore = 0.1

        let index = ["group": groupWithOneBlink, "stub": unindexedStub, "floor": missedFaces]
        XCTAssertEqual(SignalAnalysis.bestBurstMemberID(among: ["stub", "group"], index: index), "group")
        XCTAssertEqual(SignalAnalysis.bestBurstMemberID(among: ["floor", "group"], index: index), "group")
    }

    private func solidImage(r: UInt8, g: UInt8, b: UInt8) -> CGImage {
        let side = 32
        guard
            let context = CGContext(
                data: nil, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { fatalError("context") }
        context.setFillColor(
            CGColor(
                red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, alpha: 1
            ))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return context.makeImage()!
    }

    private func halfBlackHalfWhiteImage() -> CGImage {
        let side = 32
        guard
            let context = CGContext(
                data: nil, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { fatalError("context") }
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side / 2, height: side))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: side / 2, y: 0, width: side - side / 2, height: side))
        return context.makeImage()!
    }
}
