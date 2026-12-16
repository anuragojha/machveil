import Foundation
import zlib

/// One deterministic 30 Hz controller input tick for ghost replay serialization.
public struct XG2GhostPadTick: Sendable, Equatable {
    public var stickX: Int8
    public var stickY: Int8
    public var buttons: UInt16

    public init(stickX: Int8, stickY: Int8 = 0, buttons: UInt16 = 0) {
        self.stickX = stickX
        self.stickY = stickY
        self.buttons = buttons
    }
}

/// Complete deterministic supersonic cyber-racer ghost lap/race recording.
public struct XG2GhostRecording: Sendable, Equatable {
    public var trackID: UInt8
    public var bikeID: UInt8
    public var laps: UInt8
    public var tickRateHz: UInt8
    public var bestLapMillis: UInt32
    public var ticks: [XG2GhostPadTick]

    public init(
        trackID: UInt8,
        bikeID: UInt8,
        laps: UInt8,
        tickRateHz: UInt8 = 30,
        bestLapMillis: UInt32 = 0,
        ticks: [XG2GhostPadTick]
    ) {
        self.trackID = trackID
        self.bikeID = bikeID
        self.laps = laps
        self.tickRateHz = tickRateHz
        self.bestLapMillis = bestLapMillis
        self.ticks = ticks
    }
}

public enum XG2GhostCodecError: Error, Sendable, Equatable {
    case invalidURLSchemeOrPath
    case urlExceedsMaxLength(length: Int, maxAllowed: Int)
    case payloadExceedsMaxBytes(length: Int, maxAllowed: Int)
    case tickCountExceedsLimit(count: UInt32, maxAllowed: Int)
    case rleLengthOutOfBounds(length: UInt32, maxAllowed: Int)
    case missingPayloadParameter
    case invalidBase64Payload
    case invalidMagic
    case unsupportedVersion(UInt8)
    case compressionFailed
    case decompressionFailed
    case corruptedRLEStream
    case crc32Mismatch(expected: UInt32, actual: UInt32)
}

/// Compact planar Delta/XOR + zero-run RLE + Deflate (`compression_stream` `COMPRESSION_ZLIB`) ghost codec
/// producing shareable `xg2://ghost/v1?...` deep links (~1–2 KB for a full 3-minute 30 Hz race).
public enum XG2GhostCodec {
    public static let urlScheme = "xg2"
    public static let urlHost = "ghost"
    public static let urlVersionPath = "/v1"
    public static let formatVersion: UInt8 = 1

    /// Maximum accepted `xg2://ghost/v1?...` URL UTF-8 byte length (256 KiB).
    public static let maxEncodedURLLength: Int = 262_144
    /// Maximum accepted compressed binary envelope byte size (192 KiB).
    public static let maxCompressedEnvelopeBytes: Int = 196_608
    /// Maximum accepted ghost tick count (`108,000` ticks = 1 full hour at 30 Hz).
    public static let maxTickCount: Int = 108_000

    private static let envelopeHeaderByteCount: Int = 28
    private static let envelopeMagic: [UInt8] = [0x58, 0x47, 0x32, 0x47] // "XG2G"

    /// Encodes a deterministic `XG2GhostRecording` into an `xg2://ghost/v1?...` URL.
    public static func encodeToURL(_ recording: XG2GhostRecording) throws -> URL {
        let compressedEnvelope = try encodeToData(recording)
        let base64URL = base64URLEncode(compressedEnvelope)
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = urlHost
        components.path = urlVersionPath
        components.queryItems = [
            URLQueryItem(name: "t", value: String(recording.trackID)),
            URLQueryItem(name: "b", value: String(recording.bikeID)),
            URLQueryItem(name: "l", value: String(recording.laps)),
            URLQueryItem(name: "d", value: base64URL)
        ]
        guard let url = components.url else {
            throw XG2GhostCodecError.invalidURLSchemeOrPath
        }
        let urlBytes = url.absoluteString.utf8.count
        guard urlBytes <= maxEncodedURLLength else {
            throw XG2GhostCodecError.urlExceedsMaxLength(length: urlBytes, maxAllowed: maxEncodedURLLength)
        }
        return url
    }

    /// Decodes an `xg2://ghost/v1?...` URL back into a bit-exact `XG2GhostRecording`.
    public static func decode(from url: URL) throws -> XG2GhostRecording {
        let rawString = url.absoluteString
        let urlByteCount = rawString.utf8.count
        guard urlByteCount <= maxEncodedURLLength else {
            throw XG2GhostCodecError.urlExceedsMaxLength(length: urlByteCount, maxAllowed: maxEncodedURLLength)
        }

        guard let components = URLComponents(string: rawString),
              components.scheme?.lowercased() == urlScheme,
              components.host?.lowercased() == urlHost,
              components.path == urlVersionPath
        else {
            throw XG2GhostCodecError.invalidURLSchemeOrPath
        }

        guard let payloadString = components.queryItems?.first(where: { $0.name == "d" })?.value,
              !payloadString.isEmpty
        else {
            throw XG2GhostCodecError.missingPayloadParameter
        }

        // Upper-bound Base64 decoded length before decoding
        let maxBase64Chars = ((maxCompressedEnvelopeBytes + 2) / 3) * 4
        guard payloadString.utf8.count <= maxBase64Chars else {
            throw XG2GhostCodecError.payloadExceedsMaxBytes(
                length: payloadString.utf8.count,
                maxAllowed: maxCompressedEnvelopeBytes
            )
        }

        guard let envelopeData = base64URLDecode(payloadString) else {
            throw XG2GhostCodecError.invalidBase64Payload
        }

        return try decode(from: envelopeData)
    }

    /// Encodes `recording` into a binary envelope (`"XG2G" + header + CRC32 + deflate(planar-RLE)`).
    public static func encodeToData(_ recording: XG2GhostRecording) throws -> Data {
        guard recording.ticks.count <= maxTickCount,
              let tickCountU32 = UInt32(exactly: recording.ticks.count)
        else {
            let clamped = UInt32(clamping: recording.ticks.count)
            throw XG2GhostCodecError.tickCountExceedsLimit(count: clamped, maxAllowed: maxTickCount)
        }

        let canonicalRaw = buildCanonicalRawBytes(for: recording)
        let checksum = crc32(canonicalRaw)

        let planarDelta = buildPlanarDeltaBytes(ticks: recording.ticks)
        let rleBytes = zeroRunRLEEncode(planarDelta)
        guard let rleLenU32 = UInt32(exactly: rleBytes.count) else {
            throw XG2GhostCodecError.compressionFailed
        }

        let deflated: [UInt8]
        if rleBytes.isEmpty {
            deflated = []
        } else {
            deflated = try deflateCompressStream(rleBytes)
        }

        let (totalSize, overflow) = envelopeHeaderByteCount.addingReportingOverflow(deflated.count)
        guard !overflow, totalSize <= maxCompressedEnvelopeBytes else {
            throw XG2GhostCodecError.payloadExceedsMaxBytes(
                length: overflow ? Int.max : totalSize,
                maxAllowed: maxCompressedEnvelopeBytes
            )
        }

        var out: [UInt8] = []
        out.reserveCapacity(totalSize)
        out.append(contentsOf: envelopeMagic)
        out.append(formatVersion)
        out.append(recording.trackID)
        out.append(recording.bikeID)
        out.append(recording.laps)
        out.append(recording.tickRateHz)
        out.append(contentsOf: [0, 0, 0])
        appendUInt32LE(tickCountU32, to: &out)
        appendUInt32LE(recording.bestLapMillis, to: &out)
        appendUInt32LE(checksum, to: &out)
        appendUInt32LE(rleLenU32, to: &out)
        out.append(contentsOf: deflated)
        return Data(out)
    }

    /// Decodes a binary ghost envelope with strict pre-allocation bounds and full stream consumption checks.
    public static func decode(from data: Data) throws -> XG2GhostRecording {
        guard data.count <= maxCompressedEnvelopeBytes else {
            throw XG2GhostCodecError.payloadExceedsMaxBytes(
                length: data.count,
                maxAllowed: maxCompressedEnvelopeBytes
            )
        }
        guard data.count >= envelopeHeaderByteCount else {
            throw XG2GhostCodecError.invalidMagic
        }

        let bytes = [UInt8](data)
        guard Array(bytes[0..<4]) == envelopeMagic else {
            throw XG2GhostCodecError.invalidMagic
        }
        let version = bytes[4]
        guard version == formatVersion else {
            throw XG2GhostCodecError.unsupportedVersion(version)
        }

        let trackID = bytes[5]
        let bikeID = bytes[6]
        let laps = bytes[7]
        let tickRateHz = bytes[8]
        // Reserved bytes 9..<12 must be zero
        guard bytes[9] == 0 && bytes[10] == 0 && bytes[11] == 0 else {
            throw XG2GhostCodecError.invalidMagic
        }

        let rawTickCount = readUInt32LE(bytes, at: 12)
        guard let tickCount = Int(exactly: rawTickCount),
              tickCount >= 0,
              tickCount <= maxTickCount
        else {
            throw XG2GhostCodecError.tickCountExceedsLimit(count: rawTickCount, maxAllowed: maxTickCount)
        }

        let bestLapMillis = readUInt32LE(bytes, at: 16)
        let expectedCRC = readUInt32LE(bytes, at: 20)
        let rawRLELength = readUInt32LE(bytes, at: 24)

        let (expectedPlanarCount, planarOverflow) = tickCount.multipliedReportingOverflow(by: 4)
        guard !planarOverflow else {
            throw XG2GhostCodecError.tickCountExceedsLimit(count: rawTickCount, maxAllowed: maxTickCount)
        }

        // Worst-case zero-run RLE expansion is 2x (alternating single 0x00 -> [0x00, 0x01] and literal).
        // Best-case RLE compression is ceil(expectedPlanarCount / 255) * 2 when expectedPlanarCount > 0.
        let (maxPossibleRLELength, rleMaxOverflow) = expectedPlanarCount.multipliedReportingOverflow(by: 2)
        guard !rleMaxOverflow,
              let rleByteLength = Int(exactly: rawRLELength),
              rleByteLength >= 0,
              rleByteLength <= maxPossibleRLELength
        else {
            throw XG2GhostCodecError.rleLengthOutOfBounds(
                length: rawRLELength,
                maxAllowed: rleMaxOverflow ? Int.max : maxPossibleRLELength
            )
        }

        let compressedSlice = Array(bytes[envelopeHeaderByteCount..<bytes.count])
        let rleBytes: [UInt8]
        if tickCount == 0 {
            // Zero-tick recording MUST have zero RLE bytes and zero trailing compressed bytes.
            guard rleByteLength == 0 && compressedSlice.isEmpty else {
                throw XG2GhostCodecError.decompressionFailed
            }
            rleBytes = []
        } else {
            guard rleByteLength > 0, !compressedSlice.isEmpty else {
                throw XG2GhostCodecError.decompressionFailed
            }
            rleBytes = try deflateDecompressStream(compressedSlice, expectedSize: rleByteLength)
        }

        let planarDelta = try zeroRunRLEDecode(rleBytes, expectedOutputCount: expectedPlanarCount)
        let ticks = reconstructTicksFromPlanarDelta(planarDelta, tickCount: tickCount)

        let recording = XG2GhostRecording(
            trackID: trackID,
            bikeID: bikeID,
            laps: laps,
            tickRateHz: tickRateHz,
            bestLapMillis: bestLapMillis,
            ticks: ticks
        )

        let actualCRC = crc32(buildCanonicalRawBytes(for: recording))
        guard actualCRC == expectedCRC else {
            throw XG2GhostCodecError.crc32Mismatch(expected: expectedCRC, actual: actualCRC)
        }

        return recording
    }

    /// IEEE 802.3 CRC-32 (`poly = 0xEDB88320`).
    public static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB8_8320
                } else {
                    crc >>= 1
                }
            }
        }
        return ~crc
    }

    // MARK: - Internal Planar Delta + RLE + Streaming Deflate Helpers

    private static func buildCanonicalRawBytes(for recording: XG2GhostRecording) -> [UInt8] {
        var raw: [UInt8] = []
        raw.reserveCapacity(12 + recording.ticks.count * 4)
        raw.append(recording.trackID)
        raw.append(recording.bikeID)
        raw.append(recording.laps)
        raw.append(recording.tickRateHz)
        appendUInt32LE(UInt32(recording.ticks.count), to: &raw)
        appendUInt32LE(recording.bestLapMillis, to: &raw)
        for tick in recording.ticks {
            raw.append(UInt8(bitPattern: tick.stickX))
            raw.append(UInt8(bitPattern: tick.stickY))
            raw.append(UInt8(truncatingIfNeeded: tick.buttons))
            raw.append(UInt8(truncatingIfNeeded: tick.buttons >> 8))
        }
        return raw
    }

    private static func buildPlanarDeltaBytes(ticks: [XG2GhostPadTick]) -> [UInt8] {
        let n = ticks.count
        guard n > 0 else { return [] }
        var out = [UInt8](repeating: 0, count: n * 4)

        var prevX: UInt8 = 0
        var prevY: UInt8 = 0
        var prevBtn: UInt16 = 0

        for (i, t) in ticks.enumerated() {
            let ux = UInt8(bitPattern: t.stickX)
            let uy = UInt8(bitPattern: t.stickY)
            let dx = ux &- prevX
            let dy = uy &- prevY
            let xorBtn = t.buttons ^ prevBtn

            out[i] = dx
            out[n + i] = dy
            out[2 * n + i] = UInt8(truncatingIfNeeded: xorBtn)
            out[3 * n + i] = UInt8(truncatingIfNeeded: xorBtn >> 8)

            prevX = ux
            prevY = uy
            prevBtn = t.buttons
        }
        return out
    }

    private static func reconstructTicksFromPlanarDelta(_ planar: [UInt8], tickCount n: Int) -> [XG2GhostPadTick] {
        guard n > 0 else { return [] }
        var ticks: [XG2GhostPadTick] = []
        ticks.reserveCapacity(n)

        var prevX: UInt8 = 0
        var prevY: UInt8 = 0
        var prevBtn: UInt16 = 0

        for i in 0..<n {
            prevX = prevX &+ planar[i]
            prevY = prevY &+ planar[n + i]
            let xorBtn = UInt16(planar[2 * n + i]) | (UInt16(planar[3 * n + i]) << 8)
            prevBtn ^= xorBtn

            ticks.append(
                XG2GhostPadTick(
                    stickX: Int8(bitPattern: prevX),
                    stickY: Int8(bitPattern: prevY),
                    buttons: prevBtn
                )
            )
        }
        return ticks
    }

    /// Encodes runs of `0x00` bytes as `[0x00, runLength (1..255)]`, passing non-zero bytes literally.
    private static func zeroRunRLEEncode(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(input.count / 2 + 16)
        var i = 0
        while i < input.count {
            let b = input[i]
            if b == 0 {
                var run = 1
                while (i + run) < input.count && input[i + run] == 0 && run < 255 {
                    run += 1
                }
                out.append(0)
                out.append(UInt8(run))
                i += run
            } else {
                out.append(b)
                i += 1
            }
        }
        return out
    }

    private static func zeroRunRLEDecode(_ input: [UInt8], expectedOutputCount: Int) throws -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(expectedOutputCount)
        var i = 0
        while i < input.count {
            let b = input[i]
            if b == 0 {
                guard i + 1 < input.count else {
                    throw XG2GhostCodecError.corruptedRLEStream
                }
                let run = Int(input[i + 1])
                guard run > 0, out.count <= expectedOutputCount - run else {
                    throw XG2GhostCodecError.corruptedRLEStream
                }
                out.append(contentsOf: repeatElement(0, count: run))
                i += 2
            } else {
                guard out.count < expectedOutputCount else {
                    throw XG2GhostCodecError.corruptedRLEStream
                }
                out.append(b)
                i += 1
            }
        }
        guard out.count == expectedOutputCount else {
            throw XG2GhostCodecError.corruptedRLEStream
        }
        return out
    }

    /// Streaming/proven-bound RFC 1950 zlib compressor (`deflate` + `compressBound`) supporting arbitrary entropy.
    private static func deflateCompressStream(_ input: [UInt8]) throws -> [UInt8] {
        guard !input.isEmpty else { return [] }
        guard let availIn = uInt(exactly: input.count) else {
            throw XG2GhostCodecError.compressionFailed
        }

        var strm = z_stream()
        let initRc = deflateInit_(&strm, Z_BEST_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initRc == Z_OK else {
            throw XG2GhostCodecError.compressionFailed
        }
        defer { _ = deflateEnd(&strm) }

        let maxOut = Int(compressBound(uLong(input.count)))
        guard let availOut = uInt(exactly: maxOut) else {
            throw XG2GhostCodecError.compressionFailed
        }
        var output = [UInt8](repeating: 0, count: maxOut)

        let rc: Int32 = input.withUnsafeBufferPointer { srcBuf in
            output.withUnsafeMutableBufferPointer { dstBuf in
                strm.next_in = UnsafeMutablePointer(mutating: srcBuf.baseAddress!)
                strm.avail_in = availIn
                strm.next_out = dstBuf.baseAddress!
                strm.avail_out = availOut
                return deflate(&strm, Z_FINISH)
            }
        }

        guard rc == Z_STREAM_END, strm.avail_in == 0 else {
            throw XG2GhostCodecError.compressionFailed
        }

        let produced = maxOut - Int(strm.avail_out)
        output.removeSubrange(produced..<output.count)
        return output
    }

    /// Strict RFC 1950 zlib decompressor (`inflate` with `Z_FINISH`) requiring:
    /// 1. `rc == Z_STREAM_END` (complete finalized stream + valid Adler-32; rejects truncated or overlong output),
    /// 2. `strm.avail_in == 0` (100% of compressed bytes consumed; rejects any trailing bytes),
    /// 3. `strm.avail_out == 0` (exact `expectedSize` decompressed bytes).
    private static func deflateDecompressStream(_ compressed: [UInt8], expectedSize: Int) throws -> [UInt8] {
        guard expectedSize > 0,
              !compressed.isEmpty,
              let availIn = uInt(exactly: compressed.count),
              let availOut = uInt(exactly: expectedSize)
        else {
            throw XG2GhostCodecError.decompressionFailed
        }

        var strm = z_stream()
        let initRc = inflateInit_(&strm, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initRc == Z_OK else {
            throw XG2GhostCodecError.decompressionFailed
        }
        defer { _ = inflateEnd(&strm) }

        var output = [UInt8](repeating: 0, count: expectedSize)

        let rc: Int32 = compressed.withUnsafeBufferPointer { srcBuf in
            output.withUnsafeMutableBufferPointer { dstBuf in
                strm.next_in = UnsafeMutablePointer(mutating: srcBuf.baseAddress!)
                strm.avail_in = availIn
                strm.next_out = dstBuf.baseAddress!
                strm.avail_out = availOut
                return inflate(&strm, Z_FINISH)
            }
        }

        guard rc == Z_STREAM_END, strm.avail_in == 0, strm.avail_out == 0 else {
            throw XG2GhostCodecError.decompressionFailed
        }

        return output
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func base64URLDecode(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 {
            return nil
        }
        if remainder != 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: base64)
    }

    private static func appendUInt32LE(_ value: UInt32, to bytes: inout [UInt8]) {
        let le = value.littleEndian
        bytes.append(UInt8(truncatingIfNeeded: le))
        bytes.append(UInt8(truncatingIfNeeded: le >> 8))
        bytes.append(UInt8(truncatingIfNeeded: le >> 16))
        bytes.append(UInt8(truncatingIfNeeded: le >> 24))
    }

    private static func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
