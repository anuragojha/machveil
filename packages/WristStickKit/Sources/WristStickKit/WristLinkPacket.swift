import Foundation

/// Protocol constants and CRC-16 helper for the 32-byte WristLink binary UDP wire protocol.
public enum WristLinkWire {
    /// 16-bit protocol magic `0x5753` (`'W' = 0x57` high byte, `'S' = 0x53` low byte).
    /// Stored in little-endian wire order like all multi-byte integers in WristLink, so offsets
    /// `0..1` on the wire are literally `[0x53, 0x57]`.
    public static let magic: UInt16 = 0x5753
    /// Current binary wire format version.
    public static let protocolVersion: UInt8 = 1
    /// Fixed byte size of every WristLink UDP datagram.
    public static let packetByteCount: Int = 32
    /// Bonjour UDP service type advertised by a WristLink host.
    public static let bonjourServiceType: String = "_xg2wrist._udp"

    public enum PacketKind: UInt8, Sendable {
        case control = 1
        case telemetry = 2
    }

    /// Control packet bit flags (`ControlPacket.flags`).
    public struct ControlFlags: OptionSet, Sendable, Equatable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let recoilImpulseFired = ControlFlags(rawValue: 1 << 0)
        public static let steerLocked        = ControlFlags(rawValue: 1 << 1)
        public static let driftLeft          = ControlFlags(rawValue: 1 << 2)
        public static let driftRight         = ControlFlags(rawValue: 1 << 3)
        public static let quickRaceRequested = ControlFlags(rawValue: 1 << 4)
    }

    /// Computes CRC-16/CCITT-FALSE (`poly = 0x1021`, `init = 0xFFFF`) over `bytes`.
    public static func crc16<S: Sequence>(_ bytes: S) -> UInt16 where S.Element == UInt8 {
        var crc: UInt16 = 0xFFFF
        for byte in bytes {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }
}

public enum WristLinkPacketError: Error, Sendable, Equatable {
    case invalidLength(Int)
    case invalidMagic(UInt16)
    case unsupportedVersion(UInt8)
    case unexpectedPacketKind(UInt8)
    case checksumMismatch(expected: UInt16, actual: UInt16)
}

/// Fixed 32-byte little-endian Watch -> Host control packet.
///
/// Byte layout (32 bytes total):
/// - `0..<2`:   `magic` (`0x5753`, UInt16 LE)
/// - `2`:       `version` (`1`, UInt8)
/// - `3`:       `kind` (`1` = control, UInt8)
/// - `4..<8`:   `sequence` (UInt32 LE)
/// - `8`:       `stickX` (`Int8`, `[-80, +80]`)
/// - `9`:       `stickY` (`Int8`, `[-80, +80]`)
/// - `10..<12`: `buttons` (`UInt16` LE)
/// - `12`:      `selectSlot` (`Int8`, `-1` unchanged, `0..7` weapon slot)
/// - `13`:      `flags` (`UInt8`)
/// - `14..<16`: `reserved0` (`UInt16` LE, zero)
/// - `16..<24`: `timestampMicros` (`UInt64` LE)
/// - `24..<30`: `reserved1` (6 zero bytes)
/// - `30..<32`: `crc16` (`UInt16` LE over bytes `0..<30`)
public struct ControlPacket: Sendable, Equatable {
    public static let byteSize = WristLinkWire.packetByteCount

    public var version: UInt8
    public var sequence: UInt32
    public var stickX: Int8
    public var stickY: Int8
    public var buttons: UInt16
    public var selectSlot: Int8
    public var flags: UInt8
    public var timestampMicros: UInt64

    public init(
        version: UInt8 = WristLinkWire.protocolVersion,
        sequence: UInt32,
        stickX: Int8,
        stickY: Int8 = 0,
        buttons: UInt16 = 0,
        selectSlot: Int8 = -1,
        flags: UInt8 = 0,
        timestampMicros: UInt64 = 0
    ) {
        self.version = version
        self.sequence = sequence
        self.stickX = stickX
        self.stickY = stickY
        self.buttons = buttons
        self.selectSlot = selectSlot
        self.flags = flags
        self.timestampMicros = timestampMicros
    }

    public func encode() -> Data {
        var bytes = [UInt8](repeating: 0, count: Self.byteSize)
        writeUInt16LE(WristLinkWire.magic, to: &bytes, at: 0)
        bytes[2] = version
        bytes[3] = WristLinkWire.PacketKind.control.rawValue
        writeUInt32LE(sequence, to: &bytes, at: 4)
        bytes[8] = UInt8(bitPattern: stickX)
        bytes[9] = UInt8(bitPattern: stickY)
        writeUInt16LE(buttons, to: &bytes, at: 10)
        bytes[12] = UInt8(bitPattern: selectSlot)
        bytes[13] = flags
        writeUInt16LE(0, to: &bytes, at: 14)
        writeUInt64LE(timestampMicros, to: &bytes, at: 16)
        let checksum = WristLinkWire.crc16(bytes[0..<30])
        writeUInt16LE(checksum, to: &bytes, at: 30)
        return Data(bytes)
    }

    public static func decode(from data: Data) throws -> ControlPacket {
        guard data.count == byteSize else {
            throw WristLinkPacketError.invalidLength(data.count)
        }
        let bytes = [UInt8](data)
        let magic = readUInt16LE(from: bytes, at: 0)
        guard magic == WristLinkWire.magic else {
            throw WristLinkPacketError.invalidMagic(magic)
        }
        let version = bytes[2]
        guard version == WristLinkWire.protocolVersion else {
            throw WristLinkPacketError.unsupportedVersion(version)
        }
        let kind = bytes[3]
        guard kind == WristLinkWire.PacketKind.control.rawValue else {
            throw WristLinkPacketError.unexpectedPacketKind(kind)
        }
        let expectedCRC = WristLinkWire.crc16(bytes[0..<30])
        let actualCRC = readUInt16LE(from: bytes, at: 30)
        guard expectedCRC == actualCRC else {
            throw WristLinkPacketError.checksumMismatch(expected: expectedCRC, actual: actualCRC)
        }

        return ControlPacket(
            version: version,
            sequence: readUInt32LE(from: bytes, at: 4),
            stickX: Int8(bitPattern: bytes[8]),
            stickY: Int8(bitPattern: bytes[9]),
            buttons: readUInt16LE(from: bytes, at: 10),
            selectSlot: Int8(bitPattern: bytes[12]),
            flags: bytes[13],
            timestampMicros: readUInt64LE(from: bytes, at: 16)
        )
    }
}

/// Fixed 32-byte little-endian Host -> Watch live telemetry packet.
///
/// Byte layout (32 bytes total):
/// - `0..<2`:   `magic` (`0x5753`, UInt16 LE)
/// - `2`:       `version` (`1`, UInt8)
/// - `3`:       `kind` (`2` = telemetry, UInt8)
/// - `4..<8`:   `sequence` (UInt32 LE)
/// - `8..<12`:  `speedMph` (`Float32` IEEE-754 LE)
/// - `12..<16`: `shieldNorm` (`Float32` IEEE-754 LE)
/// - `16..<20`: `energyNorm` (`Float32` IEEE-754 LE)
/// - `20..<24`: `pulseFlags` (`UInt32` LE)
/// - `24`:      `lap` (`UInt8`)
/// - `25`:      `totalLaps` (`UInt8`)
/// - `26`:      `position` (`UInt8`)
/// - `27`:      `isSupersonic` (`UInt8`, `0` or `1`)
/// - `28..<30`: `reserved` (`UInt16` LE, zero)
/// - `30..<32`: `crc16` (`UInt16` LE over bytes `0..<30`)
public struct TelemetryPacket: Sendable, Equatable {
    public static let byteSize = WristLinkWire.packetByteCount

    public var version: UInt8
    public var sequence: UInt32
    public var speedMph: Float32
    public var shieldNorm: Float32
    public var energyNorm: Float32
    public var pulseFlags: UInt32
    public var lap: UInt8
    public var totalLaps: UInt8
    public var position: UInt8
    public var isSupersonic: UInt8

    public var isSupersonicActive: Bool {
        isSupersonic != 0
    }

    public init(
        version: UInt8 = WristLinkWire.protocolVersion,
        sequence: UInt32,
        speedMph: Float32,
        shieldNorm: Float32,
        energyNorm: Float32,
        pulseFlags: UInt32 = 0,
        lap: UInt8 = 1,
        totalLaps: UInt8 = 3,
        position: UInt8 = 1,
        isSupersonic: UInt8 = 0
    ) {
        self.version = version
        self.sequence = sequence
        self.speedMph = speedMph
        self.shieldNorm = shieldNorm
        self.energyNorm = energyNorm
        self.pulseFlags = pulseFlags
        self.lap = lap
        self.totalLaps = totalLaps
        self.position = position
        self.isSupersonic = isSupersonic
    }

    public func encode() -> Data {
        var bytes = [UInt8](repeating: 0, count: Self.byteSize)
        writeUInt16LE(WristLinkWire.magic, to: &bytes, at: 0)
        bytes[2] = version
        bytes[3] = WristLinkWire.PacketKind.telemetry.rawValue
        writeUInt32LE(sequence, to: &bytes, at: 4)
        writeUInt32LE(speedMph.bitPattern, to: &bytes, at: 8)
        writeUInt32LE(shieldNorm.bitPattern, to: &bytes, at: 12)
        writeUInt32LE(energyNorm.bitPattern, to: &bytes, at: 16)
        writeUInt32LE(pulseFlags, to: &bytes, at: 20)
        bytes[24] = lap
        bytes[25] = totalLaps
        bytes[26] = position
        bytes[27] = isSupersonic
        writeUInt16LE(0, to: &bytes, at: 28)
        let checksum = WristLinkWire.crc16(bytes[0..<30])
        writeUInt16LE(checksum, to: &bytes, at: 30)
        return Data(bytes)
    }

    public static func decode(from data: Data) throws -> TelemetryPacket {
        guard data.count == byteSize else {
            throw WristLinkPacketError.invalidLength(data.count)
        }
        let bytes = [UInt8](data)
        let magic = readUInt16LE(from: bytes, at: 0)
        guard magic == WristLinkWire.magic else {
            throw WristLinkPacketError.invalidMagic(magic)
        }
        let version = bytes[2]
        guard version == WristLinkWire.protocolVersion else {
            throw WristLinkPacketError.unsupportedVersion(version)
        }
        let kind = bytes[3]
        guard kind == WristLinkWire.PacketKind.telemetry.rawValue else {
            throw WristLinkPacketError.unexpectedPacketKind(kind)
        }
        let expectedCRC = WristLinkWire.crc16(bytes[0..<30])
        let actualCRC = readUInt16LE(from: bytes, at: 30)
        guard expectedCRC == actualCRC else {
            throw WristLinkPacketError.checksumMismatch(expected: expectedCRC, actual: actualCRC)
        }

        return TelemetryPacket(
            version: version,
            sequence: readUInt32LE(from: bytes, at: 4),
            speedMph: Float32(bitPattern: readUInt32LE(from: bytes, at: 8)),
            shieldNorm: Float32(bitPattern: readUInt32LE(from: bytes, at: 12)),
            energyNorm: Float32(bitPattern: readUInt32LE(from: bytes, at: 16)),
            pulseFlags: readUInt32LE(from: bytes, at: 20),
            lap: bytes[24],
            totalLaps: bytes[25],
            position: bytes[26],
            isSupersonic: bytes[27]
        )
    }
}

@inline(__always)
private func writeUInt16LE(_ value: UInt16, to bytes: inout [UInt8], at offset: Int) {
    let le = value.littleEndian
    bytes[offset] = UInt8(truncatingIfNeeded: le)
    bytes[offset + 1] = UInt8(truncatingIfNeeded: le >> 8)
}

@inline(__always)
private func writeUInt32LE(_ value: UInt32, to bytes: inout [UInt8], at offset: Int) {
    let le = value.littleEndian
    bytes[offset] = UInt8(truncatingIfNeeded: le)
    bytes[offset + 1] = UInt8(truncatingIfNeeded: le >> 8)
    bytes[offset + 2] = UInt8(truncatingIfNeeded: le >> 16)
    bytes[offset + 3] = UInt8(truncatingIfNeeded: le >> 24)
}

@inline(__always)
private func writeUInt64LE(_ value: UInt64, to bytes: inout [UInt8], at offset: Int) {
    let le = value.littleEndian
    for i in 0..<8 {
        bytes[offset + i] = UInt8(truncatingIfNeeded: le >> (i * 8))
    }
}

@inline(__always)
private func readUInt16LE(from bytes: [UInt8], at offset: Int) -> UInt16 {
    UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
}

@inline(__always)
private func readUInt32LE(from bytes: [UInt8], at offset: Int) -> UInt32 {
    UInt32(bytes[offset])
        | (UInt32(bytes[offset + 1]) << 8)
        | (UInt32(bytes[offset + 2]) << 16)
        | (UInt32(bytes[offset + 3]) << 24)
}

@inline(__always)
private func readUInt64LE(from bytes: [UInt8], at offset: Int) -> UInt64 {
    var result: UInt64 = 0
    for i in 0..<8 {
        result |= UInt64(bytes[offset + i]) << (i * 8)
    }
    return result
}
