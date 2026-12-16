import Compression
import CoreGraphics
import CryptoKit
import DuoDeckKit
import Foundation
import Observation
import SwiftUI
import UIKit
import WristStickKit
import XG2AppleKit
import zlib

/// Neutral 20-category tactical ordinance descriptor mapping runtime pickup IDs (`0..30`) onto cockpit bays (`0..7`).
struct TacticalPickupDescriptor: Sendable, Equatable {
    let rawID: UInt8
    let displayName: String
    let shortCode: String
    let symbolName: String
    let bayIndex: Int

    static func descriptor(forRawID rawID: UInt8) -> TacticalPickupDescriptor? {
        switch rawID {
        case 0...3:
            return .init(rawID: rawID, displayName: "Arc Lobber", shortCode: "ARC", symbolName: "arrow.down.to.line.compact", bayIndex: 3)
        case 4...6:
            return .init(rawID: rawID, displayName: "Swarm Pod", shortCode: "SWM", symbolName: "sparkles", bayIndex: 4)
        case 7...11:
            return .init(rawID: rawID, displayName: "Guided Seeker", shortCode: "GSK", symbolName: "scope", bayIndex: 0)
        case 12...13:
            return .init(rawID: rawID, displayName: "AftPod", shortCode: "AFP", symbolName: "arrow.uturn.down.circle.fill", bayIndex: 3)
        case 14:
            return .init(rawID: rawID, displayName: "Barrier Matrix", shortCode: "BAR", symbolName: "shield.fill", bayIndex: 7)
        case 15...16:
            return .init(rawID: rawID, displayName: "Phase Shift", shortCode: "PHS", symbolName: "hurricane", bayIndex: 4)
        case 17:
            return .init(rawID: rawID, displayName: "Disruptor Wave", shortCode: "EMP", symbolName: "dot.radiowaves.left.and.right", bayIndex: 5)
        case 18:
            return .init(rawID: rawID, displayName: "Trip Charge", shortCode: "TRP", symbolName: "sensor.tag.radiowaves.forward.fill", bayIndex: 2)
        case 19:
            return .init(rawID: rawID, displayName: "Broadside Beam", shortCode: "BRD", symbolName: "rays", bayIndex: 6)
        case 20:
            return .init(rawID: rawID, displayName: "Thermal Wake", shortCode: "THM", symbolName: "flame.fill", bayIndex: 7)
        case 21:
            return .init(rawID: rawID, displayName: "Aegis Core", shortCode: "AEG", symbolName: "shield.checkered", bayIndex: 4)
        case 22:
            return .init(rawID: rawID, displayName: "Vapor Screen", shortCode: "VPR", symbolName: "cloud.fill", bayIndex: 5)
        case 23:
            return .init(rawID: rawID, displayName: "Apex Seeker", shortCode: "APX", symbolName: "paperplane.fill", bayIndex: 0)
        case 24:
            return .init(rawID: rawID, displayName: "Grid Charge", shortCode: "GRD", symbolName: "diamond.fill", bayIndex: 2)
        case 25:
            return .init(rawID: rawID, displayName: "Aft Bolt", shortCode: "AFB", symbolName: "bolt.horizontal.circle.fill", bayIndex: 3)
        case 26:
            return .init(rawID: rawID, displayName: "Forward Beacon", shortCode: "BCN", symbolName: "light.max", bayIndex: 6)
        case 27:
            return .init(rawID: rawID, displayName: "Flash Counter", shortCode: "FLS", symbolName: "sun.max.fill", bayIndex: 7)
        case 28:
            return .init(rawID: rawID, displayName: "Cloak Field", shortCode: "CLK", symbolName: "eye.slash.fill", bayIndex: 7)
        case 29:
            return .init(rawID: rawID, displayName: "Flux Charge", shortCode: "FLX", symbolName: "smallcircle.filled.circle.fill", bayIndex: 2)
        case 30:
            return .init(rawID: rawID, displayName: "Kinetic Driver", shortCode: "KIN", symbolName: "bolt.horizontal.fill", bayIndex: 1)
        default:
            return nil
        }
    }
}

/// Bounded zlib-compressed 3D world-pose trajectory serializer for `xg2://ghost/v1?...&p=<base64url>` Lap Ghost links.
/// Preserves the recorded rider's exact independent 3D track trajectory across devices while remaining 100% compatible
/// with `XG2GhostCodec.decode(from:)`.
enum XG2GhostWorldTrajectoryCodec {
    static let queryParameterName = "p"
    static let maxPoseCount = 18_000
    static let maxCompressedBytes = 131_072
    private static let headerBytes = 12
    private static let bytesPerPose = 18 // 3 x Int32 delta pos (0.05 unit) + 6 x Int8 fwd/up
    private static let magic: [UInt8] = [0x58, 0x47, 0x32, 0x50] // "XG2P"

    static func attachWorldTrajectory(
        poses: [XG2BikeWorldPose],
        trackID: UInt8,
        baseStep60Hz: UInt8 = 2,
        anchoredAtStartLine: Bool = true,
        to baseURL: URL
    ) -> URL? {
        guard !poses.isEmpty,
              let components = URLComponents(string: baseURL.absoluteString)
        else {
            return nil
        }

        let flags: UInt8 = anchoredAtStartLine ? 1 : 0
        // Try 30 Hz (step=2), falling back to 15 Hz (step=4), 10 Hz (step=6), or 7.5 Hz (step=8) WITHOUT truncating the lap
        for strideFactor in [1, 2, 3, 4] {
            let sampled: [XG2BikeWorldPose]
            if strideFactor == 1 {
                guard poses.count <= maxPoseCount else { continue }
                sampled = poses
            } else {
                let candidateCount = (poses.count + strideFactor - 1) / strideFactor
                guard candidateCount <= maxPoseCount else { continue }
                sampled = stride(from: 0, to: poses.count, by: strideFactor).map { poses[$0] }
            }
            let effStep = UInt8(min(255, Int(baseStep60Hz) * strideFactor))
            guard let encodedParam = encodePoses(sampled, trackID: trackID, step60Hz: effStep, flags: flags) else {
                continue
            }
            var items = (components.queryItems ?? []).filter { $0.name != queryParameterName }
            items.append(URLQueryItem(name: queryParameterName, value: encodedParam))
            var candidate = components
            candidate.queryItems = items
            if let finalURL = candidate.url,
               finalURL.absoluteString.utf8.count <= XG2GhostCodec.maxEncodedURLLength {
                return finalURL
            }
        }
        return nil
    }

    enum ExtractionResult {
        case absent
        case valid(poses: [XG2BikeWorldPose], step60Hz: UInt32, anchoredAtStartLine: Bool)
        case invalid(reason: String)
    }

    static func extractWorldTrajectory(
        from url: URL,
        expectedRecording: XG2GhostRecording
    ) -> ExtractionResult {
        guard url.absoluteString.utf8.count <= XG2GhostCodec.maxEncodedURLLength,
              let components = URLComponents(string: url.absoluteString)
        else {
            return .invalid(reason: "Malformed or oversized Ghost Challenge link.")
        }
        let matchingItems = (components.queryItems ?? []).filter { $0.name == queryParameterName }
        if matchingItems.isEmpty {
            return .absent
        }
        guard matchingItems.count == 1,
              let param = matchingItems[0].value,
              !param.isEmpty
        else {
            return .invalid(reason: "Corrupted or empty 3D trajectory parameter in Ghost Challenge link.")
        }
        guard expectedRecording.bestLapMillis > 0,
              (1...60).contains(expectedRecording.tickRateHz),
              !expectedRecording.ticks.isEmpty
        else {
            return .invalid(reason: "3D Lap Ghost trajectory attached to a non-lap or invalid Ghost Challenge recording.")
        }
        let maxB64 = ((maxCompressedBytes + 2) / 3) * 4
        guard param.utf8.count <= maxB64,
              let compressed = base64URLDecode(param),
              compressed.count >= headerBytes + 4,
              compressed.count <= maxCompressedBytes
        else {
            return .invalid(reason: "Corrupted 3D trajectory payload in Ghost Challenge link.")
        }

        let bytes = [UInt8](compressed)
        guard Array(bytes[0..<4]) == magic,
              bytes[4] == 1,
              bytes[5] == expectedRecording.trackID
        else {
            return .invalid(reason: "3D trajectory header or track mismatch in Ghost Challenge link.")
        }
        let step60Hz = UInt32(bytes[6])
        let flags = bytes[7]
        guard [1, 2, 4, 6, 8].contains(step60Hz), flags == 1 else {
            return .invalid(reason: "Unsupported or unanchored 3D trajectory in Lap Ghost Challenge link.")
        }
        let count = Int(readU32LE(bytes, at: 8))
        guard count > 0, count <= maxPoseCount else {
            return .invalid(reason: "Invalid 3D trajectory pose count in Ghost Challenge link.")
        }

        // Verify trajectory duration matches both the pad-tick stream and official bestLapMillis within 1-2 sampling steps
        let trajectorySpan60Hz = max(0, count - 1) * Int(step60Hz)
        let padSpan60Hz = Int(
            (Double(max(0, expectedRecording.ticks.count - 1)) * 60.0 / Double(expectedRecording.tickRateHz)).rounded()
        )
        let officialLapTicks60Hz = Int((UInt64(expectedRecording.bestLapMillis) * 60 + 500) / 1000)
        let tolerance60Hz = max(Int(step60Hz) * 2, 6)
        guard abs(trajectorySpan60Hz - padSpan60Hz) <= tolerance60Hz,
              abs(trajectorySpan60Hz - officialLapTicks60Hz) <= tolerance60Hz
        else {
            return .invalid(reason: "Truncated or mismatched 3D trajectory duration in Ghost Challenge link.")
        }
        let expectedCRC = readU32LE(bytes, at: 12)
        let expectedRawBytes = count * bytesPerPose
        let deflatedSlice = Array(bytes[(headerBytes + 4)..<bytes.count])
        guard let rawPayload = zlibInflateExact(deflatedSlice, expectedLength: expectedRawBytes) else {
            return .invalid(reason: "Decompression failed for 3D trajectory in Ghost Challenge link.")
        }

        var crcInput = Array(bytes[0..<headerBytes])
        crcInput.append(contentsOf: rawPayload)
        guard computeCRC32(crcInput) == expectedCRC else {
            return .invalid(reason: "Checksum mismatch in Ghost Challenge 3D trajectory.")
        }

        var poses: [XG2BikeWorldPose] = []
        poses.reserveCapacity(count)
        var qx: Int32 = 0
        var qy: Int32 = 0
        var qz: Int32 = 0
        let posSectionBytes = count * 12

        for i in 0..<count {
            let dx = Int32(bitPattern: readU32LE(rawPayload, at: i * 4))
            let dy = Int32(bitPattern: readU32LE(rawPayload, at: count * 4 + i * 4))
            let dz = Int32(bitPattern: readU32LE(rawPayload, at: count * 8 + i * 4))
            qx &+= dx
            qy &+= dy
            qz &+= dz

            let orientBase = posSectionBytes + i * 6
            var fx = Float(Int8(bitPattern: rawPayload[orientBase + 0])) / 127.0
            var fy = Float(Int8(bitPattern: rawPayload[orientBase + 1])) / 127.0
            var fz = Float(Int8(bitPattern: rawPayload[orientBase + 2])) / 127.0
            let fLen = (fx * fx + fy * fy + fz * fz).squareRoot()
            if fLen > 1e-4 {
                fx /= fLen; fy /= fLen; fz /= fLen
            } else {
                fx = 0; fy = 0; fz = 1
            }

            var ux = Float(Int8(bitPattern: rawPayload[orientBase + 3])) / 127.0
            var uy = Float(Int8(bitPattern: rawPayload[orientBase + 4])) / 127.0
            var uz = Float(Int8(bitPattern: rawPayload[orientBase + 5])) / 127.0
            let uLen = (ux * ux + uy * uy + uz * uz).squareRoot()
            if uLen > 1e-4 {
                ux /= uLen; uy /= uLen; uz /= uLen
            } else {
                ux = 0; uy = 1; uz = 0
            }

            var p = XG2BikeWorldPose()
            p.pos_x = Float(qx) * 0.05
            p.pos_y = Float(qy) * 0.05
            p.pos_z = Float(qz) * 0.05
            p.fwd_x = fx; p.fwd_y = fy; p.fwd_z = fz
            p.up_x = ux;  p.up_y = uy;  p.up_z = uz
            p.race_clock_ticks = UInt32(i) * step60Hz
            p.bike_id = expectedRecording.bikeID
            p.track_id = expectedRecording.trackID
            p.in_race = true
            p.active = p.pos_x.isFinite && p.pos_y.isFinite && p.pos_z.isFinite
            guard p.active else {
                return .invalid(reason: "Non-finite world coordinates in Ghost Challenge 3D trajectory.")
            }
            poses.append(p)
        }
        return .valid(poses: poses, step60Hz: step60Hz, anchoredAtStartLine: (flags & 1) != 0)
    }

    private static func encodePoses(_ poses: [XG2BikeWorldPose], trackID: UInt8, step60Hz: UInt8, flags: UInt8) -> String? {
        guard !poses.isEmpty, poses.count <= maxPoseCount else { return nil }
        let count = poses.count
        var rawPayload = [UInt8](repeating: 0, count: count * bytesPerPose)
        var prevX: Int32 = 0
        var prevY: Int32 = 0
        var prevZ: Int32 = 0
        let posSectionBytes = count * 12

        for (i, p) in poses.enumerated() {
            guard p.pos_x.isFinite, p.pos_y.isFinite, p.pos_z.isFinite else { return nil }
            let qx = Int32(clamping: Int64((Double(p.pos_x) * 20.0).rounded()))
            let qy = Int32(clamping: Int64((Double(p.pos_y) * 20.0).rounded()))
            let qz = Int32(clamping: Int64((Double(p.pos_z) * 20.0).rounded()))
            let dx = qx &- prevX
            let dy = qy &- prevY
            let dz = qz &- prevZ
            prevX = qx; prevY = qy; prevZ = qz

            writeU32LE(UInt32(bitPattern: dx), into: &rawPayload, at: i * 4)
            writeU32LE(UInt32(bitPattern: dy), into: &rawPayload, at: count * 4 + i * 4)
            writeU32LE(UInt32(bitPattern: dz), into: &rawPayload, at: count * 8 + i * 4)

            let ob = posSectionBytes + i * 6
            rawPayload[ob + 0] = UInt8(bitPattern: quantizeUnit(p.fwd_x))
            rawPayload[ob + 1] = UInt8(bitPattern: quantizeUnit(p.fwd_y))
            rawPayload[ob + 2] = UInt8(bitPattern: quantizeUnit(p.fwd_z))
            rawPayload[ob + 3] = UInt8(bitPattern: quantizeUnit(p.up_x))
            rawPayload[ob + 4] = UInt8(bitPattern: quantizeUnit(p.up_y))
            rawPayload[ob + 5] = UInt8(bitPattern: quantizeUnit(p.up_z))
        }

        var header: [UInt8] = []
        header.reserveCapacity(headerBytes)
        header.append(contentsOf: magic)
        header.append(1)
        header.append(trackID)
        header.append(step60Hz)
        header.append(flags)
        appendU32LE(UInt32(count), to: &header)

        var crcInput = header
        crcInput.append(contentsOf: rawPayload)
        let crc = computeCRC32(crcInput)

        guard let deflated = zlibDeflate(rawPayload),
              headerBytes + 4 + deflated.count <= maxCompressedBytes
        else {
            return nil
        }

        var packet = header
        appendU32LE(crc, to: &packet)
        packet.append(contentsOf: deflated)
        return base64URLEncode(Data(packet))
    }

    private static func quantizeUnit(_ v: Float) -> Int8 {
        guard v.isFinite else { return 0 }
        let clamped = min(1.0, max(-1.0, Double(v)))
        return Int8(clamping: Int((clamped * 127.0).rounded()))
    }

    private static func computeCRC32(_ bytes: [UInt8]) -> UInt32 {
        bytes.withUnsafeBufferPointer { ptr in
            UInt32(zlib.crc32(0, ptr.baseAddress, uInt(ptr.count)))
        }
    }

    private static func zlibDeflate(_ input: [UInt8]) -> [UInt8]? {
        guard !input.isEmpty else { return nil }
        return input.withUnsafeBufferPointer { srcPtr in
            guard let srcBase = srcPtr.baseAddress else { return nil }
            let cap = input.count + 512
            var dst = [UInt8](repeating: 0, count: cap)
            let written = dst.withUnsafeMutableBufferPointer { dstPtr -> Int in
                guard let dstBase = dstPtr.baseAddress else { return 0 }
                return compression_encode_buffer(dstBase, cap, srcBase, input.count, nil, COMPRESSION_ZLIB)
            }
            guard written > 0 else { return nil }
            return Array(dst.prefix(written))
        }
    }

    private static func zlibInflateExact(_ compressed: [UInt8], expectedLength: Int) -> [UInt8]? {
        guard !compressed.isEmpty, expectedLength > 0, expectedLength <= maxPoseCount * bytesPerPose else {
            return nil
        }
        // Allocate expectedLength + 1 sentinel byte so overlong streams are detected and rejected
        var dst = [UInt8](repeating: 0, count: expectedLength + 1)
        let decoded = compressed.withUnsafeBufferPointer { srcPtr -> Int in
            guard let srcBase = srcPtr.baseAddress else { return 0 }
            return dst.withUnsafeMutableBufferPointer { dstPtr -> Int in
                guard let dstBase = dstPtr.baseAddress else { return 0 }
                return compression_decode_buffer(dstBase, expectedLength + 1, srcBase, compressed.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded == expectedLength else { return nil }
        dst.removeLast()
        return dst
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func base64URLDecode(_ str: String) -> Data? {
        var b64 = str
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 {
            b64.append(String(repeating: "=", count: 4 - rem))
        }
        return Data(base64Encoded: b64)
    }

    private static func readU32LE(_ bytes: [UInt8], at off: Int) -> UInt32 {
        UInt32(bytes[off])
            | (UInt32(bytes[off + 1]) << 8)
            | (UInt32(bytes[off + 2]) << 16)
            | (UInt32(bytes[off + 3]) << 24)
    }

    private static func writeU32LE(_ val: UInt32, into buf: inout [UInt8], at off: Int) {
        buf[off + 0] = UInt8(truncatingIfNeeded: val)
        buf[off + 1] = UInt8(truncatingIfNeeded: val >> 8)
        buf[off + 2] = UInt8(truncatingIfNeeded: val >> 16)
        buf[off + 3] = UInt8(truncatingIfNeeded: val >> 24)
    }

    private static func appendU32LE(_ val: UInt32, to buf: inout [UInt8]) {
        buf.append(UInt8(truncatingIfNeeded: val))
        buf.append(UInt8(truncatingIfNeeded: val >> 8))
        buf.append(UInt8(truncatingIfNeeded: val >> 16))
        buf.append(UInt8(truncatingIfNeeded: val >> 24))
    }
}

/// Canonical 64-bit gameplay button contract used uniformly across Touch, Local Cruise, CoreMotion Tilt/Recoil, WristStick Watch packets, and Pace Ghost ticks.
enum XG2GameplayInputMapping {
    /// Main turbine throttle ("Accelerate" = `Z = 0x2000`).
    static let turbineGas: XG2ControllerButtons = .z
    /// Primary twin pulse laser fire & menu confirm (`A = 0x8000`).
    static let twinLaserAndConfirm: XG2ControllerButtons = .a
    /// Armed secondary pick-up ordinance fire ("Use Pick-Up" = `C-Right = 0x0001`).
    static let armedOrdinanceFire: XG2ControllerButtons = .cRight
    /// Stock mechanical brake & menu back / name-editor delete ("Brake" = `B = 0x4000`).
    static let brakeAndBack: XG2ControllerButtons = .b
    /// Aerodynamic air-brake / quick turn ("Quick Turn" = `R = 0x0010`).
    static let driftSlide: XG2ControllerButtons = .r
    /// Super Nitro boost ("Nitro" = `C-Down = 0x0004`).
    static let superNitro: XG2ControllerButtons = .cDown

    /// Normalizes canonical `WatchMotionController` wire button masks (`Z`=auto-throttle, `A`=laser, `C-Right`=pick-up, `R`=drift),
    /// gating continuous `Z` auto-throttle to active racing / grid countdown so menus are unaffected.
    static func translateWatchWireButtons(_ rawWatchMask: UInt16, phase: XG2Phase) -> XG2ControllerButtons {
        let passthroughMask = rawWatchMask & ~UInt16(0x2000)
        var out = XG2ControllerButtons(rawValue: passthroughMask)
        if (rawWatchMask & 0x2000) != 0 && (phase == .racing || phase == .countdown) {
            out.insert(turbineGas)
        }
        return out
    }
}

/// Identifiable wrapper for presenting a shareable `xg2://ghost/v1?...` Ghost Challenge URL.
struct SharedGhostChallengeLink: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let summary: String
}

@Observable
@MainActor
final class DuoGameSessionController {
    /// Expected USA big-endian `.z64` SHA-256 digest (12,582,912 bytes).
    nonisolated static let expectedUSAROMSHA256 =
        "0b5d9904cf45a92396396308506da0ae258afe44a902c96e50d0ff4969c67500"
    nonisolated static let canonicalROMByteCount = 12_582_912
    nonisolated static let maxAllowedImportBytes = 32 * 1024 * 1024
    nonisolated static let minAllowedZipBytes = 64 * 1024
    nonisolated static let minAllowedRawROMBytes = 4 * 1024 * 1024
    nonisolated static let supportedROMExtensions: Set<String> = ["z64", "n64", "v64", "zip"]

    let simulationController: HingeSimulationController

    private(set) var isROMInstalled: Bool = false
    private(set) var isImportingROM: Bool = false
    private(set) var isEngineRunning: Bool = false
    private(set) var romValidationError: String?
    private(set) var currentLayoutMetrics: DuoLayoutMetrics?
    private(set) var prefersTwoPlayerTabletop: Bool = false
    private(set) var activeRaceHumanPlayerCount: Int = 0
    private(set) var wristLinkError: String?

    var isTwoPlayerTabletopActive: Bool {
        currentLayoutMetrics?.posture == .tabletopTwoPlayerFaceToFace
    }

    var isSoloRaceActiveInTabletop: Bool {
        isTwoPlayerTabletopActive && activeRaceHumanPlayerCount == 1
    }

    private(set) var telemetry: XG2LiveTelemetry = .init(
        phase: .bootOrAttract,
        speedMph: 0,
        isSupersonic: false,
        shieldNorm: 1.0,
        weaponEnergyNorm: 1.0,
        nitrosRemaining: 3,
        currentLap: 1,
        totalLaps: 1,
        racePosition: 1
    )
    private(set) var rearMirrorImage: CGImage?
    private(set) var tabletopRearMirrorImageP2: CGImage?
    private(set) var tabletopRearWindowVisible: [Bool] = [false, false]
    private(set) var armedTacticalPickup: TacticalPickupDescriptor?
    private(set) var isTiltSteeringEnabled: Bool = false
    private(set) var isCruiseThrottleLocked: Bool = false
    private(set) var isWatchConnected: Bool = false
    private(set) var pendingWatchPairingCandidate: WatchPairingCandidate?
    private(set) var dialogWatchPairingCandidate: WatchPairingCandidate?
    private(set) var pairedWatchDisplayHost: String?
    var isPresentingWatchPairDialog: Bool = false
    static let maxSupportedStockLaps: UInt8 = 7 // Matches stock s32 f2B0[7] per-lap array in 800F3938.c:11,132

    private(set) var isGhostHologramArmed: Bool = false
    private(set) var ghostStatusBadge: String?
    var pendingShareGhostLink: SharedGhostChallengeLink?
    var ghostShareErrorMessage: String?

    private var hasSavedPostureBeforeTabletop: Bool = false
    private var savedPostureBeforeTabletop: DuoPosture?
    private var hingeAngleAtTemporaryTabletopEntry: Double?
    private let launchedWithSimulatedPosture: Bool
    private var currentHardwareHasDivisionRegion: Bool = false
    private var observedHardwareHingeStatus: DuoHingeStatus = .unknown
    private var observedHardwareHingeAngleRadians: Double?

    // Touch controller state for Player 1 (index 0) and Player 2 (index 1)
    private var touchSteerNorm: [Double] = [0.0, 0.0]
    private var touchPitchNorm: [Double] = [0.0, 0.0]
    private var heldButtons: [XG2ControllerButtons] = [[], []]
    private var pulseButtonsFramesRemaining: [[UInt16: Int]] = [[:], [:]]
    private var pendingWeaponSlotSelect: [Int8] = [-1, -1]
    private var hasEverSentTouchInput: [Bool] = [false, false]

    // iPhone CoreMotion tilt state
    private let motionSource = CoreMotionSource(sampleRateHz: 100.0)
    private let motionLock = NSLock()
    @ObservationIgnored private nonisolated(unsafe) var motionFilter = MotionSteeringFilter()
    @ObservationIgnored private nonisolated(unsafe) var recoilDetector = RecoilImpulseDetector()
    @ObservationIgnored private nonisolated(unsafe) var latestTiltOutput: SteeringOutput = .neutral
    @ObservationIgnored private nonisolated(unsafe) var pendingRecoilShotFrames: Int = 0

    // Paired Apple Watch (_xg2wrist._udp) state (connection-pinned peer pairing + epoch-guarded revocation)
    private let wristLinkHost: PeerScopedWristLinkHost
    private let watchLock = NSLock()
    @ObservationIgnored private nonisolated(unsafe) var latestWatchPacket: ControlPacket?
    @ObservationIgnored private nonisolated(unsafe) var latestWatchPacketTime: TimeInterval = 0
    @ObservationIgnored private nonisolated(unsafe) var watchPairingEpoch: UInt64 = 0
    @ObservationIgnored private nonisolated(unsafe) var isWatchPairingActive: Bool = false

    // Haptics
    private var hapticsPlanner = Mach1HapticsEngine()
    private let hapticsDriver = Mach1CoreHapticsDriver()
    private var nextHapticsRecoveryUptime: TimeInterval = 0

    // Ghost recording & replay state (captured deterministically on the XG2 physics thread per completed step)
    private var activeRaceInstanceID: UInt32?
    private var lastProcessedTickFrameSeq: UInt32?
    private var lastProcessedSimClock60Hz: UInt32?
    private var currentLapTicks: [XG2GhostPadTick] = []
    private var currentLapPoses: [XG2BikeWorldPose] = []
    private var currentLapTruncated: Bool = false
    private var currentLapDroppedSamples: Bool = false
    private var lastInvalidatedCompletedLapReason: String?
    private var activeLapStartClock60Hz: UInt32?
    private var nextGhostSampleClock60Hz: UInt32?

    private var bestRunLapTicks: [XG2GhostPadTick] = []
    private var bestRunLapPoses: [XG2BikeWorldPose] = []
    private var bestRunLapMeta: (trackID: UInt8, bikeID: UInt8, laps: UInt8)?
    private var bestCompletedLapMillis: UInt32?

    private var savedGhostRecording: XG2GhostRecording?
    private var savedGhostPoses: [XG2BikeWorldPose] = []
    private var savedGhostPoseStep60Hz: UInt32 = 2
    private var savedGhostPosesTrackID: UInt8?
    private var savedGhostPosesAnchoredAtStartLine: Bool = true
    private var isSavedGhostPaceSynthetic: Bool = true
    private var ghostReplayTickIndex: Int = 0
    private var ghostReplayStartClock60Hz: UInt32?

    private var isSceneActive: Bool = true
    private var frameLoopTask: Task<Void, Never>?
    private var tickDivider: UInt64 = 0
    private var nextWatchTelemetryWireSeq: UInt32 = 0
    private var pendingWatchPulseFlags: UInt32 = 0
    private var didTriggerEnvAutoRace = false
    private var frontendMenuStableTicks: Int = 0
    private var nextWatchQuickRaceOriginToken: UInt64 = 0
    private var unacceptedQuickRaceRequest: (trackID: UInt8, bikeID: UInt8, laps: UInt8, watchEpoch: UInt64?, originToken: UInt64)?
    private var activeWatchQuickRaceToken: (epoch: UInt64, originToken: UInt64)?
    private var awaitingQuickRaceBootSkip = false
    private var watchPendingCruiseRestore: (epoch: UInt64, originToken: UInt64, previousLock: Bool)?
    private var isWristLinkListenerAlive: Bool = false
    private var isWristLinkStartInFlight: Bool = false

    private static var neutralInactivePad: XG2ExternalPad {
        XG2ExternalPad(
            stick_x: 0,
            stick_y: 0,
            buttons: 0,
            select_slot: -1,
            active: 0,
            reserved: 0
        )
    }

    init() {
        let env = ProcessInfo.processInfo.environment
        let args = ProcessInfo.processInfo.arguments
        let sim = HingeSimulationController(environment: env, arguments: args)
        self.simulationController = sim
        self.launchedWithSimulatedPosture = (sim.simulatedPosture != nil)
        self.wristLinkHost = PeerScopedWristLinkHost()
        self.prefersTwoPlayerTabletop = sim.prefersTwoPlayerTabletop
            || (sim.simulatedPosture == .tabletopTwoPlayerFaceToFace)

        if env["XG2_AUTO_CRUISE"] == "1" {
            self.isCruiseThrottleLocked = true
            self.hasEverSentTouchInput[0] = true
        }
        if env["XG2_DEMO_GHOST"] == "1" {
            self.isGhostHologramArmed = true
            self.ghostStatusBadge = "PACE"
        }

        checkExistingROMAndBootIfPresent()
    }

    // MARK: - Paths & Async Canonical ROM Validation

    nonisolated static var documentsDirectoryURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    nonisolated static var canonicalROMURL: URL {
        documentsDirectoryURL.appendingPathComponent("baserom.us.z64", isDirectory: false)
    }

    var documentsDirectoryURL: URL { Self.documentsDirectoryURL }
    var canonicalROMURL: URL { Self.canonicalROMURL }

    func checkExistingROMAndBootIfPresent() {
        let romURL = canonicalROMURL
        guard FileManager.default.fileExists(atPath: romURL.path) else {
            isROMInstalled = false
            return
        }
        if Self.matchesOfficialZ64FastPath(at: romURL) {
            romValidationError = nil
            isROMInstalled = true
            bootEngineIfNeeded()
            return
        }
        // Normalize any pre-placed .v64/.n64/.zip at baserom.us.z64 off the main actor
        importROM(from: romURL)
    }

    /// Coordinates, size-bounds, validates, and normalizes `.z64` / `.n64` / `.v64` / `.zip` ROMs off `@MainActor`.
    func importROM(from externalURL: URL) {
        guard !isImportingROM else { return }
        isImportingROM = true
        romValidationError = nil

        let docsURL = documentsDirectoryURL
        let destZ64URL = canonicalROMURL

        Task.detached(priority: .userInitiated) {
            let result = Self.performBoundedImport(
                from: externalURL,
                documentsDirectory: docsURL,
                destinationZ64URL: destZ64URL
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isImportingROM = false
                switch result {
                case .success:
                    self.romValidationError = nil
                    self.isROMInstalled = true
                    self.bootEngineIfNeeded()
                case .failure(let message):
                    self.romValidationError = message
                }
            }
        }
    }

    private enum ROMImportOutcome: Sendable {
        case success
        case failure(String)
    }

    nonisolated private static func matchesOfficialZ64FastPath(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sz = attrs[.size] as? NSNumber,
              sz.intValue == canonicalROMByteCount,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count == canonicalROMByteCount
        else {
            return false
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return digest == expectedUSAROMSHA256
    }

    nonisolated private static func performBoundedImport(
        from externalURL: URL,
        documentsDirectory: URL,
        destinationZ64URL: URL
    ) -> ROMImportOutcome {
        let accessedSecurityScope = externalURL.startAccessingSecurityScopedResource()
        defer {
            if accessedSecurityScope {
                externalURL.stopAccessingSecurityScopedResource()
            }
        }

        let ext = externalURL.pathExtension.lowercased()
        if !ext.isEmpty && !supportedROMExtensions.contains(ext) {
            return .failure("Unsupported file type (.\(ext)). Select a .z64, .n64, .v64, or .zip ROM.")
        }

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: documentsDirectory, withIntermediateDirectories: true)
        } catch {
            return .failure("Could not prepare Documents folder: \(error.localizedDescription)")
        }

        let stagingSuffix = (ext == "zip") ? "zip" : "rom"
        let stagingURL = documentsDirectory.appendingPathComponent(".importing-\(UUID().uuidString).\(stagingSuffix)")
        defer {
            try? fm.removeItem(at: stagingURL)
        }

        // Coordinate provider read and enforce type/size bounds BEFORE copying into app container
        var coordError: NSError?
        var copyOutcome: Result<Int, Error>?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: externalURL, options: .withoutChanges, error: &coordError) { coordinatedURL in
            copyOutcome = Result {
                let resourceVals = try coordinatedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if resourceVals.isRegularFile == false {
                    throw NSError(
                        domain: "com.machveil.import",
                        code: 10,
                        userInfo: [NSLocalizedDescriptionKey: "Selection is not a regular ROM file."]
                    )
                }
                let isZipExt = coordinatedURL.pathExtension.lowercased() == "zip" || ext == "zip"
                let minBytes = isZipExt ? minAllowedZipBytes : minAllowedRawROMBytes
                if let knownSize = resourceVals.fileSize {
                    if knownSize < minBytes {
                        throw NSError(
                            domain: "com.machveil.import",
                            code: 11,
                            userInfo: [NSLocalizedDescriptionKey: "Selected file is too small to contain a valid 12 MB ROM image."]
                        )
                    }
                    if knownSize > maxAllowedImportBytes {
                        throw NSError(
                            domain: "com.machveil.import",
                            code: 12,
                            userInfo: [NSLocalizedDescriptionKey: "Selected file exceeds the 32 MB N64 ROM limit."]
                        )
                    }
                }

                let readHandle = try FileHandle(forReadingFrom: coordinatedURL)
                defer { try? readHandle.close() }

                fm.createFile(atPath: stagingURL.path, contents: nil)
                let writeHandle = try FileHandle(forWritingTo: stagingURL)
                defer { try? writeHandle.close() }

                var totalCopied = 0
                var headerPrefix = Data()
                var hasher = SHA256()

                while true {
                    let chunk = try readHandle.read(upToCount: 64 * 1024) ?? Data()
                    if chunk.isEmpty { break }
                    totalCopied += chunk.count
                    if totalCopied > maxAllowedImportBytes {
                        throw NSError(
                            domain: "com.machveil.import",
                            code: 13,
                            userInfo: [NSLocalizedDescriptionKey: "Selected file exceeds the 32 MB N64 ROM limit."]
                        )
                    }
                    if headerPrefix.count < 4 {
                        headerPrefix.append(chunk.prefix(4 - headerPrefix.count))
                    }
                    hasher.update(data: chunk)
                    try writeHandle.write(contentsOf: chunk)
                }

                guard headerPrefix.count >= 4 else {
                    throw NSError(
                        domain: "com.machveil.import",
                        code: 14,
                        userInfo: [NSLocalizedDescriptionKey: "Selected file is empty."]
                    )
                }

                let isZipMagic = (headerPrefix[0] == 0x50 && headerPrefix[1] == 0x4B &&
                                  headerPrefix[2] == 0x03 && headerPrefix[3] == 0x04)
                let magicBE = (UInt32(headerPrefix[0]) << 24)
                    | (UInt32(headerPrefix[1]) << 16)
                    | (UInt32(headerPrefix[2]) << 8)
                    | UInt32(headerPrefix[3])
                let isN64Magic = (magicBE == 0x8037_1240) || (magicBE == 0x3780_4012) || (magicBE == 0x4012_3780)

                if !isZipMagic && !isN64Magic {
                    throw NSError(
                        domain: "com.machveil.import",
                        code: 15,
                        userInfo: [NSLocalizedDescriptionKey: "Unrecognized N64 ROM or ZIP header."]
                    )
                }
                let effectiveMin = isZipMagic ? minAllowedZipBytes : minAllowedRawROMBytes
                if totalCopied < effectiveMin {
                    throw NSError(
                        domain: "com.machveil.import",
                        code: 16,
                        userInfo: [NSLocalizedDescriptionKey: "Selected file is too small to be a valid 12 MB ROM image."]
                    )
                }

                // Fast-path: already exact canonical big-endian USA .z64 SHA-256
                let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                if !isZipMagic && totalCopied == canonicalROMByteCount && digestHex == expectedUSAROMSHA256 {
                    try writeHandle.synchronize()
                    if externalURL.standardizedFileURL != destinationZ64URL.standardizedFileURL {
                        if fm.fileExists(atPath: destinationZ64URL.path) {
                            _ = try fm.replaceItemAt(destinationZ64URL, withItemAt: stagingURL)
                        } else {
                            try fm.moveItem(at: stagingURL, to: destinationZ64URL)
                        }
                    }
                    return -1 // sentinel meaning canonical fast-path already installed
                }

                return isZipMagic ? 1 : 0
            }
        }

        if let coordError {
            return .failure("Could not access selected file: \(coordError.localizedDescription)")
        }
        guard let copyOutcome else {
            return .failure("File import did not complete.")
        }

        let zipFlag: Int
        switch copyOutcome {
        case .success(let flag):
            if flag == -1 {
                return .success
            }
            zipFlag = flag
        case .failure(let err):
            return .failure(err.localizedDescription)
        }

        // Ensure .zip magic carries a .zip filename before calling Xg2CheckRom (which checks IsZipName(path))
        var validationSourceURL = stagingURL
        if zipFlag == 1 && stagingURL.pathExtension.lowercased() != "zip" {
            let renamedZip = documentsDirectory.appendingPathComponent(".importing-\(UUID().uuidString).zip")
            do {
                try fm.moveItem(at: stagingURL, to: renamedZip)
                validationSourceURL = renamedZip
            } catch {
                return .failure("Could not stage ZIP archive: \(error.localizedDescription)")
            }
        }
        defer {
            if validationSourceURL != stagingURL {
                try? fm.removeItem(at: validationSourceURL)
            }
        }

        if let normErr = IOSXG2EngineHost.shared.normalizeValidatedROM(
            atPath: validationSourceURL.path,
            toCanonicalZ64Path: destinationZ64URL.path
        ) {
            return .failure(normErr)
        }
        return .success
    }

    // MARK: - Engine, Haptics & WristLink Lifecycle

    private func bootEngineIfNeeded() {
        guard !isEngineRunning else { return }
        let host = IOSXG2EngineHost.shared

        guard host.isRendererReady else {
            romValidationError = "Metal GPU renderer could not initialize required pipelines."
            isROMInstalled = false
            return
        }

        if simulationController.simulatedPosture == .tabletopTwoPlayerFaceToFace || prefersTwoPlayerTabletop {
            host.setTwoPlayerPortsEnabled(true)
        }

        do {
            try host.startEngine(
                withROMPath: canonicalROMURL.path,
                dataDirectory: documentsDirectoryURL.path
            )
            isEngineRunning = true
        } catch {
            romValidationError = error.localizedDescription
            isROMInstalled = false
            return
        }

        if let metrics = currentLayoutMetrics {
            applyLayoutMetrics(metrics)
        }

        try? hapticsDriver.start()
        startWristLinkHost()
        startFrameCoordinatorLoop()

        if ProcessInfo.processInfo.environment["XG2_AUTO_HOT_LAP"] == "1", !didTriggerEnvAutoRace {
            didTriggerEnvAutoRace = true
            let bike = UInt8(clamping: max(0, Int(ProcessInfo.processInfo.environment["XG2_AUTO_BIKE"] ?? "0") ?? 0))
            let track = UInt8(clamping: max(0, Int(ProcessInfo.processInfo.environment["XG2_AUTO_TRACK"] ?? "0") ?? 0))
            enqueueQuickRace(trackID: min(18, track), bikeID: min(11, bike), laps: 1)
        }
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isSceneActive = true
            nextHapticsRecoveryUptime = 0
            IOSXG2EngineHost.shared.setSceneActive(true)
            if isTiltSteeringEnabled {
                startMotionStreaming()
            }
            if isEngineRunning {
                IOSXG2EngineHost.shared.setAudioPaused(false)
                try? hapticsDriver.start()
                if !isWristLinkListenerAlive && !isWristLinkStartInFlight {
                    launchWristLinkListenerTask()
                }
            }
        case .inactive, .background:
            isSceneActive = false
            if let pendingWatchEpoch = unacceptedQuickRaceRequest?.watchEpoch
                ?? activeWatchQuickRaceToken?.epoch
                ?? watchPendingCruiseRestore?.epoch {
                cancelAndRestorePendingWatchQuickRace(forEpoch: pendingWatchEpoch)
            }
            IOSXG2EngineHost.shared.setSceneActive(false)
            motionSource.stop()
            motionLock.lock()
            latestTiltOutput = .neutral
            pendingRecoilShotFrames = 0
            motionLock.unlock()

            watchLock.lock()
            latestWatchPacket = nil
            watchLock.unlock()
            isWatchConnected = false

            releaseAllHeldInputs()
            if isEngineRunning {
                let host = IOSXG2EngineHost.shared
                host.setExternalPad(Self.neutralInactivePad, forPlayer: 0)
                host.setExternalPad(Self.neutralInactivePad, forPlayer: 1)
            }
            IOSXG2EngineHost.shared.setAudioPaused(true)
            hapticsDriver.stop()
        @unknown default:
            break
        }
    }

    private func startWristLinkHost() {
        wristLinkHost.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isWristLinkListenerAlive = true
                    self.wristLinkError = nil
                case .waiting(let err):
                    self.isWristLinkListenerAlive = true
                    self.wristLinkError = "WristLink waiting for network: \(err.localizedDescription)"
                case .failed(let err):
                    self.isWristLinkListenerAlive = false
                    self.wristLinkError = "WristLink listener failed: \(err.localizedDescription)"
                    self.isWatchConnected = false
                case .cancelled:
                    self.isWristLinkListenerAlive = false
                    self.isWatchConnected = false
                default:
                    break
                }
            }
        }

        wristLinkHost.onPacketError = { [weak self] err in
            Task { @MainActor [weak self] in
                self?.wristLinkError = err.localizedDescription
            }
        }

        wristLinkHost.onPairingCandidateChanged = { [weak self] candidate in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingWatchPairingCandidate = candidate
                if let activeDialogCandidate = self.dialogWatchPairingCandidate,
                   candidate?.connectionToken != activeDialogCandidate.connectionToken {
                    self.dialogWatchPairingCandidate = nil
                    self.isPresentingWatchPairDialog = false
                }
            }
        }

        wristLinkHost.onAuthorizedHostChanged = { [weak self] host, epoch in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let matchesActiveEpoch: Bool = self.watchLock.withLock {
                    guard self.watchPairingEpoch == epoch else { return false }
                    if host == nil {
                        self.isWatchPairingActive = false
                        self.latestWatchPacket = nil
                        self.latestWatchPacketTime = 0
                    }
                    return true
                }
                guard matchesActiveEpoch else { return }
                self.pairedWatchDisplayHost = host
                if host == nil {
                    self.isWatchConnected = false
                    self.pendingWatchPulseFlags = 0
                    self.cancelAndRestorePendingWatchQuickRace(forEpoch: epoch)
                }
            }
        }

        wristLinkHost.onVerifiedControlEvent = { [weak self] event in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            var acceptedForActiveEpoch = false
            self.watchLock.lock()
            if self.isWatchPairingActive && event.pairingEpoch == self.watchPairingEpoch {
                self.latestWatchPacket = event.packet
                self.latestWatchPacketTime = now
                acceptedForActiveEpoch = true
            }
            self.watchLock.unlock()

            guard acceptedForActiveEpoch else { return }

            if event.triggerQuickRaceOnce {
                let expectedEpoch = event.pairingEpoch
                Task { @MainActor [weak self] in
                    guard let self, self.isSceneActive else { return }
                    let stillPaired: Bool = self.watchLock.withLock {
                        self.isWatchPairingActive && self.watchPairingEpoch == expectedEpoch
                    }
                    guard stillPaired else { return }
                    self.triggerOneLapHotLap(fromWatchEpoch: expectedEpoch)
                }
            }
        }

        launchWristLinkListenerTask()
    }

    private func launchWristLinkListenerTask() {
        guard !isWristLinkListenerAlive && !isWristLinkStartInFlight else { return }
        isWristLinkStartInFlight = true
        isWristLinkListenerAlive = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let envPort = UInt16(ProcessInfo.processInfo.environment["XG2_WRISTLINK_PORT"] ?? "") ?? 0
            do {
                _ = try await self.wristLinkHost.start(port: envPort, bonjourName: "MachVeilDuo")
                self.isWristLinkStartInFlight = false
                self.isWristLinkListenerAlive = true
                self.wristLinkError = nil
            } catch {
                self.isWristLinkStartInFlight = false
                self.isWristLinkListenerAlive = false
                self.wristLinkError = "WristLink unavailable: \(error.localizedDescription)"
            }
        }
    }

    private func cancelAndRestorePendingWatchQuickRace(forEpoch epoch: UInt64) {
        var tokenToCancel: UInt64 = 0
        if let pending = unacceptedQuickRaceRequest, pending.watchEpoch == epoch {
            tokenToCancel = pending.originToken
            unacceptedQuickRaceRequest = nil
            awaitingQuickRaceBootSkip = false
        }
        if let activeWatch = activeWatchQuickRaceToken, activeWatch.epoch == epoch {
            if tokenToCancel == 0 {
                tokenToCancel = activeWatch.originToken
            }
            activeWatchQuickRaceToken = nil
        }
        if let restore = watchPendingCruiseRestore, restore.epoch == epoch {
            if tokenToCancel == 0 {
                tokenToCancel = restore.originToken
            }
        }
        if tokenToCancel != 0 {
            _ = IOSXG2EngineHost.shared.cancelPendingQuickRace(forOriginEpoch: tokenToCancel)
        }
        if let restore = watchPendingCruiseRestore,
           restore.epoch == epoch,
           !IOSXG2EngineHost.shared.didCommitQuickRace(forOriginEpoch: restore.originToken) {
            isCruiseThrottleLocked = restore.previousLock
            watchPendingCruiseRestore = nil
        }
    }

    func handleWatchOrTiltControlTap() {
        if let candidate = pendingWatchPairingCandidate {
            dialogWatchPairingCandidate = candidate
            isPresentingWatchPairDialog = true
        } else {
            toggleTiltSteering()
        }
    }

    func approveWatchPairing(_ candidate: WatchPairingCandidate) {
        isPresentingWatchPairDialog = false
        dialogWatchPairingCandidate = nil
        if pendingWatchPairingCandidate?.connectionToken == candidate.connectionToken {
            pendingWatchPairingCandidate = nil
        }
        pairedWatchDisplayHost = candidate.displayHost
        let epoch: UInt64 = watchLock.withLock {
            watchPairingEpoch &+= 1
            isWatchPairingActive = true
            latestWatchPacket = nil
            latestWatchPacketTime = 0
            return watchPairingEpoch
        }
        wristLinkHost.approvePairing(candidate, epoch: epoch)
    }

    func blockWatchPairing(_ candidate: WatchPairingCandidate) {
        isPresentingWatchPairDialog = false
        dialogWatchPairingCandidate = nil
        if pendingWatchPairingCandidate?.canonicalHost == candidate.canonicalHost {
            pendingWatchPairingCandidate = nil
        }
        wristLinkHost.blockPairingCandidate(candidate)
    }

    func unpairWatch() {
        let revokedEpoch: UInt64 = watchLock.withLock {
            let prev = watchPairingEpoch
            watchPairingEpoch &+= 1
            isWatchPairingActive = false
            latestWatchPacket = nil
            latestWatchPacketTime = 0
            return prev
        }
        isPresentingWatchPairDialog = false
        dialogWatchPairingCandidate = nil
        pendingWatchPairingCandidate = nil
        pairedWatchDisplayHost = nil
        isWatchConnected = false
        pendingWatchPulseFlags = 0
        if let pendingEpoch = unacceptedQuickRaceRequest?.watchEpoch ?? activeWatchQuickRaceToken?.epoch {
            cancelAndRestorePendingWatchQuickRace(forEpoch: pendingEpoch)
        }
        if revokedEpoch != 0 {
            cancelAndRestorePendingWatchQuickRace(forEpoch: revokedEpoch)
        }
        wristLinkHost.unpairCurrentPeer()
    }

    // MARK: - Foldable Posture & Viewport Configuration

    private static func isSamePostureMode(_ a: DuoPosture, _ b: DuoPosture) -> Bool {
        switch (a, b) {
        case (.coverCompact, .coverCompact),
             (.clamshellCockpit, .clamshellCockpit),
             (.tentArcade, .tentArcade),
             (.fullCanvas, .fullCanvas),
             (.tabletopTwoPlayerFaceToFace, .tabletopTwoPlayerFaceToFace):
            return true
        default:
            return false
        }
    }

    func updateHardwareHingeObservation(
        hasDivisionRegion: Bool,
        hingeStatus: DuoHingeStatus?,
        hingeAngleRadians: Double?
    ) {
        currentHardwareHasDivisionRegion = hasDivisionRegion
        if let hingeStatus {
            observedHardwareHingeStatus = hingeStatus
            observedHardwareHingeAngleRadians = hingeAngleRadians

            // On foldable hardware (when not launched with DUODECK_SIM_POSTURE), any temporary simulated
            // tabletop override yields back to live hardware hinge posture sensors as soon as the physical hinge moves.
            if !launchedWithSimulatedPosture,
               hasSavedPostureBeforeTabletop,
               simulationController.simulatedPosture == .tabletopTwoPlayerFaceToFace {
                switch hingeStatus {
                case .closed:
                    exitTwoPlayerTabletopIfActive()
                case .partiallyOpen:
                    let angle = hingeAngleRadians ?? (115.0 * .pi / 180.0)
                    if angle > (195.0 * .pi / 180.0) || angle < (65.0 * .pi / 180.0) {
                        exitTwoPlayerTabletopIfActive()
                    } else if angle >= (170.0 * .pi / 180.0), hasDivisionRegion {
                        // Unfolded flat: hand off to native DuoDeckKit 2P with zero simulated override
                        hasSavedPostureBeforeTabletop = false
                        savedPostureBeforeTabletop = nil
                        hingeAngleAtTemporaryTabletopEntry = nil
                        simulationController.setSimulatedPosture(nil)
                    } else if let entryAngle = hingeAngleAtTemporaryTabletopEntry,
                              abs(angle - entryAngle) >= (12.0 * .pi / 180.0) {
                        exitTwoPlayerTabletopIfActive()
                    }
                case .fullyOpen:
                    hasSavedPostureBeforeTabletop = false
                    savedPostureBeforeTabletop = nil
                    hingeAngleAtTemporaryTabletopEntry = nil
                    simulationController.setSimulatedPosture(nil)
                case .unknown:
                    break
                }
            }
        }
    }

    func exitTwoPlayerTabletopIfActive() {
        guard isTwoPlayerTabletopActive || prefersTwoPlayerTabletop || hasSavedPostureBeforeTabletop else {
            return
        }
        prefersTwoPlayerTabletop = false
        simulationController.prefersTwoPlayerTabletop = false
        hingeAngleAtTemporaryTabletopEntry = nil
        if hasSavedPostureBeforeTabletop {
            let restored: DuoPosture?
            if let saved = savedPostureBeforeTabletop,
               Self.isSamePostureMode(saved, .tabletopTwoPlayerFaceToFace) {
                restored = .fullCanvas
            } else {
                restored = savedPostureBeforeTabletop
            }
            simulationController.setSimulatedPosture(restored)
            hasSavedPostureBeforeTabletop = false
            savedPostureBeforeTabletop = nil
        } else if simulationController.simulatedPosture == .tabletopTwoPlayerFaceToFace {
            simulationController.setSimulatedPosture(launchedWithSimulatedPosture ? .fullCanvas : nil)
        }
        releaseAllHeldInputs()
    }

    func toggleTwoPlayerTabletop() {
        let currentlyTwoPlayer = isTwoPlayerTabletopActive
            || (currentLayoutMetrics == nil && prefersTwoPlayerTabletop)
        let wantTwoPlayer = !currentlyTwoPlayer

        if wantTwoPlayer {
            prefersTwoPlayerTabletop = true
            simulationController.prefersTwoPlayerTabletop = true

            // Open foldable hardware enters `.tabletopTwoPlayerFaceToFace` natively via `prefersTwoPlayerTabletop`
            // while keeping `simulatedPosture == nil` so subsequent physical hinge folds transition naturally.
            let canEnterHardwareTwoPlayerNatively: Bool = {
                guard !launchedWithSimulatedPosture,
                      simulationController.simulatedPosture == nil
                else {
                    return false
                }
                switch observedHardwareHingeStatus {
                case .fullyOpen:
                    return true
                case .unknown:
                    return currentHardwareHasDivisionRegion
                case .partiallyOpen:
                    let angle = observedHardwareHingeAngleRadians ?? 0.0
                    return angle >= (170.0 * .pi / 180.0) && angle <= (195.0 * .pi / 180.0)
                case .closed:
                    return false
                }
            }()

            if canEnterHardwareTwoPlayerNatively {
                hasSavedPostureBeforeTabletop = false
                savedPostureBeforeTabletop = nil
                hingeAngleAtTemporaryTabletopEntry = nil
            } else {
                savedPostureBeforeTabletop = simulationController.simulatedPosture
                hasSavedPostureBeforeTabletop = true
                hingeAngleAtTemporaryTabletopEntry = observedHardwareHingeAngleRadians
                simulationController.setSimulatedPosture(.tabletopTwoPlayerFaceToFace)
            }
            releaseAllHeldInputs()
        } else {
            exitTwoPlayerTabletopIfActive()
        }
    }

    func applyLayoutMetrics(_ metrics: DuoLayoutMetrics) {
        let previousPosture = currentLayoutMetrics?.posture
        currentLayoutMetrics = metrics
        let host = IOSXG2EngineHost.shared

        // Synchronize preference if posture moved out of 2P externally (e.g. hardware fold or simulation pill cycle)
        if let prev = previousPosture,
           Self.isSamePostureMode(prev, .tabletopTwoPlayerFaceToFace),
           !Self.isSamePostureMode(metrics.posture, .tabletopTwoPlayerFaceToFace) {
            if prefersTwoPlayerTabletop {
                prefersTwoPlayerTabletop = false
            }
            if simulationController.prefersTwoPlayerTabletop {
                simulationController.prefersTwoPlayerTabletop = false
            }
            hasSavedPostureBeforeTabletop = false
            savedPostureBeforeTabletop = nil
        }

        // Release held touch controls only when transitioning across distinct posture modes (not on hinge angle jitter)
        if let prev = previousPosture, !Self.isSamePostureMode(prev, metrics.posture) {
            releaseAllHeldInputs()
        }

        let wasTwoPlayer = (previousPosture == .tabletopTwoPlayerFaceToFace)
        let isTwoPlayer = (metrics.posture == .tabletopTwoPlayerFaceToFace)
        host.setTwoPlayerPortsEnabled(isTwoPlayer)
        host.setSecondaryViewportActive(isTwoPlayer)

        if isTwoPlayer {
            if !wasTwoPlayer {
                // Exit any active 1-player solo race back to the 2-port Frontend Menu so Player 2 can join a real 2P race
                host.requestExitSoloRaceToFrontendForTwoPlayer()
            }
            host.setTabletopRearMirrorEnabled(
                player1: tabletopRearWindowVisible[0],
                player2: tabletopRearWindowVisible[1]
            )
        } else {
            if wasTwoPlayer {
                // Exit any active 2-player split-screen race cleanly back to the Frontend Menu so P2 is never stranded
                host.requestExitActiveRaceToFrontend(onlyIfMultiplayer: true)
            }
            tabletopRearWindowVisible = [false, false]
            tabletopRearMirrorImageP2 = nil
            host.setTabletopRearMirrorEnabled(player1: false, player2: false)
            hasEverSentTouchInput[1] = false
            releaseHeldInputs(forPlayer: 1)
            host.setExternalPad(Self.neutralInactivePad, forPlayer: 1)
        }

        let wantRearMirror = !isTwoPlayer && metrics.suppressInGameHUD
        if !wantRearMirror && !isTwoPlayer {
            rearMirrorImage = nil
            host.clearRearMirrorImage()
        }

        let cfg = XG2ViewportConfig(
            suppress_n64_hud: metrics.suppressInGameHUD,
            enable_rear_mirror: wantRearMirror,
            enable_edr_neon: true,
            edr_headroom_peak: 2.2
        )
        host.apply(cfg)
    }

    // MARK: - Player Controls, Cancellation Hygiene, Tilt & Direct-Tap Actions

    func releaseHeldInputs(forPlayer player: Int) {
        guard (0..<2).contains(player) else { return }
        touchSteerNorm[player] = 0.0
        touchPitchNorm[player] = 0.0
        heldButtons[player] = []
        pulseButtonsFramesRemaining[player].removeAll()
        pendingWeaponSlotSelect[player] = -1
        if isEngineRunning {
            let pad: XG2ExternalPad
            if !isSceneActive {
                pad = Self.neutralInactivePad
            } else {
                pad = (player == 0) ? buildPlayer0ExternalPad() : buildSecondaryPlayerExternalPad(player: 1)
            }
            IOSXG2EngineHost.shared.setExternalPad(pad, forPlayer: player)
        }
    }

    func releaseAllHeldInputs() {
        releaseHeldInputs(forPlayer: 0)
        releaseHeldInputs(forPlayer: 1)
    }

    func setTouchSteering(_ normalizedX: Double, pitch normalizedY: Double = 0.0, player: Int = 0) {
        guard (0..<2).contains(player) else { return }
        touchSteerNorm[player] = min(1.0, max(-1.0, normalizedX))
        touchPitchNorm[player] = min(1.0, max(-1.0, normalizedY))
        hasEverSentTouchInput[player] = true
    }

    func nudgeAccessibleSteering(deltaX: Double, player: Int = 0) {
        guard (0..<2).contains(player) else { return }
        let next = min(1.0, max(-1.0, touchSteerNorm[player] + deltaX))
        setTouchSteering(next, pitch: touchPitchNorm[player], player: player)
    }

    func nudgeAccessiblePitch(deltaY: Double, player: Int = 0) {
        guard (0..<2).contains(player) else { return }
        let next = min(1.0, max(-1.0, touchPitchNorm[player] + deltaY))
        setTouchSteering(touchSteerNorm[player], pitch: next, player: player)
    }

    func setButton(_ button: XG2ControllerButtons, pressed: Bool, player: Int = 0) {
        guard (0..<2).contains(player) else { return }
        if pressed {
            heldButtons[player].insert(button)
        } else {
            heldButtons[player].remove(button)
        }
        hasEverSentTouchInput[player] = true
    }

    func isTabletopRearWindowOpen(player: Int) -> Bool {
        guard (0..<2).contains(player) else { return false }
        return isTwoPlayerTabletopActive && tabletopRearWindowVisible[player]
    }

    func toggleTabletopRearWindow(forPlayer player: Int) {
        guard (0..<2).contains(player), isTwoPlayerTabletopActive else { return }
        tabletopRearWindowVisible[player].toggle()
        if !tabletopRearWindowVisible[0] {
            rearMirrorImage = nil
        }
        if !tabletopRearWindowVisible[1] {
            tabletopRearMirrorImageP2 = nil
        }
        IOSXG2EngineHost.shared.setTabletopRearMirrorEnabled(
            player1: tabletopRearWindowVisible[0],
            player2: tabletopRearWindowVisible[1]
        )
    }

    func setRearViewButtonPressed(_ pressed: Bool, player: Int = 0) {
        guard (0..<2).contains(player) else { return }
        if isTwoPlayerTabletopActive {
            // Stock func_8009B2BC returns early when D_80173C28 != 1; drive per-player 3D Rear-View Window directly
            if pressed {
                toggleTabletopRearWindow(forPlayer: player)
            }
        } else {
            setButton(.l, pressed: pressed, player: player)
        }
    }

    func activateAccessibleRearView(player: Int = 0) {
        guard (0..<2).contains(player) else { return }
        if isTwoPlayerTabletopActive {
            toggleTabletopRearWindow(forPlayer: player)
        } else {
            pulseButton(.l, frames: 6, player: player)
        }
    }

    func pulseButton(_ button: XG2ControllerButtons, frames: Int = 4, player: Int = 0) {
        guard (0..<2).contains(player) else { return }
        pulseButtonsFramesRemaining[player][button.rawValue] = max(
            frames,
            pulseButtonsFramesRemaining[player][button.rawValue] ?? 0
        )
        hasEverSentTouchInput[player] = true
    }

    func toggleCruiseThrottle() {
        watchPendingCruiseRestore = nil
        isCruiseThrottleLocked.toggle()
        hasEverSentTouchInput[0] = true
    }

    func selectWeaponSlot(_ slotIndex: Int) {
        guard (0..<8).contains(slotIndex) else { return }
        // Fire the real armed pickup (`C-Right` = Use Pick-Up) when tapping the live armed weapon bay;
        // never emit `select_slot` (`C-Up` = Reverse View) or relabel empty bays.
        if slotIndex == Int(telemetry.activeWeaponSlot),
           slotIndex < telemetry.weaponSlots.count,
           telemetry.weaponSlots[slotIndex].weapon != .empty,
           telemetry.weaponSlots[slotIndex].ammo > 0 {
            pulseButton(XG2GameplayInputMapping.armedOrdinanceFire, frames: 6, player: 0)
        }
    }

    func triggerSuperNitro(player: Int = 0) {
        pulseButton(XG2GameplayInputMapping.superNitro, frames: 6, player: player)
    }

    func triggerOneLapHotLap(fromWatchEpoch watchEpoch: UInt64? = nil) {
        if watchEpoch != nil {
            // Paired Watch remote Quick Race only launches while the iPhone scene is active and no human race is in progress,
            // so Watch packets can never interrupt an inactive scene or tear down/unpause an active race before unpairing.
            guard isSceneActive, !Self.isInActiveNonDemoRace(telemetry.phase) else {
                return
            }
        }
        // Solo Time Trial Quick Race is 1-player; exit 2-player Tabletop if active so P2 controls are not shown for a 1P race
        exitTwoPlayerTabletopIfActive()
        let prevCruise = isCruiseThrottleLocked
        var originToken: UInt64 = 0
        if let watchEpoch {
            if let prevWatch = activeWatchQuickRaceToken {
                _ = IOSXG2EngineHost.shared.cancelPendingQuickRace(forOriginEpoch: prevWatch.originToken)
            }
            nextWatchQuickRaceOriginToken &+= 1
            if nextWatchQuickRaceOriginToken == 0 {
                nextWatchQuickRaceOriginToken = 1
            }
            originToken = nextWatchQuickRaceOriginToken
            activeWatchQuickRaceToken = (epoch: watchEpoch, originToken: originToken)
            let basePrevLock = watchPendingCruiseRestore?.previousLock ?? prevCruise
            watchPendingCruiseRestore = (epoch: watchEpoch, originToken: originToken, previousLock: basePrevLock)
        } else {
            if let prevWatch = activeWatchQuickRaceToken {
                _ = IOSXG2EngineHost.shared.cancelPendingQuickRace(forOriginEpoch: prevWatch.originToken)
                activeWatchQuickRaceToken = nil
            }
            watchPendingCruiseRestore = nil
        }
        let bike = telemetry.bikeID < 12 ? telemetry.bikeID : 0
        let track = telemetry.trackID < 19 ? telemetry.trackID : 0
        enqueueQuickRace(trackID: track, bikeID: bike, laps: 1, watchEpoch: watchEpoch, originToken: originToken)
        isCruiseThrottleLocked = true
        hasEverSentTouchInput[0] = true
        ghostReplayTickIndex = 0
        ghostReplayStartClock60Hz = nil
    }

    private static func isInActiveNonDemoRace(_ phase: XG2Phase) -> Bool {
        switch phase {
        case .racing, .countdown, .paused, .results:
            return true
        case .bootOrAttract, .frontendMenu:
            return false
        }
    }

    private func enqueueQuickRace(
        trackID: UInt8,
        bikeID: UInt8,
        laps: UInt8,
        watchEpoch: UInt64? = nil,
        originToken: UInt64 = 0
    ) {
        if watchEpoch != nil, !isSceneActive {
            if let watchEpoch {
                cancelAndRestorePendingWatchQuickRace(forEpoch: watchEpoch)
            }
            return
        }
        if watchEpoch == nil,
           let supersededWatchEpoch = activeWatchQuickRaceToken?.epoch ?? watchPendingCruiseRestore?.epoch {
            cancelAndRestorePendingWatchQuickRace(forEpoch: supersededWatchEpoch)
        }
        let clampedTrack = min(18, trackID)
        let clampedBike = min(11, bikeID)
        let clampedLaps = max(1, min(Self.maxSupportedStockLaps, laps))
        let resolvedOriginToken: UInt64 = (watchEpoch != nil) ? originToken : 0

        let frontendReadyNow = (telemetry.phase == .frontendMenu && frontendMenuStableTicks >= 90)
        let canSubmitImmediately = frontendReadyNow
            || (watchEpoch == nil && Self.isInActiveNonDemoRace(telemetry.phase))

        if canSubmitImmediately {
            let accepted = IOSXG2EngineHost.shared.requestQuickRace(
                withTrack: clampedTrack,
                bike: clampedBike,
                laps: clampedLaps,
                originEpoch: resolvedOriginToken
            )
            unacceptedQuickRaceRequest = accepted
                ? nil
                : (trackID: clampedTrack, bikeID: clampedBike, laps: clampedLaps, watchEpoch: watchEpoch, originToken: resolvedOriginToken)
            awaitingQuickRaceBootSkip = false
        } else {
            unacceptedQuickRaceRequest = (trackID: clampedTrack, bikeID: clampedBike, laps: clampedLaps, watchEpoch: watchEpoch, originToken: resolvedOriginToken)
            awaitingQuickRaceBootSkip = (telemetry.phase == .bootOrAttract)
            if telemetry.phase == .bootOrAttract {
                pulseButton(.start, frames: 2, player: 0)
            }
        }
    }

    private func startMotionStreaming() {
        motionLock.lock()
        motionFilter.reset()
        recoilDetector.reset()
        latestTiltOutput = .neutral
        pendingRecoilShotFrames = 0
        motionLock.unlock()

        motionSource.recalibrateZeroPose()
        motionSource.start { [weak self] sample in
            guard let self else { return }
            self.motionLock.lock()
            let result = self.recoilDetector.process(sample: sample, steeringFilter: &self.motionFilter)
            self.latestTiltOutput = result.steering
            if result.recoil.didTrigger {
                self.pendingRecoilShotFrames = 5
            }
            self.motionLock.unlock()
        }
    }

    func toggleTiltSteering() {
        isTiltSteeringEnabled.toggle()
        if isTiltSteeringEnabled {
            if isSceneActive {
                startMotionStreaming()
            }
        } else {
            motionSource.stop()
            motionLock.lock()
            latestTiltOutput = .neutral
            pendingRecoilShotFrames = 0
            motionLock.unlock()
        }
    }

    // MARK: - Ghost Challenge (xg2://ghost/v1?...) & Hologram

    func handleIncomingURL(_ url: URL) {
        if url.scheme?.lowercased() == XG2GhostCodec.urlScheme {
            do {
                let decoded = try XG2GhostCodec.decode(from: url)
                let trackInt = Int(decoded.trackID)
                let bikeInt = Int(decoded.bikeID)
                let lapsInt = Int(decoded.laps)

                guard (0..<19).contains(trackInt),
                      (0..<12).contains(bikeInt),
                      (1...Int(Self.maxSupportedStockLaps)).contains(lapsInt),
                      !decoded.ticks.isEmpty
                else {
                    ghostStatusBadge = "ERR"
                    ghostShareErrorMessage = "Invalid track, bike, or lap count in Ghost Challenge link."
                    return
                }

                // Validate any attached 3D trajectory parameter (`&p=`) BEFORE replacing session state or launching a race,
                // so a corrupted Lap Ghost link never silently degrades into a hologram-less Pace Challenge.
                let trajectoryResult = XG2GhostWorldTrajectoryCodec.extractWorldTrajectory(
                    from: url,
                    expectedRecording: decoded
                )
                if case .invalid(let reason) = trajectoryResult {
                    ghostStatusBadge = "ERR"
                    ghostShareErrorMessage = reason
                    return
                }

                let displayTrackNumber = trackInt + 1
                // Discard any in-progress local run before transitioning to the validated Ghost Challenge race
                resetActiveRunRecordingBuffers(newInstanceID: nil)

                savedGhostRecording = decoded
                switch trajectoryResult {
                case .valid(let poses, let step60Hz, let anchoredAtStartLine):
                    savedGhostPoses = poses
                    savedGhostPoseStep60Hz = step60Hz
                    savedGhostPosesTrackID = decoded.trackID
                    savedGhostPosesAnchoredAtStartLine = anchoredAtStartLine
                    isSavedGhostPaceSynthetic = false
                    ghostStatusBadge = "LT\(displayTrackNumber)"
                case .absent:
                    savedGhostPoses.removeAll()
                    savedGhostPoseStep60Hz = 2
                    savedGhostPosesTrackID = nil
                    savedGhostPosesAnchoredAtStartLine = false
                    isSavedGhostPaceSynthetic = true
                    ghostStatusBadge = "PT\(displayTrackNumber)"
                case .invalid:
                    return
                }
                isGhostHologramArmed = true
                ghostReplayTickIndex = 0
                ghostReplayStartClock60Hz = nil

                exitTwoPlayerTabletopIfActive()
                enqueueQuickRace(
                    trackID: decoded.trackID,
                    bikeID: decoded.bikeID,
                    laps: decoded.laps
                )
            } catch {
                ghostStatusBadge = "ERR"
                ghostShareErrorMessage = "Malformed Ghost Challenge link."
            }
            return
        }

        if url.isFileURL {
            let ext = url.pathExtension.lowercased()
            if Self.supportedROMExtensions.contains(ext) {
                importROM(from: url)
            }
        }
    }

    func toggleOrShareGhostChallenge() {
        let recording: XG2GhostRecording
        let posesToAttach: [XG2BikeWorldPose]
        let poseStep60Hz: UInt32
        let posesAnchoredAtStartLine: Bool
        let isRealRecordedRun: Bool

        // Share a recorded run as a completed "Lap Ghost" ONLY when a complete, non-truncated official lap finished.
        if let verifiedBestLapMs = bestCompletedLapMillis,
           !bestRunLapTicks.isEmpty,
           !bestRunLapPoses.isEmpty,
           let meta = bestRunLapMeta {
            let recordingTrackID = min(18, meta.trackID)
            isRealRecordedRun = true
            posesToAttach = bestRunLapPoses
            poseStep60Hz = 2
            posesAnchoredAtStartLine = true
            recording = XG2GhostRecording(
                trackID: recordingTrackID,
                bikeID: min(11, meta.bikeID),
                laps: max(1, min(Self.maxSupportedStockLaps, meta.laps)),
                tickRateHz: 30,
                bestLapMillis: max(100, verifiedBestLapMs),
                ticks: bestRunLapTicks
            )
        } else if let invalidatedReason = lastInvalidatedCompletedLapReason {
            // Surface a newly invalidated completed lap before falling back to any older saved challenge or starter Pace Challenge
            ghostStatusBadge = "ERR"
            ghostShareErrorMessage = invalidatedReason
            return
        } else if let saved = savedGhostRecording, !saved.ticks.isEmpty {
            isRealRecordedRun = !savedGhostPoses.isEmpty
                && !isSavedGhostPaceSynthetic
                && (savedGhostPosesTrackID == saved.trackID)
            posesToAttach = isRealRecordedRun ? savedGhostPoses : []
            poseStep60Hz = savedGhostPoseStep60Hz
            posesAnchoredAtStartLine = savedGhostPosesAnchoredAtStartLine
            recording = saved
        } else {
            // Seed a 1-second starter pace challenge using the unified turbine gas button (.z) with bestLapMillis = 0 (pace target)
            let ticksToShare = Array(
                repeating: XG2GhostPadTick(
                    stickX: 0,
                    stickY: 0,
                    buttons: XG2GameplayInputMapping.turbineGas.rawValue
                ),
                count: 30
            )
            posesToAttach = []
            poseStep60Hz = 2
            posesAnchoredAtStartLine = false
            isRealRecordedRun = false
            recording = XG2GhostRecording(
                trackID: min(18, telemetry.trackID),
                bikeID: min(11, telemetry.bikeID),
                laps: max(1, min(Self.maxSupportedStockLaps, telemetry.totalLaps)),
                tickRateHz: 30,
                bestLapMillis: 0,
                ticks: ticksToShare
            )
        }

        let displayTrack = Int(recording.trackID) + 1
        guard let baseURL = try? XG2GhostCodec.encodeToURL(recording) else {
            ghostStatusBadge = "ERR"
            ghostShareErrorMessage = "Could not encode Ghost Challenge link within the 256 KB URL limit."
            return
        }

        let finalURL: URL
        if isRealRecordedRun {
            guard let attachedURL = XG2GhostWorldTrajectoryCodec.attachWorldTrajectory(
                poses: posesToAttach,
                trackID: recording.trackID,
                baseStep60Hz: UInt8(clamping: poseStep60Hz),
                anchoredAtStartLine: posesAnchoredAtStartLine,
                to: baseURL
            ) else {
                // Never silently strip the 3D trajectory while labeling the link a Lap Ghost
                ghostStatusBadge = "ERR"
                ghostShareErrorMessage = "Completed lap 3D trajectory exceeded the 256 KB share URL budget."
                return
            }
            finalURL = attachedURL
            savedGhostPoses = posesToAttach
            savedGhostPoseStep60Hz = poseStep60Hz
            savedGhostPosesTrackID = recording.trackID
            savedGhostPosesAnchoredAtStartLine = posesAnchoredAtStartLine
        } else {
            finalURL = baseURL
            savedGhostPoses.removeAll()
            savedGhostPoseStep60Hz = 2
            savedGhostPosesTrackID = nil
            savedGhostPosesAnchoredAtStartLine = false
        }

        savedGhostRecording = recording
        isSavedGhostPaceSynthetic = !isRealRecordedRun
        isGhostHologramArmed = true
        ghostReplayTickIndex = 0
        ghostReplayStartClock60Hz = nil
        ghostShareErrorMessage = nil

        UIPasteboard.general.url = finalURL
        ghostStatusBadge = isRealRecordedRun ? "LT\(displayTrack)" : "PACE"
        pendingShareGhostLink = SharedGhostChallengeLink(
            url: finalURL,
            summary: isRealRecordedRun
                ? "XG2 Lap Ghost • Track \(displayTrack)"
                : "XG2 Pace Challenge • Track \(displayTrack)"
        )
    }

    // MARK: - 60 Hz Coherent Frame Coordinator Loop

    private func startFrameCoordinatorLoop() {
        frameLoopTask?.cancel()
        frameLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                guard let self else { break }
                self.pumpFrameTick()
            }
        }
    }

    private func pumpFrameTick() {
        guard isEngineRunning else { return }
        let host = IOSXG2EngineHost.shared
        tickDivider &+= 1

        // 1. Sample coherent game-thread telemetry snapshot ONCE per coordinator iteration
        // (Display EDR headroom is sampled at hardware VSync cadence via CADisplayLink in XG2MetalViewportView.)
        let rawSnap = host.readTelemetry(forPlayer: 0)
        let rawPickupID = host.lastRawHeldPickupID(forPlayer: 0)
        let liveSnap = XG2LiveTelemetry(cSnapshot: rawSnap)
        self.telemetry = liveSnap
        self.armedTacticalPickup = TacticalPickupDescriptor.descriptor(forRawID: rawPickupID)
        self.activeRaceHumanPlayerCount = host.activeRaceHumanPlayerCount

        if liveSnap.phase == .frontendMenu {
            frontendMenuStableTicks = min(600, frontendMenuStableTicks + 1)
        } else {
            frontendMenuStableTicks = 0
        }

        // Submit deferred Quick-Race request once the Frontend Menu Shell has initialized (or during an active race)
        if let reqEpoch = unacceptedQuickRaceRequest?.watchEpoch ?? activeWatchQuickRaceToken?.epoch {
            let stillPaired: Bool = watchLock.withLock {
                isWatchPairingActive && watchPairingEpoch == reqEpoch
            }
            let pendingNotYetInHost = (unacceptedQuickRaceRequest?.watchEpoch == reqEpoch)
            if !stillPaired || !isSceneActive || (pendingNotYetInHost && Self.isInActiveNonDemoRace(liveSnap.phase)) {
                cancelAndRestorePendingWatchQuickRace(forEpoch: reqEpoch)
            }
        }
        if let pending = unacceptedQuickRaceRequest {
            let readyForSubmission = (pending.watchEpoch == nil && Self.isInActiveNonDemoRace(liveSnap.phase))
                || (liveSnap.phase == .frontendMenu && frontendMenuStableTicks >= (pending.watchEpoch != nil ? 15 : 90))
            if readyForSubmission {
                if host.requestQuickRace(
                    withTrack: pending.trackID,
                    bike: pending.bikeID,
                    laps: pending.laps,
                    originEpoch: pending.originToken
                ) {
                    unacceptedQuickRaceRequest = nil
                    awaitingQuickRaceBootSkip = false
                }
            }
        }
        if unacceptedQuickRaceRequest == nil && !host.hasPendingQuickRace {
            if let restore = watchPendingCruiseRestore {
                if host.didCommitQuickRace(forOriginEpoch: restore.originToken) {
                    // func_8005FF44(0) actually launched this Watch-requested Hot Lap; commit the cruise throttle lock
                    watchPendingCruiseRestore = nil
                } else {
                    // Native host rejected/cancelled this Watch Quick Race (e.g. scene deactivation or active human race); restore cruise state
                    isCruiseThrottleLocked = restore.previousLock
                    watchPendingCruiseRestore = nil
                }
            }
            activeWatchQuickRaceToken = nil
        }

        if awaitingQuickRaceBootSkip {
            if liveSnap.phase == .racing || liveSnap.phase == .countdown {
                awaitingQuickRaceBootSkip = false
            } else if liveSnap.phase == .bootOrAttract && (tickDivider % 45 == 0) {
                pulseButton(.start, frames: 2, player: 0)
            }
        }

        // 2. Synthesize & submit Player 1 & Player 2 pads ONLY while scene is active; force neutral pads when inactive
        if isSceneActive {
            let p0Pad = buildPlayer0ExternalPad(forPhase: liveSnap.phase)
            host.setExternalPad(p0Pad, forPlayer: 0)

            if isTwoPlayerTabletopActive {
                let p1Pad = buildSecondaryPlayerExternalPad(player: 1)
                host.setExternalPad(p1Pad, forPlayer: 1)
            }

            // 3. Drive Mach-1 Sonic Boom -> Supersonic Frictionless Silence CoreHaptics (with automatic recovery from unexpected CHHapticEngine stops)
            if hapticsDriver.supportsHaptics {
                let nowUptime = ProcessInfo.processInfo.systemUptime
                if nowUptime >= nextHapticsRecoveryUptime {
                    do {
                        try hapticsDriver.start()
                    } catch {
                        nextHapticsRecoveryUptime = nowUptime + 1.0
                    }
                }
            }
            let hapticPlan = hapticsPlanner.nextPlan(for: liveSnap)
            hapticsDriver.apply(hapticPlan)

            // 4. Broadcast 32-byte TelemetryPacket to paired Apple Watch (30 Hz, accumulating all 60 Hz pulse flags)
            if isWatchConnected {
                pendingWatchPulseFlags |= rawSnap.pulse_flags
                if tickDivider % 2 == 0 {
                    nextWatchTelemetryWireSeq &+= 1
                    var wristPkt = liveSnap.toWristTelemetryPacket(sequence: nextWatchTelemetryWireSeq)
                    wristPkt.pulseFlags |= pendingWatchPulseFlags
                    pendingWatchPulseFlags = 0
                    wristLinkHost.sendTelemetry(wristPkt)
                }
            } else {
                pendingWatchPulseFlags = 0
            }
            if pendingWatchPairingCandidate != nil && !isPresentingWatchPairDialog && (tickDivider % 60 == 0) {
                wristLinkHost.expireStalePairingCandidate(maxIdleSeconds: 3.0)
            }
            if tickDivider % 60 == 0 {
                host.recoverAudioIfNeeded()
            }
            if tickDivider % 300 == 0 && !isWristLinkListenerAlive && !isWristLinkStartInFlight {
                launchWristLinkListenerTask()
            }
        } else {
            pendingWatchPulseFlags = 0
            host.setExternalPad(Self.neutralInactivePad, forPlayer: 0)
            host.setExternalPad(Self.neutralInactivePad, forPlayer: 1)
        }

        // 5. Refresh or clear live 256x96 3D Rear-View Mirror CGImage(s) according to posture & race phase
        let inRaceOrCountdown = (liveSnap.phase == .racing || liveSnap.phase == .countdown)
        if isTwoPlayerTabletopActive {
            if !tabletopRearWindowVisible[0] || !inRaceOrCountdown {
                if rearMirrorImage != nil { rearMirrorImage = nil }
            } else if tickDivider % 2 == 0 {
                rearMirrorImage = host.copyLatestRearMirrorCGImage(forPlayer: 0)
            }

            if !tabletopRearWindowVisible[1] || !inRaceOrCountdown {
                if tabletopRearMirrorImageP2 != nil { tabletopRearMirrorImageP2 = nil }
            } else if tickDivider % 2 == 0 {
                tabletopRearMirrorImageP2 = host.copyLatestRearMirrorCGImage(forPlayer: 1)
            }
        } else {
            if tabletopRearMirrorImageP2 != nil {
                tabletopRearMirrorImageP2 = nil
            }
            let wantRearMirror = (currentLayoutMetrics?.suppressInGameHUD == true)
            if !wantRearMirror || !inRaceOrCountdown {
                if rearMirrorImage != nil {
                    rearMirrorImage = nil
                }
            } else if tickDivider % 2 == 0 {
                rearMirrorImage = host.copyLatestRearMirrorCGImage(forPlayer: 0)
            }
        }

        // 6. Drain deterministic game-thread (consumedPad, worldPose) ticks and update Ghost recording & hologram
        drainAndProcessRecordedGameTicks(host: host)
    }

    private func buildPlayer0ExternalPad(forPhase phase: XG2Phase? = nil) -> XG2ExternalPad {
        let effectivePhase = phase ?? telemetry.phase
        let now = ProcessInfo.processInfo.systemUptime

        // Check active paired Watch packet (valid within last 0.45s and matching active pairing state)
        var watchPkt: ControlPacket?
        watchLock.lock()
        if isWatchPairingActive, let pkt = latestWatchPacket, (now - latestWatchPacketTime) < 0.45 {
            watchPkt = pkt
        }
        watchLock.unlock()

        let watchActive = (watchPkt != nil)
        if isWatchConnected != watchActive {
            isWatchConnected = watchActive
        }

        // Check iPhone CoreMotion tilt
        var tiltOut = SteeringOutput.neutral
        var fireFromRecoil = false
        if isTiltSteeringEnabled {
            motionLock.lock()
            tiltOut = latestTiltOutput
            if pendingRecoilShotFrames > 0 {
                fireFromRecoil = true
                pendingRecoilShotFrames -= 1
            }
            motionLock.unlock()
        }

        var buttons = heldButtons[0]
        if isCruiseThrottleLocked && (effectivePhase == .racing || effectivePhase == .countdown) {
            buttons.insert(XG2GameplayInputMapping.turbineGas)
        }
        if fireFromRecoil {
            buttons.insert(XG2GameplayInputMapping.armedOrdinanceFire)
        }
        if tiltOut.driftLeft || tiltOut.driftRight {
            buttons.insert(XG2GameplayInputMapping.driftSlide)
        }

        // Consume pulse buttons
        for (mask, rem) in pulseButtonsFramesRemaining[0] where rem > 0 {
            buttons.insert(XG2ControllerButtons(rawValue: mask))
            if rem <= 1 {
                pulseButtonsFramesRemaining[0].removeValue(forKey: mask)
            } else {
                pulseButtonsFramesRemaining[0][mask] = rem - 1
            }
        }

        var stickX: Int8 = Int8(clamping: Int((touchSteerNorm[0] * 80.0).rounded()))
        var stickY: Int8 = Int8(clamping: Int((touchPitchNorm[0] * 80.0).rounded()))
        var selectSlot: Int8 = pendingWeaponSlotSelect[0]
        pendingWeaponSlotSelect[0] = -1

        if isTiltSteeringEnabled && abs(Int(tiltOut.stickX)) > abs(Int(stickX)) {
            stickX = tiltOut.stickX
        }
        if isTiltSteeringEnabled && abs(Int(tiltOut.stickY)) > abs(Int(stickY)) {
            stickY = tiltOut.stickY
        }

        // Unified translation of incoming WristStick Watch ControlPacket using XG2GameplayInputMapping
        if let watchPkt {
            let clampedWX = Int8(clamping: min(80, max(-80, Int(watchPkt.stickX))))
            let clampedWY = Int8(clamping: min(80, max(-80, Int(watchPkt.stickY))))
            if abs(Int(clampedWX)) > abs(Int(stickX)) {
                stickX = clampedWX
            }
            if abs(Int(clampedWY)) > abs(Int(stickY)) {
                stickY = clampedWY
            }

            buttons.formUnion(
                XG2GameplayInputMapping.translateWatchWireButtons(watchPkt.buttons, phase: effectivePhase)
            )
            let watchFlags = WristLinkWire.ControlFlags(rawValue: watchPkt.flags)
            if watchFlags.contains(.recoilImpulseFired) {
                buttons.insert(XG2GameplayInputMapping.armedOrdinanceFire)
            }
            if watchFlags.contains(.driftLeft) || watchFlags.contains(.driftRight) {
                buttons.insert(XG2GameplayInputMapping.driftSlide)
            }
            if (0..<8).contains(Int(watchPkt.selectSlot)) {
                let requestedBay = Int(watchPkt.selectSlot)
                if requestedBay == Int(telemetry.activeWeaponSlot),
                   requestedBay < telemetry.weaponSlots.count,
                   telemetry.weaponSlots[requestedBay].weapon != .empty,
                   telemetry.weaponSlots[requestedBay].ammo > 0 {
                    buttons.insert(XG2GameplayInputMapping.armedOrdinanceFire)
                }
            }
            selectSlot = -1
        }

        let isActive = hasEverSentTouchInput[0]
            || isTiltSteeringEnabled
            || watchActive
            || buttons.rawValue != 0
            || stickX != 0
            || stickY != 0
            || selectSlot >= 0

        return XG2ExternalPad(
            stick_x: stickX,
            stick_y: stickY,
            buttons: buttons.rawValue,
            select_slot: selectSlot,
            active: isActive ? 1 : 0,
            reserved: 0
        )
    }

    private func buildSecondaryPlayerExternalPad(player: Int) -> XG2ExternalPad {
        var buttons = heldButtons[player]
        for (mask, rem) in pulseButtonsFramesRemaining[player] where rem > 0 {
            buttons.insert(XG2ControllerButtons(rawValue: mask))
            if rem <= 1 {
                pulseButtonsFramesRemaining[player].removeValue(forKey: mask)
            } else {
                pulseButtonsFramesRemaining[player][mask] = rem - 1
            }
        }
        let stickX = Int8(clamping: Int((touchSteerNorm[player] * 80.0).rounded()))
        let stickY = Int8(clamping: Int((touchPitchNorm[player] * 80.0).rounded()))
        let isActive = isTwoPlayerTabletopActive
            && (hasEverSentTouchInput[player] || buttons.rawValue != 0 || stickX != 0 || stickY != 0)

        return XG2ExternalPad(
            stick_x: stickX,
            stick_y: stickY,
            buttons: buttons.rawValue,
            select_slot: -1,
            active: isActive ? 1 : 0,
            reserved: 0
        )
    }

    private func drainAndProcessRecordedGameTicks(host: IOSXG2EngineHost) {
        var tickBuf = [XG2RecordedGameTick](repeating: XG2RecordedGameTick(), count: 128)
        while true {
            let drainedCount = tickBuf.withUnsafeMutableBufferPointer { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return Int(host.drainRecordedGameTicks(base, maxCount: UInt(ptr.count)))
            }
            guard drainedCount > 0 else { break }

            for idx in 0..<drainedCount {
                processSingleRecordedGameTick(tickBuf[idx], host: host)
            }
            if drainedCount < tickBuf.count {
                break
            }
        }
    }

    private static func clockMillisFrom60HzDelta(_ delta60Hz: UInt32) -> UInt32 {
        UInt32(min(UInt64(UInt32.max), (UInt64(delta60Hz) * 1000 + 30) / 60))
    }

    private func resetActiveRunRecordingBuffers(newInstanceID: UInt32?) {
        activeRaceInstanceID = newInstanceID
        lastProcessedSimClock60Hz = nil
        currentLapTicks.removeAll(keepingCapacity: true)
        currentLapPoses.removeAll(keepingCapacity: true)
        currentLapTruncated = false
        currentLapDroppedSamples = false
        lastInvalidatedCompletedLapReason = nil
        activeLapStartClock60Hz = nil
        nextGhostSampleClock60Hz = nil
        bestRunLapTicks.removeAll(keepingCapacity: true)
        bestRunLapPoses.removeAll(keepingCapacity: true)
        bestRunLapMeta = nil
        bestCompletedLapMillis = nil
        ghostReplayTickIndex = 0
        ghostReplayStartClock60Hz = nil
    }

    private func append30HzSampleToCurrentLap(
        padSample: XG2GhostPadTick,
        pose: XG2BikeWorldPose,
        clock60: UInt32
    ) {
        let nextSample = nextGhostSampleClock60Hz ?? clock60
        if clock60 < nextSample {
            // Sub-30Hz intermediate physics tick (e.g. odd 60 Hz step before next even 30 Hz sample)
            if (nextSample - clock60) > 2 {
                currentLapDroppedSamples = true
            }
            return
        }
        // Any jump greater than 1 missed 60 Hz tick (i.e. clock60 - nextSample >= 2, meaning a 30 Hz sample slot was missed)
        // invalidates this lap rather than repeating stale poses or skipping across a simulation gap.
        if (clock60 - nextSample) >= 2 {
            currentLapDroppedSamples = true
            nextGhostSampleClock60Hz = clock60 &+ 2
            return
        }
        if currentLapTicks.count < XG2GhostCodec.maxTickCount &&
           currentLapPoses.count < XG2GhostWorldTrajectoryCodec.maxPoseCount {
            currentLapTicks.append(padSample)
            currentLapPoses.append(pose)
        } else {
            currentLapTruncated = true
        }
        nextGhostSampleClock60Hz = nextSample &+ 2
    }

    private func processSingleRecordedGameTick(_ tick: XG2RecordedGameTick, host: IOSXG2EngineHost) {
        let sequenceDropped: Bool
        if let prevSeq = lastProcessedTickFrameSeq, tick.frame_seq != (prevSeq &+ 1) {
            sequenceDropped = true
        } else {
            sequenceDropped = false
        }
        lastProcessedTickFrameSeq = tick.frame_seq

        let playerPose = tick.pose
        let tickPhase = XG2Phase(rawValue: UInt32(tick.phase))
        let currentTrackID = min(18, tick.track_id)
        let currentBikeID = min(11, tick.bike_id)
        let clock60 = tick.race_clock_60hz

        // Reset recording state cleanly on every new race-instance boundary (func_80052F5C), countdown, or track change
        // so restarting on the same track (even with stock 0xB70 enabled) never inherits the previous run's trajectory or best lap.
        if (tickPhase == .racing || tickPhase == .countdown || tickPhase == .results || tickPhase == .paused),
           (activeRaceInstanceID != tick.race_instance_id ||
            (bestRunLapMeta != nil && bestRunLapMeta?.trackID != currentTrackID)) {
            if savedGhostRecording == nil,
               savedGhostPoses.isEmpty,
               bestCompletedLapMillis != nil,
               !bestRunLapPoses.isEmpty,
               let prevMeta = bestRunLapMeta,
               prevMeta.trackID == currentTrackID {
                savedGhostPoses = bestRunLapPoses
                savedGhostPoseStep60Hz = 2
                savedGhostPosesTrackID = prevMeta.trackID
                savedGhostPosesAnchoredAtStartLine = true
                isSavedGhostPaceSynthetic = false
            }
            resetActiveRunRecordingBuffers(newInstanceID: tick.race_instance_id)
        } else if tickPhase == .countdown && (!currentLapTicks.isEmpty || bestCompletedLapMillis != nil) {
            resetActiveRunRecordingBuffers(newInstanceID: tick.race_instance_id)
        } else if sequenceDropped && activeLapStartClock60Hz != nil {
            currentLapDroppedSamples = true
        }

        let simClockAdvanced: Bool
        if playerPose.active && playerPose.in_race {
            simClockAdvanced = (lastProcessedSimClock60Hz != clock60)
            lastProcessedSimClock60Hz = clock60
        } else {
            simClockAdvanced = false
        }
        // Note: 800541C0.c:199-228 can set D_8017C940 = 1 (.paused) and still advance D_80091E74 & physics on that pause-entry step.
        let inLiveRace = playerPose.active
            && playerPose.in_race
            && (tickPhase == .racing || (tickPhase == .paused && simClockAdvanced))

        let padSample = XG2GhostPadTick(
            stickX: tick.stick_x,
            stickY: tick.stick_y,
            buttons: tick.buttons
        )

        // 1. Handle official engine completed-lap event (`800F3938.c:110-177`: valid on `.racing` and final-lap `.results`)
        if tick.completed_lap_ticks_60hz > 0,
           playerPose.active,
           playerPose.in_race,
           activeLapStartClock60Hz != nil {
            append30HzSampleToCurrentLap(padSample: padSample, pose: playerPose, clock60: clock60)
            let officialLapMs = Self.clockMillisFrom60HzDelta(UInt32(tick.completed_lap_ticks_60hz))
            if !currentLapTruncated,
               !currentLapDroppedSamples,
               !currentLapTicks.isEmpty,
               !currentLapPoses.isEmpty {
                lastInvalidatedCompletedLapReason = nil
                if bestCompletedLapMillis == nil || officialLapMs < bestCompletedLapMillis! {
                    bestCompletedLapMillis = officialLapMs
                    bestRunLapTicks = currentLapTicks
                    bestRunLapPoses = currentLapPoses
                    bestRunLapMeta = (trackID: currentTrackID, bikeID: currentBikeID, laps: 1)

                    // Arm local Best Lap Ghost trajectory automatically when no external challenge is loaded
                    if savedGhostRecording == nil {
                        savedGhostPoses = bestRunLapPoses
                        savedGhostPoseStep60Hz = 2
                        savedGhostPosesTrackID = currentTrackID
                        savedGhostPosesAnchoredAtStartLine = true
                        isSavedGhostPaceSynthetic = false
                    }
                }
            } else if bestCompletedLapMillis == nil {
                lastInvalidatedCompletedLapReason = currentLapDroppedSamples
                    ? "Completed lap dropped simulation ticks and cannot be shared as an official Lap Ghost."
                    : "Completed lap exceeded the maximum pose length and cannot be shared as an official Lap Ghost."
                ghostStatusBadge = "ERR"
            }
            // Start fresh buffers for the next lap at this exact start/finish crossing
            if tick.lap_start_clock_60hz >= 0 {
                let newLapStart = UInt32(tick.lap_start_clock_60hz)
                activeLapStartClock60Hz = newLapStart
                currentLapTicks.removeAll(keepingCapacity: true)
                currentLapPoses.removeAll(keepingCapacity: true)
                currentLapTruncated = false
                currentLapDroppedSamples = false
                nextGhostSampleClock60Hz = newLapStart
                if inLiveRace {
                    append30HzSampleToCurrentLap(padSample: padSample, pose: playerPose, clock60: clock60)
                }
            } else {
                activeLapStartClock60Hz = nil
            }
        } else if inLiveRace, tick.lap_start_clock_60hz >= 0 {
            let officialLapStart = UInt32(tick.lap_start_clock_60hz)
            if activeLapStartClock60Hz != officialLapStart {
                // Start-line crossing (or recovery reset after a reverse crossing in Time Trial 800F3938.c:181-184)
                activeLapStartClock60Hz = officialLapStart
                currentLapTicks.removeAll(keepingCapacity: true)
                currentLapPoses.removeAll(keepingCapacity: true)
                currentLapTruncated = false
                currentLapDroppedSamples = false
                nextGhostSampleClock60Hz = officialLapStart
            }
            append30HzSampleToCurrentLap(padSample: padSample, pose: playerPose, clock60: clock60)
        }

        guard isGhostHologramArmed, inLiveRace else {
            host.clearGhostPose()
            return
        }

        if let savedRec = savedGhostRecording, savedRec.trackID != currentTrackID {
            host.clearGhostPose()
            return
        }

        // Render the 3D Ghost Bike hologram ONLY from a genuine world-space trajectory (`savedGhostPoses`),
        // indexed by XG2's 60 Hz race clock, and clear cleanly once the ghost completes its lap/run.
        guard !savedGhostPoses.isEmpty,
              !isSavedGhostPaceSynthetic,
              savedGhostPosesTrackID == currentTrackID
        else {
            host.clearGhostPose()
            return
        }

        let startClock60: UInt32
        if savedGhostPosesAnchoredAtStartLine {
            guard tick.lap_start_clock_60hz >= 0 else {
                host.clearGhostPose()
                return
            }
            let lapAnchor = UInt32(tick.lap_start_clock_60hz)
            guard clock60 >= lapAnchor else {
                host.clearGhostPose()
                return
            }
            startClock60 = lapAnchor
        } else if let existingStart = ghostReplayStartClock60Hz, clock60 >= existingStart {
            startClock60 = existingStart
        } else {
            startClock60 = clock60
            ghostReplayStartClock60Hz = clock60
        }

        let step60 = max(1, savedGhostPoseStep60Hz)
        let poseIndex = Int((clock60 - startClock60) / step60)
        guard poseIndex < savedGhostPoses.count else {
            host.clearGhostPose()
            return
        }

        var ghostPose = savedGhostPoses[poseIndex]
        ghostPose.track_id = currentTrackID
        ghostPose.active = true
        ghostPose.in_race = true
        host.setGhostPose(ghostPose)
        ghostReplayTickIndex = poseIndex
    }
}
