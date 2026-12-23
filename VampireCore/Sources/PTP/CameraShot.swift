import Foundation

/// One shot on the camera card, as seen over Sony remote transfer. Points at
/// the RAW file of a RAW+JPEG/HEIF pair when there is one. Pure data — the
/// wire codec that produces it lives next to this in `PTP`, and the on-disk
/// cache that serializes it keys off `indexID`.
public struct CameraPhoto: Identifiable, Hashable, Sendable {
    public let slot: UInt32
    public let contentID: UInt32
    public let fileID: UInt16
    public let filename: String
    public let sizeBytes: UInt64
    public let isRAW: Bool
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let createdUTCms: UInt64
    /// In-camera star rating / protect — favorites marked while shooting.
    public let rating: Int
    public let isProtected: Bool

    public init(
        slot: UInt32, contentID: UInt32, fileID: UInt16, filename: String,
        sizeBytes: UInt64, isRAW: Bool, pixelWidth: Int, pixelHeight: Int,
        createdUTCms: UInt64, rating: Int, isProtected: Bool
    ) {
        self.slot = slot
        self.contentID = contentID
        self.fileID = fileID
        self.filename = filename
        self.sizeBytes = sizeBytes
        self.isRAW = isRAW
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.createdUTCms = createdUTCms
        self.rating = rating
        self.isProtected = isProtected
    }

    public struct ID: Hashable, Sendable {
        public let slot: UInt32
        public let contentID: UInt32
    }
    public var id: ID { ID(slot: slot, contentID: contentID) }
    public var capturedAt: Date { Date(timeIntervalSince1970: Double(createdUTCms) / 1000) }

    /// Index/journal key for a shot on the card: filename + millisecond
    /// capture time. Survives reconnects and moving the card between slots
    /// (Sony content IDs and slots don't), and filenames reused after a
    /// format/rollover still differ by capture time.
    public var indexID: String { "camera:\(filename)@\(createdUTCms)" }
}

/// File-name encoding for the on-disk cull-frame cache. Pure string logic,
/// kept out of the app layer so it can be unit-tested — a bug here silently
/// mislabels which shots are cached on disk (hard constraint: cache files
/// must be keyed by the same identity the rest of the app uses).
public enum CameraFrameIdentity {
    /// "camera:DSC05508.ARW@1793247396115" -> "DSC05508.ARW-1793247396115"
    /// (`camera:` dropped, `@` -> `-`, `/` -> `_`).
    public static func fileStem(forIndexID id: String) -> String {
        let stripped = id.hasPrefix("camera:") ? String(id.dropFirst("camera:".count)) : id
        return
            stripped
            .replacingOccurrences(of: "@", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    /// Stable temp filename for a resumable RAW download: includes millisecond
    /// capture time (so card reformats reusing slot/contentID/filename never
    /// splice two different shots together, and reconnects that shift
    /// contentID still resume) while preserving the original file extension
    /// at the end for PhotoKit UTI detection.
    public static func partialImportFileName(for photo: CameraPhoto) -> String {
        let safeName = photo.filename.replacingOccurrences(of: "/", with: "_")
        return "\(photo.createdUTCms)-\(safeName)"
    }

    /// Inverse of `fileStem` for cached-file names: strips the known
    /// suffixes and recovers `(indexID, isThumbnail)`. Grid/preview/thumb
    /// suffixes are disjoint; `.grid.jpg` is not a thumbnail.
    public static func indexID(forFileName name: String) -> (id: String, isThumbnail: Bool)? {
        let isThumb = name.hasSuffix(".thumb.jpg")
        guard isThumb || (name.hasSuffix(".jpg") && !name.hasSuffix(".grid.jpg")) else { return nil }
        let stem = name.dropLast(isThumb ? ".thumb.jpg".count : ".jpg".count)
        // The timestamp is digits, so the last "-" splits filename from it.
        guard let dash = stem.lastIndex(of: "-") else { return nil }
        let filename = String(stem[..<dash])
        let ms = String(stem[stem.index(after: dash)...])
        guard !filename.isEmpty, !ms.isEmpty, ms.allSatisfy(\.isNumber) else { return nil }
        return ("camera:\(filename)@\(ms)", isThumb)
    }
}

/// The card listing is the truth: it is adopted wholesale (new shots in,
/// removed shots out). Kept pure so the diff logic is unit-testable without
/// the camera or the file system.
public struct CardListingResult: Sendable, Equatable {
    /// The listing, sorted by capture time (ascending).
    public let photos: [CameraPhoto]
    /// Shots that were on the card but are not in `known` — i.e. arrived.
    public let fresh: [CameraPhoto]
    /// Index IDs previously seen that are no longer on the card.
    public let gone: Set<String>
}

public enum CardListing {
    public static func merge(known: [CameraPhoto], list: [CameraPhoto]) -> CardListingResult {
        let knownIDs = Set(known.map(\.indexID))
        let onCardIDs = Set(list.map(\.indexID))
        let fresh = list.filter { !knownIDs.contains($0.indexID) }
        let gone = knownIDs.subtracting(onCardIDs)
        let photos = list.sorted { $0.createdUTCms < $1.createdUTCms }
        return CardListingResult(photos: photos, fresh: fresh, gone: gone)
    }
}

/// Pure prefetch scheduler for 2,000–4,000+ shot camera sessions:
/// 1. `priority` (the pager's ±4 window) fetches full cull previews first so
///    an open photo never waits behind thousands of grid thumbnails.
/// 2. Missing grid thumbnails stream in `displayOrder` (newest-first by
///    default, filling the visible top of the grid immediately).
/// 3. Full cull previews backfill in `displayOrder` via cursors (amortized
///    O(1) per step instead of O(N²) linear rescans).
public struct CameraPrefetchPlanner: Sendable {
    public enum NextWork: Equatable, Sendable {
        case thumbnail(CameraPhoto)
        case preview(CameraPhoto)
    }

    public private(set) var orderedPhotos: [CameraPhoto] = []
    private var byID: [String: CameraPhoto] = [:]
    private var displayOrderIDs: [String] = []
    private var priority: [CameraPhoto] = []
    private var thumbCursor = 0
    private var previewCursor = 0

    public init() {}

    public mutating func setPhotos(_ photos: [CameraPhoto]) {
        byID = Dictionary(photos.map { ($0.indexID, $0) }, uniquingKeysWith: { a, _ in a })
        rebuildOrder(fallbackPhotos: photos)
    }

    public mutating func setDisplayOrder(_ ids: [String], fallbackPhotos: [CameraPhoto]) {
        guard ids != displayOrderIDs else { return }
        displayOrderIDs = ids
        rebuildOrder(fallbackPhotos: fallbackPhotos)
    }

    public mutating func setPriority(_ ids: [String]) {
        priority = ids.compactMap { byID[$0] }
    }

    public mutating func resetCursors() {
        thumbCursor = 0
        previewCursor = 0
    }

    private mutating func rebuildOrder(fallbackPhotos: [CameraPhoto]) {
        if displayOrderIDs.isEmpty {
            orderedPhotos = fallbackPhotos.reversed()
        } else {
            var seen = Set<String>()
            seen.reserveCapacity(fallbackPhotos.count)
            var out: [CameraPhoto] = []
            out.reserveCapacity(fallbackPhotos.count)
            for id in displayOrderIDs where seen.insert(id).inserted {
                if let photo = byID[id] { out.append(photo) }
            }
            for photo in fallbackPhotos.reversed() where seen.insert(photo.indexID).inserted {
                out.append(photo)
            }
            orderedPhotos = out
        }
        resetCursors()
    }

    public mutating func next(
        hasPreview: (String) -> Bool,
        hasThumbnail: (String) -> Bool,
        inFlight: Set<String>,
        failed: Set<String>
    ) -> NextWork? {
        func needsPreview(_ photo: CameraPhoto) -> Bool {
            let id = photo.indexID
            return !hasPreview(id) && !inFlight.contains(id) && !failed.contains(id)
        }
        if let urgent = priority.first(where: needsPreview) {
            return .preview(urgent)
        }
        while thumbCursor < orderedPhotos.count {
            let candidate = orderedPhotos[thumbCursor]
            thumbCursor += 1
            let id = candidate.indexID
            if !hasThumbnail(id), !hasPreview(id), !inFlight.contains(id) {
                return .thumbnail(candidate)
            }
        }
        while previewCursor < orderedPhotos.count {
            let candidate = orderedPhotos[previewCursor]
            previewCursor += 1
            if needsPreview(candidate) {
                return .preview(candidate)
            }
        }
        return nil
    }
}
