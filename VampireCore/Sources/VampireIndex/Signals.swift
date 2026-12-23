import CoreGraphics

/// Signal math that the index stores and the UI reads — pure, no Vision types.
/// The analyzer (App) assembles the observations; this package holds the
/// arithmetic so it can be pinned down with synthetic inputs.
public enum SignalAnalysis {
    /// Eye-openness below this reads as a blink.
    public static let blinkThreshold: Double = 0.18

    /// Count of faces whose eye-openness reads as a blink.
    /// A nil openness (not computed / not applicable) counts as open.
    public static func closedEyes(faces: [FaceRecord], threshold: Double = blinkThreshold) -> Int {
        faces.filter { ($0.eyesOpen ?? 1) < threshold }.count
    }

    /// Rotation-invariant eye-openness 0...1 from a 2D eye landmark contour.
    /// Finds the inner/outer eye-corner axis (maximum pairwise span) and
    /// measures perpendicular lid-to-lid height over corner width, so a tilted
    /// head never inflates height/width. `boxAspectRatio` is the face bounding
    /// box's pixel width/height when points are face-box-normalized.
    public static func eyeOpenness(of points: [CGPoint], boxAspectRatio: Double = 1.0) -> Double? {
        guard points.count >= 4, boxAspectRatio > 0 else { return nil }
        let scaled = points.map { (x: Double($0.x) * boxAspectRatio, y: Double($0.y)) }
        var bestDistSq = 0.0
        var cornerA = scaled[0]
        var cornerB = scaled[0]
        for i in 0..<scaled.count {
            for j in (i + 1)..<scaled.count {
                let dx = scaled[j].x - scaled[i].x
                let dy = scaled[j].y - scaled[i].y
                let dSq = dx * dx + dy * dy
                if dSq > bestDistSq {
                    bestDistSq = dSq
                    cornerA = scaled[i]
                    cornerB = scaled[j]
                }
            }
        }
        let width = bestDistSq.squareRoot()
        guard width > 0 else { return nil }
        let nx = -(cornerB.y - cornerA.y) / width
        let ny = (cornerB.x - cornerA.x) / width
        var minProj = Double.greatestFiniteMagnitude
        var maxProj = -Double.greatestFiniteMagnitude
        for p in scaled {
            let proj = (p.x - cornerA.x) * nx + (p.y - cornerA.y) * ny
            if proj < minProj { minProj = proj }
            if proj > maxProj { maxProj = proj }
        }
        let ear = (maxProj - minProj) / width
        return min(1, max(0, (ear - 0.12) / 0.18))
    }

    /// Best burst frame candidate: prefers indexed frames over stubs, most
    /// open-eyed faces, portrait presence over missed-face frames, fewest
    /// blinks, best face quality, and highest aesthetic score. Returns nil on
    /// a tie (e.g. unindexed frames), so nothing moves arbitrarily.
    public static func bestBurstMemberID(
        among ids: [String],
        index: [String: AssetIndexRecord]
    ) -> String? {
        func score(_ id: String) -> (Int, Int, Int, Int, Double, Double) {
            guard let record = index[id], record.indexedAt != nil else {
                return (0, 0, 0, 0, 0, -2)
            }
            let faces = max(record.faceCount, 0)
            let closed = min(max(record.closedEyesCount ?? 0, 0), faces)
            let openFaces = faces - closed
            return (
                1,
                openFaces,
                faces > 0 ? 1 : 0,
                -closed,
                record.bestFaceQuality ?? 0,
                record.aestheticScore ?? -1
            )
        }
        let scored = ids.map { ($0, score($0)) }
        guard let top = scored.max(by: { $0.1 < $1.1 }),
            scored.filter({ $0.1 == top.1 }).count == 1
        else { return nil }
        return top.0
    }

    /// Intersection-over-union of two normalized rects.
    public static func overlapRatio(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull, !intersection.isEmpty else { return 0 }
        let unionArea =
            a.width * a.height + b.width * b.height
            - intersection.width * intersection.height
        guard unionArea > 0 else { return 0 }
        return (intersection.width * intersection.height) / unionArea
    }

    /// Luma histogram over a 64×64 resample of the image: fraction of blown
    /// highlights, crushed shadows, and mean luminance. Pure CoreGraphics —
    /// works in the simulator and headless CI.
    public static func exposureStats(of image: CGImage) -> (clipped: Double, crushed: Double, mean: Double)? {
        let side = 64
        guard
            let context = CGContext(
                data: nil, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = context.data else { return nil }

        let pixels = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        var clipped = 0
        var crushed = 0
        var total = 0.0
        let count = side * side
        for i in 0..<count {
            let r = Double(pixels[i * 4])
            let g = Double(pixels[i * 4 + 1])
            let b = Double(pixels[i * 4 + 2])
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            if luma >= 250 { clipped += 1 }
            if luma <= 6 { crushed += 1 }
            total += luma
        }
        return (
            clipped: Double(clipped) / Double(count),
            crushed: Double(crushed) / Double(count),
            mean: total / Double(count) / 255.0
        )
    }
}
