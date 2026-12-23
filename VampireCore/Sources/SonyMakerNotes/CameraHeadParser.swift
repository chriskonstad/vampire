import Foundation

/// Container-format dispatch for head-of-file metadata parsing. Three shapes:
/// - TIFF (Sony ARW): II/MM magic → straight to the IFD walk.
/// - Fuji RAF: "FUJIFILMCCD-RAW " container wrapping an EXIF-bearing JPEG
///   (offset at byte 84, big-endian).
/// - JPEG (Fuji JPEG shooters, or any EXIF JPEG): APP1 "Exif" segment wraps
///   a TIFF buffer.
///
/// `ARWParseError.truncated` propagates from every path so HeadParseSession's
/// fetch-more-and-retry loop works for all three.
public enum CameraHeadParser {
    public static func parse(head data: Data) throws -> ARWMetadata {
        guard data.count >= 16 else { throw ARWParseError.truncated(needed: 16) }

        if data.starts(with: RAFContainer.magic) {
            return try RAFContainer.parse(head: data)
        }
        if data[data.startIndex] == 0xFF, data[data.startIndex + 1] == 0xD8 {
            let tiff = try JPEGSegments.exifTIFFData(in: data, jpegStart: 0)
            return try ARWHeadParser.parse(head: tiff)
        }
        // TIFF (or unrecognized — ARWHeadParser reports .notTIFF).
        return try ARWHeadParser.parse(head: data)
    }
}

enum RAFContainer {
    static let magic = Data("FUJIFILMCCD-RAW ".utf8)
    /// Byte positions of the embedded-JPEG offset/length fields (big-endian),
    /// verified against fixtures/DSCF2030.raf.
    private static let jpegOffsetField = 84

    static func parse(head data: Data) throws -> ARWMetadata {
        let reader = ByteReader(data: data, endianness: .big)
        let jpegOffset = Int(try reader.uint32(at: jpegOffsetField))
        guard jpegOffset > 0, jpegOffset < 1 << 24 else {
            throw ARWParseError.malformed("implausible RAF JPEG offset \(jpegOffset)")
        }
        let tiff = try JPEGSegments.exifTIFFData(in: data, jpegStart: jpegOffset)
        return try ARWHeadParser.parse(head: tiff)
    }
}

enum JPEGSegments {
    /// Walks JPEG markers from `jpegStart` and returns the TIFF buffer inside
    /// the APP1 "Exif" segment. Tolerates standard non-APP markers (DQT, DHT,
    /// SOF, COM), standalone markers, and 0xFF fill bytes while propagating
    /// `.truncated` at every chunk boundary.
    static func exifTIFFData(in data: Data, jpegStart: Int) throws -> Data {
        let reader = ByteReader(data: data, endianness: .big)  // JPEG lengths are BE
        guard try reader.uint16(at: jpegStart) == 0xFFD8 else {
            throw ARWParseError.malformed("no JPEG SOI at offset \(jpegStart)")
        }

        var cursor = jpegStart + 2
        for _ in 0..<128 {
            guard try reader.uint8(at: cursor) == 0xFF else {
                throw ARWParseError.malformed("expected JPEG marker 0xFF at offset \(cursor)")
            }
            cursor += 1
            var code = try reader.uint8(at: cursor)
            while code == 0xFF {
                cursor += 1
                code = try reader.uint8(at: cursor)
            }
            cursor += 1

            if code == 0x00 {
                throw ARWParseError.malformed("unexpected stuffed 0xFF00 outside JPEG scan")
            }
            // Entropy-coded data starts at SOS (0xDA); EOI is 0xD9. EXIF must precede both.
            if code == 0xDA || code == 0xD9 { break }
            // Standalone markers without a 2-byte length field (TEM, RST0..RST7, SOI).
            if code == 0x01 || (0xD0...0xD8).contains(code) { continue }

            let length = Int(try reader.uint16(at: cursor))  // includes the 2 length bytes
            guard length >= 2 else {
                throw ARWParseError.malformed("invalid JPEG segment length \(length)")
            }
            let payloadStart = cursor + 2
            let payloadLength = length - 2
            if code == 0xE1, payloadLength >= 6 {
                let signature = try reader.bytes(at: payloadStart, count: 6)
                if signature == Data("Exif\0\0".utf8) {
                    return try reader.bytes(at: payloadStart + 6, count: payloadLength - 6)
                }
            }
            cursor += length
        }
        throw ARWParseError.malformed("no EXIF APP1 segment found")
    }
}
