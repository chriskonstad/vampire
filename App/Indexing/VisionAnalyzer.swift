import CoreGraphics
import SonyMakerNotes
import VampireIndex
import Vision

/// Signal extraction for the indexing pass, all on ~1024px previews — never
/// full res. One pass per asset, persisted; the UI only ever reads the index
/// (hard constraint 4: if UI code is calling this, that's a bug).
///
/// Every request runs independently: one model failing (e.g. anything
/// neural on the simulator) must not take down the rest. A nil signal means
/// "not computed / not applicable" and the HUD simply omits it.
struct VisionAnalysis {
    var faces: [FaceRecord]
    var bestFaceQuality: Double?
    var featurePrint: [Float]?

    // HUD signals
    var aestheticScore: Double?  // -1...1 overall
    var isUtility: Bool?  // screenshots/receipts/docs
    var horizonDegrees: Double?  // signed tilt; nil = no horizon found
    var salientRect: SonyMakerNotes.NormalizedRect?  // attention box, top-left normalized
    var clippedHighlights: Double?  // fraction of blown pixels
    var crushedShadows: Double?  // fraction of crushed pixels
    var meanLuma: Double?

    var closedEyesCount: Int {
        SignalAnalysis.closedEyes(faces: faces)
    }
}

enum VisionAnalyzer {
    static func analyze(cgImage: CGImage, assetID: String, orientation: CGImagePropertyOrientation = .up)
        -> VisionAnalysis
    {
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation)

        let faceRequest = VNDetectFaceRectanglesRequest()
        let qualityRequest = VNDetectFaceCaptureQualityRequest()
        let landmarksRequest = VNDetectFaceLandmarksRequest()
        let printRequest = VNGenerateImageFeaturePrintRequest()
        let aestheticsRequest = VNCalculateImageAestheticsScoresRequest()
        let horizonRequest = VNDetectHorizonRequest()
        let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()

        let allRequests: [VNRequest] = [
            qualityRequest, faceRequest, landmarksRequest,
            printRequest, aestheticsRequest, horizonRequest, saliencyRequest,
        ]
        var failures: [String] = []
        do {
            // Single shared pass on device: reuses Vision's image pyramid and
            // neural scheduling across all seven requests.
            try handler.perform(allRequests)
        } catch {
            // Simulator (no Neural Engine) or partial model failure: isolate
            // each request so supported ones still succeed.
            for (request, name) in [
                (qualityRequest as VNRequest, "quality"),
                (faceRequest, "faces"),
                (landmarksRequest, "landmarks"),
                (printRequest, "print"),
                (aestheticsRequest, "aesthetics"),
                (horizonRequest, "horizon"),
                (saliencyRequest, "saliency"),
            ] {
                do { try handler.perform([request]) } catch {
                    failures.append("\(name): \(error.localizedDescription)")
                }
            }
        }
        if !failures.isEmpty {
            log.error("Vision partial failure for \(assetID): \(failures.joined(separator: " | "))")
        }

        let swapsAxes: Bool =
            switch orientation {
            case .left, .right, .leftMirrored, .rightMirrored: true
            default: false
            }
        let orientedWidth = Double(swapsAxes ? cgImage.height : cgImage.width)
        let orientedHeight = Double(swapsAxes ? cgImage.width : cgImage.height)

        // Union of the rects + quality requests (quality only processes a few
        // prominent faces; preferring it alone dropped crowds), then eye
        // openness attached from the landmarks request — all matched by IoU
        // in Vision's bottom-left space before the flip.
        var merged: [(box: CGRect, quality: Double?, eyesOpen: Double?)] =
            (faceRequest.results ?? []).map { ($0.boundingBox, nil, nil) }
        for observation in qualityRequest.results ?? [] {
            let quality = observation.faceCaptureQuality.map(Double.init)
            let box = observation.boundingBox
            if let index = bestMatch(for: box, in: merged) {
                merged[index].quality = quality
            } else {
                merged.append((box, quality, nil))
            }
        }
        for observation in landmarksRequest.results ?? [] {
            let openness = eyeOpenness(
                of: observation,
                orientedWidth: orientedWidth,
                orientedHeight: orientedHeight
            )
            if let index = bestMatch(for: observation.boundingBox, in: merged) {
                merged[index].eyesOpen = openness
            } else {
                // The landmarks detector found a face the others missed —
                // three detectors' union beats any single one's recall.
                merged.append((observation.boundingBox, nil, openness))
            }
        }

        let faces = merged.map { face -> FaceRecord in
            // Vision rects are normalized with a bottom-left origin; the UI
            // and FaceRecord use top-left.
            FaceRecord(
                assetID: assetID,
                x: face.box.origin.x,
                y: 1 - face.box.origin.y - face.box.height,
                width: face.box.width,
                height: face.box.height,
                captureQuality: face.quality,
                eyesOpen: face.eyesOpen
            )
        }

        var featurePrint: [Float]?
        if let observation = printRequest.results?.first as? VNFeaturePrintObservation {
            featurePrint = floatVector(from: observation)
        }

        let aesthetics = aestheticsRequest.results?.first
        let horizon = horizonRequest.results?.first
        let exposure = SignalAnalysis.exposureStats(of: cgImage)

        var salientRect: SonyMakerNotes.NormalizedRect?
        if let salient = (saliencyRequest.results?.first as? VNSaliencyImageObservation)?.salientObjects,
            !salient.isEmpty
        {
            let union = salient.dropFirst().reduce(salient[0].boundingBox) { $0.union($1.boundingBox) }
            salientRect = SonyMakerNotes.NormalizedRect(
                x: union.origin.x,
                y: 1 - union.origin.y - union.height,
                width: union.width,
                height: union.height
            )
        }

        return VisionAnalysis(
            faces: faces,
            bestFaceQuality: faces.compactMap(\.captureQuality).max(),
            featurePrint: featurePrint,
            aestheticScore: aesthetics.map { Double($0.overallScore) },
            isUtility: aesthetics?.isUtility,
            horizonDegrees: horizon.map { Double($0.angle) * 180 / .pi },
            salientRect: salientRect,
            clippedHighlights: exposure?.clipped,
            crushedShadows: exposure?.crushed,
            meanLuma: exposure?.mean
        )
    }

    // MARK: - Eyes

    /// Eye-openness 0...1 from the eye landmark outlines, delegated to
    /// `SignalAnalysis.eyeOpenness` (rotation-invariant perpendicular lid
    /// opening over corner-to-corner span).
    private static func eyeOpenness(
        of face: VNFaceObservation,
        orientedWidth: Double,
        orientedHeight: Double
    ) -> Double? {
        guard let landmarks = face.landmarks else { return nil }
        let facePixelWidth = Double(face.boundingBox.width) * orientedWidth
        let facePixelHeight = Double(face.boundingBox.height) * orientedHeight
        let boxAspect = facePixelHeight > 0 ? max(facePixelWidth / facePixelHeight, 0.1) : 1.0
        let scores = [landmarks.leftEye, landmarks.rightEye]
            .compactMap { $0 }
            .compactMap { SignalAnalysis.eyeOpenness(of: $0.normalizedPoints, boxAspectRatio: boxAspect) }
        return scores.min()
    }

    // MARK: - Exposure

    // `exposureStats` lives in VampireIndex (pure, unit-tested there); the
    // luma histogram is identically shaped.

    // MARK: - Matching

    private static func bestMatch(
        for box: CGRect,
        in faces: [(box: CGRect, quality: Double?, eyesOpen: Double?)]
    ) -> Int? {
        guard
            let index = faces.indices.max(by: {
                overlapRatio(faces[$0].box, box) < overlapRatio(faces[$1].box, box)
            }), overlapRatio(faces[index].box, box) > 0.3
        else { return nil }
        return index
    }

    /// Intersection-over-union of two normalized rects — pure, delegated to
    /// `SignalAnalysis` (unit-tested in VampireIndex).
    static func overlapRatio(_ a: CGRect, _ b: CGRect) -> CGFloat {
        SignalAnalysis.overlapRatio(a, b)
    }

    /// Extracts the raw vector so distances can be computed offline (pure
    /// logic, persisted in the index) instead of requiring live observations.
    static func floatVector(from observation: VNFeaturePrintObservation) -> [Float]? {
        guard observation.elementType == .float else {
            log.error("unexpected feature print element type")
            return nil
        }
        let count = observation.elementCount
        return observation.data.withUnsafeBytes { raw -> [Float]? in
            guard raw.count >= count * MemoryLayout<Float>.stride else { return nil }
            return Array(raw.bindMemory(to: Float.self).prefix(count))
        }
    }
}
