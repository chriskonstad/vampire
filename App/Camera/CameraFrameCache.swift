import Foundation
import ImageIO
import PTP
import SonyMakerNotes
import UIKit
import VampireIndex

/// On-disk cache of each camera shot's upright cull preview and grid
/// thumbnail, in Library/Caches: it survives relaunches and disconnects, so
/// culling a card you've seen before never re-downloads pixels. Files are
/// keyed by the shot's stable index ID; shots that leave the card have their
/// files removed, and iOS may purge Caches under storage pressure (we just
/// re-fetch).
final class CameraFrameCache: Sendable {
    static let shared = CameraFrameCache()

    let directory: URL

    private init() {
        directory = URL.cachesDirectory.appendingPathComponent("camera-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(
            at: FileManager.default.temporaryDirectory
                .appendingPathComponent("camera-cache", isDirectory: true))
    }

    private func fileStem(forIndexID id: String) -> String {
        CameraFrameIdentity.fileStem(forIndexID: id)
    }

    func previewURL(forIndexID id: String) -> URL {
        directory.appendingPathComponent(fileStem(forIndexID: id) + ".jpg")
    }

    func thumbnailURL(forIndexID id: String) -> URL {
        directory.appendingPathComponent(fileStem(forIndexID: id) + ".thumb.jpg")
    }

    func gridURL(forIndexID id: String) -> URL {
        directory.appendingPathComponent(fileStem(forIndexID: id) + ".grid.jpg")
    }

    static let gridPixelSize: CGFloat = 600
    private static let maxStoredPreviewSide = 2048

    /// What's on disk, as index IDs — read once at launch so lookups never
    /// touch the file system on the main thread.
    func inventory() -> (previews: Set<String>, thumbnails: Set<String>) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var previews = Set<String>()
        var thumbnails = Set<String>()
        for name in names {
            guard let entry = CameraFrameIdentity.indexID(forFileName: name) else { continue }
            if entry.isThumbnail { thumbnails.insert(entry.id) } else { previews.insert(entry.id) }
        }
        return (previews, thumbnails)
    }

    func previewURL(for photo: CameraPhoto) -> URL { previewURL(forIndexID: photo.indexID) }

    func removeFiles(forIndexID id: String) {
        try? FileManager.default.removeItem(at: previewURL(forIndexID: id))
        try? FileManager.default.removeItem(at: thumbnailURL(forIndexID: id))
        try? FileManager.default.removeItem(at: gridURL(forIndexID: id))
    }

    struct Processed: Sendable {
        let previewURL: URL
        /// Nil when `analyze` was false (already indexed in an earlier run).
        let record: AssetIndexRecord?
        let faces: [FaceRecord]
    }

    /// Writes the screennail upright to disk (zero re-encode when already
    /// upright and ≤2048px; ImageIO-downsampled otherwise so 61MP JPEGs never
    /// allocate full bitmaps) and — unless already indexed — runs Vision +
    /// MakerNotes extraction identical to the library indexer.
    func process(
        _ photo: CameraPhoto, screennail: Data, metadata: ARWMetadata?,
        analyze: Bool
    ) throws -> Processed {
        guard
            let source = CGImageSourceCreateWithData(
                screennail as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
            CGImageSourceGetCount(source) > 0
        else { throw CocoaError(.fileReadCorruptFile) }

        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let nailOrientation = (props?[kCGImagePropertyOrientation] as? Int) ?? 1
        let nailWidth = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let nailHeight = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0

        let url = previewURL(for: photo)
        if nailOrientation == 1, max(nailWidth, nailHeight) <= Self.maxStoredPreviewSide, nailWidth > 0 {
            try screennail.write(to: url, options: .atomic)
        } else {
            guard
                let upright = Downsampler.downsample(
                    data: screennail, maxPixelSize: CGFloat(Self.maxStoredPreviewSide)),
                let jpeg = upright.jpegData(compressionQuality: 0.9)
            else { throw CocoaError(.fileReadCorruptFile) }
            try jpeg.write(to: url, options: .atomic)
        }
        guard analyze else { return Processed(previewURL: url, record: nil, faces: []) }

        let orientation = metadata?.orientation ?? nailOrientation
        let rotated = orientation == 6 || orientation == 8
        let analysis = Downsampler.downsample(data: screennail, maxPixelSize: 1024)?.cgImage.map {
            VisionAnalyzer.analyze(cgImage: $0, assetID: photo.indexID)
        }
        var faces = analysis?.faces ?? []
        for sensorRect in metadata?.cameraFaces ?? [] {
            let rect = DisplayOrientation.rect(sensorRect, exif: orientation)
            let box = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            let overlaps = faces.contains {
                VisionAnalyzer.overlapRatio(
                    CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height), box) > 0.3
            }
            if !overlaps {
                faces.append(
                    FaceRecord(
                        assetID: photo.indexID, x: rect.x, y: rect.y,
                        width: rect.width, height: rect.height, captureQuality: nil))
            }
        }
        var record = AssetIndexRecord(
            assetID: photo.indexID,
            creationDate: photo.capturedAt,
            pixelWidth: rotated ? photo.pixelHeight : photo.pixelWidth,
            pixelHeight: rotated ? photo.pixelWidth : photo.pixelHeight,
            isRAW: photo.isRAW,
            indexedAt: Date(),
            cameraModel: metadata?.model,
            focusLocation: metadata?.focusLocation?.displayOriented(exif: orientation),
            bestFaceQuality: analysis?.bestFaceQuality,
            faceCount: faces.count
        )
        record.featurePrint = analysis?.featurePrint
        record.indexVersion = IndexStore.currentIndexVersion
        record.aestheticScore = analysis?.aestheticScore
        record.isUtility = analysis?.isUtility
        record.horizonDegrees = analysis?.horizonDegrees
        record.salientRect = analysis?.salientRect
        record.clippedHighlights = analysis?.clippedHighlights
        record.crushedShadows = analysis?.crushedShadows
        record.meanLuma = analysis?.meanLuma
        record.closedEyesCount = analysis?.closedEyesCount
        return Processed(previewURL: url, record: record, faces: faces)
    }
}
