import Network
import PTP
import SonyMakerNotes
import SwiftUI
import UIKit
import VampireIndex

/// Camera side of a wireless culling session: PTP/IP link, card listing,
/// pipelined thumbnail + preview prefetch, and keeper RAW imports. Process
/// singleton feeding the shared `AppModel` culling UI.
@MainActor
@Observable
final class CameraSessionModel {
    static let shared = CameraSessionModel()

    enum Phase: Equatable {
        case disconnected
        case connecting
        case connected(cameraName: String)
        case failed(String)
    }

    private(set) var phase: Phase = .disconnected
    private(set) var photos: [CameraPhoto] = []
    private var photosByIndexID: [String: CameraPhoto] = [:]
    @ObservationIgnored private let thumbnailMemoryCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 400
        return c
    }()
    @ObservationIgnored private var previews: [String: URL] = [:]
    private(set) var cachedCount = 0
    private(set) var importProgress: (done: Int, total: Int)?
    private(set) var importFileFraction: Double = 0
    private(set) var importWaitingForCamera = false
    private(set) var lastImportSummary: String?
    private(set) var isReconnecting = false
    private(set) var imported: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "camera.imported") ?? []) {
        didSet { UserDefaults.standard.set(Array(imported), forKey: "camera.imported") }
    }

    var isConnected: Bool { if case .connected = phase { true } else { false } }

    // MARK: Hooks into the shared culling session (set by AppModel)

    @ObservationIgnored var indexStore: IndexStore?
    @ObservationIgnored var onPhotosListed: (([CameraPhoto]) -> Void)?
    @ObservationIgnored var onFrameCached: ((CameraPhoto, AssetIndexRecord?, [FaceRecord]) -> Void)?
    @ObservationIgnored var onImagesChanged: (() -> Void)?
    @ObservationIgnored var needsAnalysis: ((String) -> Bool)?
    @ObservationIgnored var keeperIDs: (() -> Set<String>)?

    var pendingImports: [CameraPhoto] {
        let keeps = keeperIDs?() ?? []
        return photos.filter { keeps.contains($0.indexID) && !imported.contains($0.indexID) }
    }

    func photo(forIndexID id: String) -> CameraPhoto? { photosByIndexID[id] }
    /// Sony's small thumbnail if recently fetched (no disk access).
    func memoryThumbnail(forIndexID id: String) -> UIImage? {
        thumbnailMemoryCache.object(forKey: id as NSString)
    }

    /// Sony's small thumbnail is in memory or on disk.
    func hasThumbnail(forIndexID id: String) -> Bool {
        thumbnailsOnDisk.contains(id) || thumbnailMemoryCache.object(forKey: id as NSString) != nil
    }

    /// Upright cull preview: fetched this run, else the on-disk cache.
    func previewURL(forIndexID id: String) -> URL? {
        if let url = previews[id] { return url }
        return previewsOnDisk.contains(id) ? cache.previewURL(forIndexID: id) : nil
    }

    func cachedCount(among ids: [String]) -> Int {
        guard !ids.isEmpty else { return cachedCount }
        var total = 0
        for id in ids where previews[id] != nil || previewsOnDisk.contains(id) { total += 1 }
        return total
    }

    /// A cached preview couldn't be read (iOS purged Caches): forget it so
    /// the prefetcher fetches it again.
    func previewMissing(indexID id: String) {
        let had = previews.removeValue(forKey: id) != nil || previewsOnDisk.remove(id) != nil
        if had, photosByIndexID[id] != nil { cachedCount = max(0, cachedCount - 1) }
        if isConnected, prefetchTask == nil { startPrefetch() }
    }

    /// Index IDs with files in the on-disk cache (inventoried at launch).
    private var previewsOnDisk: Set<String>
    @ObservationIgnored private var thumbnailsOnDisk: Set<String>

    private var client: SonyCameraClient?
    /// Identifies the live client so a late drop signal from an old one
    /// can't knock down its replacement.
    private var clientToken = UUID()
    private var prefetchTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var importTask: Task<Void, Never>?
    /// The user asked to be connected (vs. explicitly disconnected): drives
    /// auto-reconnect.
    private var wantsLink = false
    private let cache = CameraFrameCache.shared

    /// Last camera address. Default is Sony's own Wi-Fi Direct gateway.
    var cameraIP: String = UserDefaults.standard.string(forKey: "camera.ip") ?? "192.168.122.1" {
        didSet { UserDefaults.standard.set(cameraIP, forKey: "camera.ip") }
    }

    private init() {
        (previewsOnDisk, thumbnailsOnDisk) = CameraFrameCache.shared.inventory()
    }

    // MARK: - Diagnostics

    /// Connection diagnostics, newest last. Shown on screen (copyable) and
    /// appended to Documents/camera-log.txt for pulling off the device.
    private(set) var logLines: [String] = []
    var logText: String { logLines.joined(separator: "\n") }

    func record(_ line: String) {
        let stamped = "\(Date().formatted(.dateTime.hour().minute().second())) \(line)"
        logLines.append(stamped)
        if logLines.count > 400 { logLines.removeFirst(logLines.count - 400) }
        log.info("camera: \(line, privacy: .public)")
        Self.appendToFile(stamped)
    }

    nonisolated private static let logQueue = DispatchQueue(label: "app.vampire.camera-log", qos: .utility)
    nonisolated private static let maxLogBytes: UInt64 = 2 * 1024 * 1024

    nonisolated private static func appendToFile(_ line: String) {
        logQueue.async {
            guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            let url = dir.appendingPathComponent("camera-log.txt")
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64),
                size > maxLogBytes
            {
                let prev = dir.appendingPathComponent("camera-log.prev.txt")
                try? FileManager.default.removeItem(at: prev)
                try? FileManager.default.moveItem(at: url, to: prev)
            }
            let bytes = Data((line + "\n").utf8)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: bytes)
            } else {
                try? bytes.write(to: url, options: .atomic)
            }
        }
    }

    /// Sendable logger for the actors; hops to the main actor.
    private var logSink: PTPTransport.Log {
        { [weak self] line in Task { @MainActor in self?.record(line) } }
    }

    private var guid: Data {
        let key = "ptp.guid"
        if let existing = UserDefaults.standard.data(forKey: key), existing.count == 16 {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &bytes)
        let data = Data(bytes)
        UserDefaults.standard.set(data, forKey: key)
        return data
    }

    // MARK: - Connect / browse

    /// Connects (or reconnects) and merges the card listing into the session.
    /// Existing photos, cache and decisions survive — a reconnect just adds
    /// new shots and resumes prefetching.
    @discardableResult
    func connect() -> Task<Bool, Never> {
        if case .connecting = phase, let pending = connectTask { return pending }
        phase = .connecting
        record("— connect to \(cameraIP) —")
        prefetchTask?.cancel()
        let old = client
        client = nil
        let ip = cameraIP
        wantsLink = true
        let task = Task { () -> Bool in
            await old?.disconnect()
            // A camera that just lost a session (phone slept, Wi-Fi blipped)
            // refuses new ones for a few seconds — retry before giving up.
            for attempt in 1...3 {
                let token = UUID()
                let client = SonyCameraClient(
                    host: ip, guid: self.guid, log: self.logSink,
                    onDisconnect: { [weak self] in
                        Task { @MainActor in self?.linkDropped(token: token) }
                    })
                do {
                    try await client.connect()
                    let name = await client.cameraName
                    let list = try await client.listImages()
                    self.client = client
                    self.clientToken = token
                    self.phase = .connected(cameraName: name.isEmpty ? ip : name)
                    self.merge(list)
                    self.startPrefetch()
                    return true
                } catch {
                    await client.disconnect()
                    self.record("attempt \(attempt) failed: \(error)")
                    if attempt < 3, Self.isConnectionLoss(error) {
                        try? await Task.sleep(for: .seconds(2))
                        continue
                    }
                    self.phase = .failed("\(error)")
                    return false
                }
            }
            return false
        }
        connectTask = task
        return task
    }

    private var connectTask: Task<Bool, Never>?

    /// True while scanning the Wi-Fi for the camera.
    private(set) var isSearching = false

    /// Getting onto the camera's own Wi-Fi without Settings (AccessorySetupKit).
    @ObservationIgnored private(set) lazy var link = CameraLink(log: { [weak self] in self?.record($0) })

    /// One plain-language line on why the last Connect didn't get there
    /// (nil when fine). Replaces stacked transport/join errors in the UI.
    private(set) var connectProblem: String?

    @discardableResult
    func findAndConnect(interactive: Bool = true) -> Task<Bool, Never> {
        if let connectFlow {
            guard interactive, !connectFlowIsInteractive else { return connectFlow }
            return Task {
                if await connectFlow.value { return true }
                return await self.findAndConnect(interactive: true).value
            }
        }
        isSearching = true
        connectProblem = nil
        connectFlowIsInteractive = interactive
        record("connecting to the camera…")
        let flow = Task {
            defer {
                isSearching = false
                connectFlow = nil
            }
            if let host = await reachableCamera() {
                return await finishConnect(found: host, notFound: "")
            }
            if !interactive {
                if link.hasSavedCamera {
                    connectProblem = "Camera not found. Turn it on and tap Connect."
                    phase = .failed(connectProblem ?? "")
                    return false
                }
                return await finishConnect(
                    found: await CameraFinder.find(preferred: cameraIP, log: logSink),
                    notFound: "Camera not found. Tap Connect to join its Wi-Fi.")
            }
            var onCameraNetwork = false
            if link.hasSavedCamera {
                onCameraNetwork = await link.joinSavedCameraIfNeeded()
            } else {
                record("no camera Wi-Fi saved — showing the camera Wi-Fi picker")
                onCameraNetwork = await link.pickAndJoin()
            }
            if onCameraNetwork {
                return await finishConnect(
                    found: await findOnCameraNetwork(),
                    notFound: "Joined the camera's Wi-Fi, but the camera didn't answer. Is Remote Shooting on?")
            }
            connectProblem =
                linkProblem
                ?? "Couldn't reach the camera's Wi-Fi. Is the camera on, with Remote Shooting set to Wi-Fi Direct?"
            phase = .failed(connectProblem ?? "")
            return false
        }
        connectFlow = flow
        return flow
    }

    @ObservationIgnored private var connectFlow: Task<Bool, Never>?
    @ObservationIgnored private var connectFlowIsInteractive = false

    /// Sony's Wi-Fi Direct address (the camera is the gateway) and the last
    /// address that worked, probed together — ~1s, no prompts.
    private func reachableCamera(timeout: Double = 1) async -> String? {
        let candidates = Array(Set([cameraIP, "192.168.122.1"]))
        return await withTaskGroup(of: String?.self) { group in
            for host in candidates {
                group.addTask { await CameraFinder.probe(host, timeout: timeout) ? host : nil }
            }
            for await host in group where host != nil {
                group.cancelAll()
                return host
            }
            return nil
        }
    }

    /// Right after iOS accepts the join, the phone is still associating and
    /// getting an address: knock on the camera every ~1.5s and connect the
    /// moment it answers (no second tap), with a full scan as last resort.
    private func findOnCameraNetwork() async -> String? {
        let start = ContinuousClock.now
        for attempt in 1...20 {
            if let host = await reachableCamera() {
                record(
                    "camera answered after \((ContinuousClock.now - start).formatted(.units(allowed: [.seconds], width: .narrow)))"
                )
                return host
            }
            if attempt == 1 { record("waiting for the camera to answer on its Wi-Fi…") }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return await CameraFinder.find(preferred: cameraIP, log: logSink)
    }

    // MARK: - Auto-connect when the phone lands on the camera's Wi-Fi

    /// Set while a camera session is open: joining the camera's Wi-Fi
    /// (from here, Settings, or iOS auto-joining the saved network) connects
    /// by itself.
    var autoConnects = false {
        didSet { if autoConnects { startWatchingWiFi() } }
    }
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastGateways: [String] = []

    private func startWatchingWiFi() {
        guard pathMonitor == nil else { return }
        #if targetEnvironment(simulator)
            let monitor = NWPathMonitor()
        #else
            let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        #endif
        monitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            let gateways = path.gateways.compactMap { endpoint -> String? in
                guard case .hostPort(.ipv4(let address), _) = endpoint else { return nil }
                return "\(address)".split(separator: "%").first.map(String.init)
            }
            Task { @MainActor in self?.wifiChanged(up: up, gateways: gateways) }
        }
        monitor.start(queue: .global(qos: .utility))
        pathMonitor = monitor
    }

    private func wifiChanged(up: Bool, gateways: [String]) {
        guard autoConnects, up, gateways != lastGateways, !isConnected,
            phase != .connecting, connectFlow == nil
        else {
            if !up { lastGateways = [] }
            return
        }
        lastGateways = gateways
        Task {
            // Sony's Wi-Fi Direct gateway, or the saved camera SSID.
            let onCamera: Bool
            if gateways.contains("192.168.122.1") || gateways.contains(cameraIP) {
                onCamera = true
            } else if let ssid = link.cameraSSID {
                onCamera = await CameraLink.currentSSID() == ssid
            } else {
                onCamera = false
            }
            guard onCamera, autoConnects, !isConnected, connectFlow == nil else { return }
            record("on the camera's Wi-Fi — connecting")
            findAndConnect(interactive: false)
        }
    }

    /// For a camera on a shared network (home Wi-Fi, Access Point mode):
    /// search the phone's current Wi-Fi instead of the camera's own.
    @discardableResult
    func searchThisNetwork() -> Task<Bool, Never> {
        if let connectFlow { return connectFlow }
        isSearching = true
        connectProblem = nil
        connectFlowIsInteractive = true
        record("searching this Wi-Fi for the camera…")
        let flow = Task {
            defer {
                isSearching = false
                connectFlow = nil
            }
            return await finishConnect(
                found: await CameraFinder.find(preferred: cameraIP, log: logSink),
                notFound: "No camera on this Wi-Fi.")
        }
        connectFlow = flow
        return flow
    }

    private var linkProblem: String? {
        if case .failed(let message) = link.state { return message }
        return nil
    }

    private func finishConnect(found: String?, notFound: String) async -> Bool {
        guard let found else {
            record("no camera found")
            connectProblem = notFound
            phase = .failed(connectProblem ?? "")
            return false
        }
        record("found camera at \(found)")
        cameraIP = found
        let ok = await connect().value
        if !ok { connectProblem = "Found the camera, but it refused the connection — accept the prompt on the camera." }
        return ok
    }

    func disconnect() {
        wantsLink = false
        reconnectTask?.cancel()
        prefetchTask?.cancel()
        let client = self.client
        self.client = nil
        phase = .disconnected
        Task { await client?.disconnect() }
    }

    /// Called when the app returns to the foreground: never tear down a live
    /// connection (a background RAW import may be mid-flight); only kick
    /// prefetch if idle, or quietly reconnect if the link actually dropped.
    func resumeIfNeeded() {
        guard wantsLink, phase != .connecting, connectFlow == nil else { return }
        if isConnected {
            if prefetchTask == nil, cachedCount < photos.count { startPrefetch() }
        } else {
            Task {
                if await reachableCamera() != nil {
                    record("foreground: reconnecting")
                    connect()
                } else {
                    startAutoReconnect()
                }
            }
        }
    }

    private func merge(_ list: [CameraPhoto]) {
        let result = CardListing.merge(known: photos, list: list)
        photos = result.photos
        photosByIndexID = Dictionary(photos.map { ($0.indexID, $0) }, uniquingKeysWith: { a, _ in a })
        planner.setPhotos(photos)
        forgetFiles(result.gone)
        recomputeCachedCount()
        record("\(list.count) on card, \(result.fresh.count) new, \(result.gone.count) gone")
        onPhotosListed?(photos)
    }

    private func recomputeCachedCount() {
        var count = 0
        for p in photos where previews[p.indexID] != nil || previewsOnDisk.contains(p.indexID) { count += 1 }
        cachedCount = count
    }

    /// Shots that left the card: drop their imported marker and cached
    /// pixels. (The session knows these even after a relaunch, when this
    /// model hasn't seen an earlier listing to diff against.)
    func forgetShots(_ ids: some Sequence<String>) {
        imported.subtract(ids)
        forgetFiles(ids)
    }

    private func forgetFiles(_ ids: some Sequence<String>) {
        for id in ids {
            thumbnailMemoryCache.removeObject(forKey: id as NSString)
            previews[id] = nil
            previewsOnDisk.remove(id)
            thumbnailsOnDisk.remove(id)
            cache.removeFiles(forIndexID: id)
        }
        recomputeCachedCount()
    }

    /// The connection died mid-operation: keep everything cached, drop to
    /// offline so the UI says so, and let the user (or foregrounding) retry.
    /// The old session is closed for real — a half-open one keeps the camera
    /// "remotely operating" and makes it refuse the reconnect.
    private func lostConnection(_ error: Error) {
        guard isConnected else { return }
        record("connection lost: \(error) — culling continues from cache")
        prefetchTask?.cancel()
        let dead = client
        client = nil
        phase = .disconnected
        Task { await dead?.disconnect() }
        startAutoReconnect()
    }

    /// The transport noticed the link die on its own (keepalive, camera off)
    /// while nothing was in flight.
    private func linkDropped(token: UUID) {
        guard token == clientToken else { return }
        lostConnection(PTPTransport.TransportError.notConnected)
    }

    /// Keeps trying to get the camera back while the user wants a link —
    /// so switching the camera back on just works, and a paused import
    /// resumes by itself.
    private func startAutoReconnect() {
        guard wantsLink, reconnectTask == nil else { return }
        isReconnecting = true
        reconnectTask = Task {
            defer {
                isReconnecting = false
                reconnectTask = nil
            }
            var failures = 0
            while wantsLink, !isConnected, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard wantsLink, !isConnected, !Task.isCancelled else { break }
                if case .connecting = phase { continue }
                // A ~1s probe first: a full connect attempt against a camera
                // that's off waits out 20s timeouts, which delayed noticing
                // it come back. Every third miss, rescan: on home Wi-Fi the
                // camera may come back on a different DHCP address.
                let ok: Bool
                if let host = await reachableCamera() {
                    cameraIP = host
                    ok = await connect().value
                } else if failures % 3 == 2 {
                    ok = await findAndConnect(interactive: false).value
                } else {
                    ok = false
                }
                if ok { record("camera is back") } else { failures += 1 }
            }
        }
    }

    /// Whether an error means the link is gone, as opposed to the camera
    /// refusing a single operation (skip that frame, keep going).
    private static func isConnectionLoss(_ error: Error) -> Bool {
        if let transport = error as? PTPTransport.TransportError { return transport.isConnectionLoss }
        return error is PTPWireError  // a malformed frame desyncs the stream
    }

    // MARK: - Parallel pipelined prefetch into the session cache

    @ObservationIgnored private var planner = CameraPrefetchPlanner()

    func setDisplayOrder(_ ids: [String]) {
        planner.setDisplayOrder(ids, fallbackPhotos: photos)
    }

    func prioritize(indexIDs: [String]) {
        planner.setPriority(indexIDs)
        if isConnected, prefetchTask == nil, cachedCount < photos.count { startPrefetch() }
    }

    private struct WorkerOutcome: Sendable {
        let photo: CameraPhoto
        let bytes: Int
        let start: ContinuousClock.Instant
        let result: Result<CameraFrameCache.Processed, Error>
    }

    /// Producer–consumer pipeline: keeps the single-session PTP socket busy
    /// while up to 3 background workers run ImageIO + Vision + SQLite writes.
    private func startPrefetch() {
        prefetchTask?.cancel()
        guard let client else { return }
        planner.resetCursors()
        prefetchTask = Task { @MainActor in
            defer { prefetchTask = nil }
            await withTaskGroup(of: WorkerOutcome.self) { @MainActor group in
                var activeWorkers = 0
                var inFlight = Set<String>()
                var failed = Set<String>()
                var unnotifiedThumbs = 0

                @MainActor func flushThumbs() {
                    if unnotifiedThumbs > 0 {
                        unnotifiedThumbs = 0
                        onImagesChanged?()
                    }
                }
                @MainActor func consume(_ outcome: WorkerOutcome) {
                    activeWorkers -= 1
                    inFlight.remove(outcome.photo.indexID)
                    switch outcome.result {
                    case .success(let processed):
                        finishFrame(outcome.photo, processed: processed, bytes: outcome.bytes, start: outcome.start)
                    case .failure(let error):
                        failed.insert(outcome.photo.indexID)
                        record("skipping \(outcome.photo.filename) for now: \(error)")
                    }
                }

                while !Task.isCancelled {
                    let nextWork = planner.next(
                        hasPreview: { self.previewURL(forIndexID: $0) != nil },
                        hasThumbnail: { self.hasThumbnail(forIndexID: $0) },
                        inFlight: inFlight,
                        failed: failed
                    )
                    guard let nextWork else { break }

                    switch nextWork {
                    case .thumbnail(let photo):
                        do {
                            let data = try await client.thumbnail(for: photo)
                            let thumbURL = cache.thumbnailURL(forIndexID: photo.indexID)
                            let decoded = await Task.detached(priority: .utility) { () -> UIImage? in
                                guard let img = Downsampler.downsample(data: data, maxPixelSize: 320) else {
                                    return nil
                                }
                                try? data.write(to: thumbURL, options: .atomic)
                                return img
                            }.value
                            if let decoded {
                                thumbnailsOnDisk.insert(photo.indexID)
                                thumbnailMemoryCache.setObject(decoded, forKey: photo.indexID as NSString)
                                unnotifiedThumbs += 1
                                if unnotifiedThumbs >= 8 { flushThumbs() }
                            }
                        } catch  where Self.isConnectionLoss(error) {
                            flushThumbs()
                            lostConnection(error)
                            return
                        } catch {
                            record("thumbnail \(photo.filename) failed: \(error)")
                        }

                    case .preview(let photo):
                        flushThumbs()
                        while activeWorkers >= 3, let done = await group.next() { consume(done) }
                        guard !Task.isCancelled else { break }
                        let id = photo.indexID
                        inFlight.insert(id)
                        let start = ContinuousClock.now
                        let analyze = needsAnalysis?(id) ?? true
                        do {
                            let preview = try await client.cullPreview(for: photo, includeHead: analyze)
                            let cache = self.cache
                            let store = self.indexStore
                            activeWorkers += 1
                            group.addTask {
                                let result = await Task.detached(priority: .userInitiated) {
                                    Result {
                                        let out = try cache.process(
                                            photo, screennail: preview.image,
                                            metadata: preview.metadata, analyze: analyze)
                                        if let record = out.record, let store {
                                            try? store.upsert(record)
                                            try? store.replaceFaces(out.faces, forAsset: record.assetID)
                                        }
                                        return out
                                    }
                                }.value
                                return WorkerOutcome(
                                    photo: photo, bytes: preview.image.count, start: start, result: result)
                            }
                        } catch  where Self.isConnectionLoss(error) {
                            inFlight.remove(id)
                            lostConnection(error)
                            return
                        } catch {
                            inFlight.remove(id)
                            failed.insert(id)
                            record("skipping \(photo.filename) for now: \(error)")
                        }
                    }
                }
                flushThumbs()
                while let done = await group.next() { consume(done) }
            }
            if !Task.isCancelled { record("all \(photos.count) frames cached — safe to disconnect") }
        }
    }

    private func finishFrame(
        _ photo: CameraPhoto, processed: CameraFrameCache.Processed,
        bytes: Int, start: ContinuousClock.Instant
    ) {
        let wasNew = previews[photo.indexID] == nil && !previewsOnDisk.contains(photo.indexID)
        previews[photo.indexID] = processed.previewURL
        previewsOnDisk.insert(photo.indexID)
        if wasNew, photosByIndexID[photo.indexID] != nil { cachedCount += 1 }
        onFrameCached?(photo, processed.record, processed.faces)
        onImagesChanged?()
        let elapsed = ContinuousClock.now - start
        let detail =
            processed.record.map {
                "AF \($0.focusLocation == nil ? "–" : "✓"), \($0.faceCount) faces, \($0.cameraModel ?? "no model")"
            } ?? "already indexed"
        record(
            "cached \(photo.filename) \(bytes / 1024)KB, \(detail), "
                + elapsed.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))
    }

    // MARK: - Import keepers

    func importKeepers() {
        guard importTask == nil, !pendingImports.isEmpty else { return }
        wantsLink = true
        var done = 0
        var doneBytes: Int64 = 0
        var skipped = Set<String>()
        let count = pendingImports.count
        let work = ContinuedWork(
            title: "Importing \(count) keeper\(count == 1 ? "" : "s")",
            subtitle: "From your camera, full RAWs"
        ) { [weak self] in
            self?.record("import stopped from the Live Activity / by the system")
            self?.importTask?.cancel()
        }
        if !work.isContinued { UIApplication.shared.isIdleTimerDisabled = true }
        importTask = Task {
            var succeeded = false
            defer {
                importTask = nil
                importProgress = nil
                importWaitingForCamera = false
                UIApplication.shared.isIdleTimerDisabled = false
                work.finish(success: succeeded)
            }
            while !Task.isCancelled {
                let queue = pendingImports.filter { !skipped.contains($0.indexID) }
                guard let photo = queue.first else {
                    succeeded = true
                    break
                }
                importProgress = (done, done + queue.count)
                let totalBytes = doneBytes + queue.reduce(Int64(0)) { $0 + Int64($1.sizeBytes) }
                guard isConnected, let client else {
                    work.update(completed: doneBytes, total: totalBytes, subtitle: "Waiting for the camera…")
                    importWaitingForCamera = true
                    if !isConnected, reconnectTask == nil, phase != .connecting { startAutoReconnect() }
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                importWaitingForCamera = false
                // Stable partial-file path per photo: an interrupted transfer
                // resumes from what's already on disk.
                let tmp = Self.partialImportURL(for: photo)
                do {
                    let start = ContinuousClock.now
                    importFileFraction = 0
                    let total = Double(max(photo.sizeBytes, 1))
                    let subtitle = "\(done + 1) of \(done + queue.count) · \(photo.filename)"
                    let base = doneBytes
                    work.update(completed: base, total: totalBytes, subtitle: subtitle)
                    try await client.download(photo, to: tmp) { bytes in
                        Task { @MainActor in
                            self.importFileFraction = Double(bytes) / total
                            work.update(completed: base + Int64(bytes), total: totalBytes)
                        }
                    }
                    try await CameraImporter.importToPhotos(fileURL: tmp, filename: photo.filename)
                    imported.insert(photo.indexID)
                    done += 1
                    doneBytes += Int64(photo.sizeBytes)
                    record(
                        "imported \(photo.filename) in "
                            + (ContinuousClock.now - start).formatted(.units(allowed: [.seconds], width: .narrow)))
                } catch {
                    record("import \(photo.filename) failed: \(error)")
                    if Self.isConnectionLoss(error) {
                        // Keep the partial file; the loop waits for the
                        // camera, then resumes this photo where it stopped.
                        lostConnection(error)
                    } else {
                        try? FileManager.default.removeItem(at: tmp)
                        skipped.insert(photo.indexID)
                    }
                }
            }
            let failed = skipped.count
            lastImportSummary =
                "Imported \(done) keeper\(done == 1 ? "" : "s") to Photos"
                + (failed > 0 ? ", \(failed) failed (see log)" : "")
                + ". Nothing was deleted from the card."
        }
    }

    func cancelImport() {
        importTask?.cancel()
    }

    /// Partial RAWs live in tmp (wiped by iOS as needed, and by us per photo
    /// once imported — PhotoKit moves the finished file in).
    private static func partialImportURL(for photo: CameraPhoto) -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("camera-imports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(CameraFrameIdentity.partialImportFileName(for: photo))
    }
}
