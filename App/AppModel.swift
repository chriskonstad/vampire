import BurstClustering
import CullIntent
import PTP
import Photos
import SonyMakerNotes
import SwiftUI
import VampireIndex
import os.log

let log = Logger(subsystem: "app.vampire", category: "app")

/// Root state. The app is organized around culling sessions: a user-selected
/// subset of the library — or a camera card over Wi-Fi — with its own intent
/// journal and burst groups. Both kinds cull through the same UI; only where
/// pixels come from (`imageProvider`) and what Apply does differ.
/// Indexing only ever runs over the *open* session's assets — never the whole
/// library. The per-asset index is shared across sessions so nothing is
/// extracted twice. UI-facing mutations happen on the main actor; indexing
/// streams in behind (hard constraint 7).
@MainActor
@Observable
final class AppModel {
    private(set) var authorizationStatus: PHAuthorizationStatus

    // MARK: Session list (home screen)
    private(set) var sessionSummaries: [SessionSummary] = []

    // MARK: Open session state
    private(set) var currentSession: CullSessionRecord?
    /// Session photos (membership; capture-time order). Navigate with
    /// `order` / `orderedItems`, never with this.
    private(set) var items: [CullItem] = []
    private(set) var burstGroups: [BurstGroup] = []
    /// The one ordering everything navigates by: stacks (a photo or a
    /// burst) for the pager, frames within bursts, and the flat sequence
    /// the grid shows and the pager preloads. Rebuilt from items, bursts,
    /// signals and `orderSettings`.
    private(set) var order: CullOrder = .empty
    /// `order.flat` as items (the grid's data).
    private(set) var orderedItems: [CullItem] = []
    /// Bumped only when `order` actually changes — lets GridView skip O(N)
    /// array equality checks on every progress/badge tick in 4k-photo shoots.
    private(set) var orderRevision = 0
    /// Bumped (coalesced) as index records stream in so visible grid cells
    /// update HUD badges without re-diffing the whole collection.
    private(set) var indexRevision = 0
    @ObservationIgnored private var itemByID: [String: CullItem] = [:]
    @ObservationIgnored private var burstIDByAssetID: [String: String] = [:]
    @ObservationIgnored private var currentBestByBurstID: [String: String] = [:]
    /// Time direction + best-first, remembered across launches.
    var orderSettings: OrderSettings = AppModel.savedOrderSettings {
        didSet {
            guard orderSettings != oldValue else { return }
            if let data = try? JSONEncoder().encode(orderSettings) {
                UserDefaults.standard.set(data, forKey: "order.settings")
            }
            rebuildOrder(pinning: false)  // an explicit re-sort reorders everything
        }
    }

    /// Optional culling filter: hide kept/rejected photos so only undecided
    /// photos remain in the grid and pager.
    var showUnratedOnly = false {
        didSet {
            guard showUnratedOnly != oldValue else { return }
            if currentSession != nil {
                rebuildOrder(pinning: false, force: true)
            }
        }
    }

    /// Photos in the open session without a keep/reject decision.
    var unratedCount: Int {
        let decided = verdictCounts[.keep, default: 0] + verdictCounts[.reject, default: 0]
        return max(0, items.count - decided)
    }

    func isUnratedID(_ id: String) -> Bool {
        let verdict = intentLog.verdict(for: id)
        return verdict != .keep && verdict != .reject
    }

    private static var savedOrderSettings: OrderSettings {
        UserDefaults.standard.data(forKey: "order.settings")
            .flatMap { try? JSONDecoder().decode(OrderSettings.self, from: $0) } ?? OrderSettings()
    }

    func item(withID id: String) -> CullItem? { itemByID[id] }
    /// Bumped when images become available that weren't before (camera
    /// frames landing in the cache) so grid/pager re-request them.
    private(set) var imageRevision = 0

    var isCameraSession: Bool { currentSession?.kind == .camera }
    /// assetID → indexed record, streamed in by the indexer.
    private(set) var index: [String: AssetIndexRecord] = [:]
    private(set) var indexingProgress: (done: Int, total: Int) = (0, 0)
    private(set) var intentLog = IntentLog()

    let store: IndexStore?
    let imageManager = PHCachingImageManager()
    @ObservationIgnored private(set) lazy var libraryImages = LibraryImageProvider(imageManager: imageManager)
    @ObservationIgnored private(set) lazy var cameraImages = CameraImageProvider(camera: camera)
    /// Pixels for the open session.
    var imageProvider: CullImageProvider { isCameraSession ? cameraImages : libraryImages }
    let camera = CameraSessionModel.shared
    private var indexer: Indexer?
    private var reclusterTask: Task<Void, Never>?
    private var burstPersistTask: Task<Void, Never>?
    @ObservationIgnored private var pendingIndexBatch: [String: AssetIndexRecord] = [:]
    @ObservationIgnored private var pendingProgress: (done: Int, total: Int)?
    private var indexFlushTask: Task<Void, Never>?

    /// IntentLog is a plain class — SwiftUI can't observe it. Every mutation
    /// goes through refreshVerdictState(), which mirrors the queryable bits
    /// into these observable properties. Views must read these, never the
    /// log directly, or they won't update.
    private(set) var verdictRevision = 0
    private(set) var verdictCounts: [Verdict: Int] = [:]
    private(set) var canUndo = false
    private(set) var canRedo = false

    private func refreshVerdictState() {
        verdictCounts = intentLog.counts
        canUndo = intentLog.canUndo
        canRedo = intentLog.canRedo
        verdictRevision += 1
    }

    init() {
        authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)

        // Store lives in Application Support; losing it only means re-indexing.
        let storeURL = URL.applicationSupportDirectory.appending(path: "vampire-index.sqlite")
        try? FileManager.default.createDirectory(
            at: .applicationSupportDirectory, withIntermediateDirectories: true
        )
        do {
            store = try IndexStore(path: storeURL.path)
        } catch {
            log.error("index store unavailable, sessions cannot persist: \(error)")
            store = nil
        }
        refreshSessionList()
        wireCamera()
    }

    func requestAuthorization() async {
        authorizationStatus = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    // MARK: - Session lifecycle

    func refreshSessionList() {
        sessionSummaries = (try? store?.sessionSummaries()) ?? []
    }

    /// Creates a session from picker-selected asset IDs and opens it.
    func createSession(name: String, assetIDs: [String]) {
        guard let store, !assetIDs.isEmpty else { return }
        do {
            let session = try store.createSession(name: name, assetIDs: assetIDs)
            refreshSessionList()
            openSession(session)
        } catch {
            log.error("failed to create session: \(error)")
        }
    }

    func openSession(_ session: CullSessionRecord) {
        guard let store else { return }
        closeSession()

        currentSession = session
        try? store.markSessionOpened(id: session.id)
        let memberIDs = (try? store.assetIDs(inSession: session.id)) ?? []
        let known = (try? store.assets(ids: memberIDs)) ?? []
        let knownByID = Dictionary(known.map { ($0.assetID, $0) }, uniquingKeysWith: { a, _ in a })

        var liveIDs: Set<String>
        switch session.kind {
        case .library:
            let result = PHAsset.fetchAssets(withLocalIdentifiers: memberIDs, options: nil)
            var fetched: [CullItem] = []
            fetched.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in fetched.append(CullItem(asset: asset)) }
            items = fetched
            // Assets that vanished from the library since last time (deleted
            // elsewhere) drop out of the session AND its intent journal so
            // counts and undo never retain ghost decisions.
            liveIDs = Set(fetched.map(\.id))
            let goneIDs = memberIDs.filter { !liveIDs.contains($0) }
            if !goneIDs.isEmpty {
                try? store.removeAssets(goneIDs, fromSession: session.id)
                try? store.removeIntents(forAssets: goneIDs, inSession: session.id)
            }
        case .camera:
            // Shots live on the card; the index rows (written when each was
            // first cached) carry their capture times. Pixels come back as
            // the camera reconnects.
            items = memberIDs.map { CullItem(cameraID: $0, creationDate: knownByID[$0]?.creationDate) }
            liveIDs = Set(memberIDs)
        }
        // Newest first.
        items.sort { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        rebuildItemLookup()

        intentLog = (try? store.makeIntentLog(forSession: session.id)) ?? IntentLog()
        refreshVerdictState()

        index = knownByID.filter { liveIDs.contains($0.key) }
        indexRevision += 1
        recluster(forceOrderRebuild: true)
        switch session.kind {
        case .library: startIndexing()
        case .camera: cameraSessionOpened()
        }
    }

    /// Stops all session work. Indexing never runs while no session is open.
    func closeSession() {
        camera.autoConnects = false
        indexer?.cancel()
        indexer = nil
        reclusterTask?.cancel()
        reclusterTask = nil
        burstPersistTask?.cancel()
        burstPersistTask = nil
        indexFlushTask?.cancel()
        indexFlushTask = nil
        pendingIndexBatch.removeAll()
        pendingProgress = nil
        currentSession = nil
        showUnratedOnly = false
        items = []
        index = [:]
        burstGroups = []
        order = .empty
        orderedItems = []
        orderRevision += 1
        indexRevision += 1
        itemByID = [:]
        burstIDByAssetID = [:]
        currentBestByBurstID = [:]
        intentLog = IntentLog()
        refreshVerdictState()
        indexingProgress = (0, 0)
        imageManager.stopCachingImagesForAllAssets()
        cameraImages.stopCachingAll()
        refreshSessionList()
    }

    func deleteSession(_ summary: SessionSummary) {
        try? store?.deleteSession(id: summary.id)
        refreshSessionList()
    }

    func renameSession(id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try? store?.renameSession(id: id, name: trimmed)
        if currentSession?.id == id {
            currentSession?.name = trimmed
        }
        refreshSessionList()
    }

    /// Adds picker-selected assets to the open session and reloads it in
    /// place (indexing restarts; already-indexed assets are skipped).
    func addAssetsToCurrentSession(_ assetIDs: [String]) {
        guard let store, let session = currentSession, !assetIDs.isEmpty else { return }
        try? store.addAssets(assetIDs, toSession: session.id)
        openSession(session)
    }

    // MARK: - Indexing (open session only)

    private func startIndexing() {
        guard let store, currentSession != nil else { return }
        let indexer = Indexer(store: store, imageManager: imageManager)
        self.indexer = indexer
        let toIndex = items.compactMap(\.asset)

        Task { [weak self] in
            await indexer.run(assets: toIndex) { [weak self] update in
                Task { @MainActor [weak self] in
                    self?.apply(update)
                }
            }
        }
    }

    private func apply(_ update: IndexUpdate) {
        switch update {
        case .progress(let done, let total):
            pendingProgress = (done, total)
            if done >= total || done == 0 {
                flushIndexUpdates()
            } else {
                scheduleIndexFlush()
            }
        case .indexed(let record, _):
            pendingIndexBatch[record.assetID] = record
            scheduleIndexFlush()
        }
    }

    /// Coalesces streaming index updates (~8Hz) so a 4,000-photo pass never
    /// fires 8,000 back-to-back @Observable dictionary invalidations on main.
    private func scheduleIndexFlush() {
        guard indexFlushTask == nil else { return }
        indexFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled else { return }
            self.indexFlushTask = nil
            self.flushIndexUpdates()
        }
    }

    private func flushIndexUpdates() {
        indexFlushTask?.cancel()
        indexFlushTask = nil
        if let progress = pendingProgress {
            pendingProgress = nil
            if indexingProgress != progress { indexingProgress = progress }
        }
        if !pendingIndexBatch.isEmpty {
            var touchedBurst = false
            for (id, record) in pendingIndexBatch {
                index[id] = record
                if burstIDByAssetID[id] != nil { touchedBurst = true }
            }
            pendingIndexBatch.removeAll(keepingCapacity: true)
            indexRevision += 1
            if touchedBurst, orderSettings.bestFirst {
                scheduleBestRefresh()
            }
        }
    }

    // MARK: - Clustering (per session)

    /// Re-evaluates burst leaders when new Vision/AF scores arrive for burst
    /// members; skips rebuilding the 4,000-photo `CullOrder` if leaders match.
    private func scheduleBestRefresh() {
        guard reclusterTask == nil else { return }
        reclusterTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            self.reclusterTask = nil
            self.refreshBurstLeadersIfNeeded()
        }
    }

    private func refreshBurstLeadersIfNeeded() {
        guard currentSession != nil, orderSettings.bestFirst else { return }
        var nextBest: [String: String] = [:]
        for burst in burstGroups where burst.count > 1 {
            if let bestID = bestMemberID(among: burst.assetIDs) {
                nextBest[burst.id] = bestID
            }
        }
        guard nextBest != currentBestByBurstID else { return }
        rebuildOrder(pinning: true)
    }

    private func rebuildItemLookup() {
        itemByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private func recluster(forceOrderRebuild: Bool = false) {
        guard let session = currentSession else { return }
        let clusterables = items.compactMap { item -> ClusterableAsset? in
            guard let date = item.creationDate else { return nil }
            return ClusterableAsset(
                id: item.id,
                creationDate: date,
                featurePrint: index[item.id]?.featurePrint
            )
        }
        // A burst is a CHAIN: consecutive frames under 1s apart, however long
        // the chain runs (a 10fps drive held for 8s is one burst). Purely
        // temporal for the pager stacks — visual split/merge would stack
        // photos that aren't bursts (similar shots 30s apart) or break real
        // drives on a scene change, both surprising as navigation.
        let newGroups = BurstClusterer.cluster(
            clusterables,
            parameters: ClusteringParameters(
                timeGapThreshold: 1.0,
                splitDistance: .infinity,
                mergeDistance: 0,
                mergeMaxTimeGap: 0
            )
        )
        let groupsChanged = newGroups != burstGroups
        if groupsChanged {
            burstGroups = newGroups
            var mapping: [String: String] = [:]
            for group in newGroups where group.count > 1 {
                for id in group.assetIDs { mapping[id] = group.id }
            }
            burstIDByAssetID = mapping
        }
        rebuildOrder(force: forceOrderRebuild)

        if groupsChanged, let store {
            var assignments: [String: String?] = [:]
            assignments.reserveCapacity(items.count)
            for group in newGroups {
                let assigned: String? = group.count > 1 ? group.id : nil
                for id in group.assetIDs { assignments[id] = assigned }
            }
            let sessionID = session.id
            let previous = burstPersistTask
            burstPersistTask = Task.detached(priority: .utility) {
                _ = await previous?.value
                guard !Task.isCancelled else { return }
                try? store.assignBurstGroups(assignments, inSession: sessionID)
            }
        }
    }

    /// Rebuilds the session's order. `pinning` keeps the frame order of
    /// the burst on screen in the pager (re-ranking it as signals stream in
    /// moved frames under the user mid-scroll); an explicit re-sort doesn't.
    private func rebuildOrder(pinning: Bool = true, force: Bool = false) {
        if itemByID.count != items.count { rebuildItemLookup() }
        let bursts = burstGroups.filter { $0.count > 1 }
        var best: [String: String] = [:]
        for burst in bursts { best[burst.id] = bestMemberID(among: burst.assetIDs) }
        currentBestByBurstID = best
        let pinned = pinning ? pagerAnchorID.flatMap { order.stack(containing: $0) } : nil
        let visiblePhotos: [(id: String, date: Date?)] =
            showUnratedOnly
            ? items.compactMap { isUnratedID($0.id) ? ($0.id, $0.creationDate) : nil }
            : items.map { ($0.id, $0.creationDate) }
        let newOrder = CullOrder(
            photos: visiblePhotos,
            bursts: bursts.map { ($0.id, $0.assetIDs) },
            settings: orderSettings, best: best, pinned: pinned)
        if force || newOrder != order {
            order = newOrder
            orderedItems = newOrder.flat.compactMap { itemByID[$0] }
            orderRevision += 1
            if isCameraSession { camera.setDisplayOrder(newOrder.flat) }
        }
    }

    /// The photo the pager is showing (nil when closed); its burst keeps
    /// its order across re-clustering.
    @ObservationIgnored var pagerAnchorID: String?

    /// Where the grid should land when the pager closes: the photo you were
    /// last on, scrolled into view and ringed. `token` makes each return an
    /// event, even to the same photo.
    struct GridReturn: Equatable {
        let photoID: String
        let token = UUID()
    }
    private(set) var gridReturn: GridReturn?

    func returnToGrid(at photoID: String) { gridReturn = GridReturn(photoID: photoID) }

    /// The burst frame we'd bet on — delegated to pure `SignalAnalysis` so
    /// unindexed stubs and missed-face shots never outrank group portraits.
    func bestMemberID(among ids: [String]) -> String? {
        SignalAnalysis.bestBurstMemberID(among: ids, index: index)
    }

    // MARK: - Culling

    func setVerdict(_ verdict: Verdict?, for item: CullItem) {
        intentLog.set(verdict, for: item.id)
        refreshVerdictState()
        if showUnratedOnly { rebuildOrder(pinning: true) }
    }

    /// Several decisions as one undo step (a whole burst at once).
    func setVerdicts(_ changes: [(item: CullItem, verdict: Verdict?)]) {
        intentLog.set(changes.map { (assetID: $0.item.id, verdict: $0.verdict) })
        refreshVerdictState()
        if showUnratedOnly { rebuildOrder(pinning: true) }
    }

    func verdict(for item: CullItem) -> Verdict? {
        intentLog.verdict(for: item.id)
    }

    /// Returns the affected assetID so the rating UI can bring its card back.
    @discardableResult
    func undo() -> String? {
        let assetID = intentLog.undo()
        refreshVerdictState()
        if showUnratedOnly { rebuildOrder(pinning: true) }
        return assetID
    }

    @discardableResult
    func redo() -> String? {
        let assetID = intentLog.redo()
        refreshVerdictState()
        if showUnratedOnly { rebuildOrder(pinning: true) }
        return assetID
    }

    /// What an Apply did — drives the results screen.
    struct ApplyResult: Identifiable, Sendable {
        let id = UUID()
        let sessionName: String
        let keepCount: Int
        let rejectCount: Int
        /// Bytes of the kept / deleted originals; nil when sizes were
        /// unavailable. Deleted bytes free up after Recently Deleted expires.
        let keepBytes: Int64?
        let rejectBytes: Int64?
    }

    /// Commits the open session: one batched change, one system dialog.
    func apply(dryRun: Bool = false) async throws -> ApplyResult {
        // Camera sessions never delete: their Apply is importKeepers().
        guard let session = currentSession else {
            throw ApplyEngine.ApplyError.nothingToApply
        }
        let rejects = Array(intentLog.assetIDs(with: .reject))
        let keeps = Array(intentLog.assetIDs(with: .keep))
        // The plan is the pure, testable safety check: a camera session can
        // never mutate, and an empty or already-clean plan refuses.
        let plan = try ApplyPlan(
            rejects: rejects, keeps: keeps,
            isLibrarySession: session.kind == .library, dryRun: dryRun
        )
        // Sizes must be read BEFORE the deletion (off-main: 4k PHAssetResource
        // queries are IPC-heavy and would freeze the UI on @MainActor).
        let planRejects = plan.rejects
        let planKeeps = plan.keeps
        let (rejectBytes, keepBytes) = await Task.detached(priority: .userInitiated) {
            (
                Self.totalResourceBytes(forAssetIDs: planRejects),
                Self.totalResourceBytes(forAssetIDs: planKeeps)
            )
        }.value

        let summary = try await ApplyEngine().apply(plan: plan)
        if plan.mutatesLibrary {
            // Only the deleted rejects leave the session and journal — keeps
            // and maybes are not stored in Photos, so wiping the whole
            // journal would erase the user's remaining decisions.
            try? store?.removeIntents(forAssets: plan.rejects, inSession: session.id)
            try? store?.removeAssets(plan.rejects, fromSession: session.id)
            try? store?.deleteAssets(ids: plan.rejects)
            openSession(session)
        }
        return ApplyResult(
            sessionName: session.name,
            keepCount: summary.keepCount,
            rejectCount: summary.rejectCount,
            keepBytes: keepBytes,
            rejectBytes: rejectBytes
        )
    }

    /// Sum of original-resource sizes. PHAssetResource has no public size
    /// accessor; the well-known "fileSize" key works — degrade to nil if not.
    nonisolated private static func totalResourceBytes(forAssetIDs ids: [String]) -> Int64? {
        guard !ids.isEmpty else { return 0 }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var total: Int64 = 0
        var anyFound = false
        result.enumerateObjects { asset, _, _ in
            for resource in PHAssetResource.assetResources(for: asset) {
                if let size = resource.value(forKey: "fileSize") as? Int64 {
                    total += size
                    anyFound = true
                }
            }
        }
        return anyFound ? total : nil
    }

    // MARK: - Camera sessions

    /// Opens the camera session (one camera, one session) and connects.
    /// It persists across reconnects and days: each connect adds new shots
    /// and keeps every decision, so a multi-day trip can be culled a night
    /// at a time while the card stays the backup. Shots deleted from the
    /// card drop out of the app (see `cameraListed`).
    func openCameraSession() {
        guard let store else { return }
        let existing = (try? store.allSessions())?.first { $0.kind == .camera }
        let session = existing ?? (try? store.createSession(name: "Camera card", assetIDs: [], kind: .camera))
        guard let session else { return }
        refreshSessionList()
        openSession(session)
    }

    private func cameraSessionOpened() {
        camera.autoConnects = true
        camera.setDisplayOrder(order.flat)
        if camera.isConnected {
            cameraListed(camera.photos)  // already connected: adopt the card now
        } else if camera.phase != .connecting {
            // Quietly: opening the session to cull offline (camera off)
            // mustn't pop the camera Wi-Fi picker — that's for Connect taps.
            camera.findAndConnect(interactive: false)
        }
    }

    /// Imports the session's keepers (full RAWs) into Photos. Additive only.
    func importKeepers() {
        guard isCameraSession else { return }
        camera.importKeepers()
    }

    private func wireCamera() {
        camera.indexStore = store
        camera.onPhotosListed = { [weak self] photos in self?.cameraListed(photos) }
        camera.onFrameCached = { [weak self] photo, record, faces in
            self?.cameraFrameCached(photo, record: record, faces: faces)
        }
        camera.onImagesChanged = { [weak self] in self?.imageRevision += 1 }
        camera.needsAnalysis = { [weak self] id in
            (self?.index[id]?.indexVersion ?? 0) < IndexStore.currentIndexVersion
        }
        camera.keeperIDs = { [weak self] in
            guard let self, self.isCameraSession else { return [] }
            return self.intentLog.assetIDs(with: .keep)
        }
    }

    /// Card listing arrived — the card is the truth. New shots join the
    /// session with a stub index row (capture time, size) so they sort and
    /// cluster at once. Shots no longer on the card leave the app entirely:
    /// membership, decisions, index row, faces, imported marker — state
    /// shouldn't pile up forever. Exception: a card that reads completely
    /// empty prunes nothing (a busy/removed/misread card looks the same);
    /// a reformatted card with new shots on it does clear the old ones.
    private func cameraListed(_ photos: [CameraPhoto]) {
        guard let store, let session = currentSession, session.kind == .camera else { return }
        let onCard = Set(photos.map(\.indexID))
        let known = Set(items.map(\.id))

        let gone = known.subtracting(onCard)
        if !gone.isEmpty {
            if onCard.isEmpty {
                camera.record("card reads empty — keeping \(gone.count) photos until it shows shots again")
            } else {
                let ids = Array(gone)
                try? store.removeAssets(ids, fromSession: session.id)
                try? store.removeIntents(forAssets: ids, inSession: session.id)
                try? store.deleteAssets(ids: ids)
                camera.forgetShots(ids)
                for id in ids { index[id] = nil }
                items.removeAll { gone.contains($0.id) }
                intentLog = (try? store.makeIntentLog(forSession: session.id)) ?? IntentLog()
                refreshVerdictState()
                camera.record("dropped \(ids.count) photos no longer on the card")
            }
        }

        let fresh = photos.filter { !known.contains($0.indexID) }
        if !fresh.isEmpty {
            try? store.addAssets(fresh.map(\.indexID), toSession: session.id)
            var stubs: [AssetIndexRecord] = []
            stubs.reserveCapacity(fresh.count)
            for photo in fresh where index[photo.indexID] == nil {
                let stub = AssetIndexRecord(
                    assetID: photo.indexID, creationDate: photo.capturedAt,
                    pixelWidth: photo.pixelWidth, pixelHeight: photo.pixelHeight,
                    isRAW: photo.isRAW)
                stubs.append(stub)
                index[photo.indexID] = stub
            }
            if !stubs.isEmpty {
                try? store.upsert(stubs)  // single SQLite transaction for 4k-shot cards
            }
            items += fresh.map { CullItem(cameraID: $0.indexID, creationDate: $0.capturedAt) }
            items.sort { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        }
        guard !fresh.isEmpty || !gone.isEmpty else { return }
        rebuildItemLookup()
        recluster(forceOrderRebuild: true)
        refreshSessionList()
    }

    private func cameraFrameCached(_ photo: CameraPhoto, record: AssetIndexRecord?, faces: [FaceRecord]) {
        if isCameraSession {
            pendingProgress = (camera.cachedCount, camera.photos.count)
            if camera.cachedCount >= camera.photos.count {
                flushIndexUpdates()
            } else {
                scheduleIndexFlush()
            }
        }
        guard let record else { return }
        guard isCameraSession else { return }
        pendingIndexBatch[record.assetID] = record
        scheduleIndexFlush()
    }
}
