@_exported import XG2AppleBridgeC
import Darwin
import DuoDeckKit
import Foundation
import SwiftUI
import WristStickKit

/// 64-bit supersonic cyber-racer controller button bitmask matching `XG2_BTN_*` in `xg2_apple_bridge.h`.
public struct XG2ControllerButtons: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    /// Use Pick-Up (standard secondary weapon / missile, `XG2_BTN_CRIGHT`).
    public static let cRight = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_CRIGHT))
    /// Drop Pick-Up (`XG2_BTN_CLEFT`).
    public static let cLeft  = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_CLEFT))
    /// Super Nitro boost (`XG2_BTN_CDOWN`).
    public static let cDown  = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_CDOWN))
    /// Reverse View (`XG2_BTN_CUP`).
    public static let cUp    = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_CUP))
    /// Quick Turn / air-brake drift (`XG2_BTN_R`).
    public static let r      = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_R))
    /// Rear-View Window (`XG2_BTN_L`).
    public static let l      = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_L))
    public static let dRight = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_DRIGHT))
    public static let dLeft  = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_DLEFT))
    public static let dDown  = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_DDOWN))
    public static let dUp    = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_DUP))
    public static let start  = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_START))
    /// Main turbine throttle / Accelerate (`XG2_BTN_Z`).
    public static let z      = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_Z))
    /// Mechanical brake & menu back (`XG2_BTN_B`).
    public static let b      = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_B))
    /// Primary twin pulse lasers & menu confirm (`XG2_BTN_A`).
    public static let a      = XG2ControllerButtons(rawValue: UInt16(XG2_BTN_A))
}

/// Edge-triggered haptic / gameplay pulse flags matching `XG2_PULSE_*` in `xg2_apple_bridge.h`.
public struct XG2PulseFlags: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let mach1Boom    = XG2PulseFlags(rawValue: UInt32(XG2_PULSE_MACH1_BOOM))
    public static let missileFired = XG2PulseFlags(rawValue: UInt32(XG2_PULSE_MISSILE_FIRED))
    public static let shieldHit    = XG2PulseFlags(rawValue: UInt32(XG2_PULSE_SHIELD_HIT))
    public static let nitroBoost   = XG2PulseFlags(rawValue: UInt32(XG2_PULSE_NITRO_BOOST))
    public static let energyPool   = XG2PulseFlags(rawValue: UInt32(XG2_PULSE_ENERGY_POOL))
}

/// Game screen / mode phase mirroring `XG2GamePhase`.
public enum XG2Phase: UInt32, Sendable, Equatable, CaseIterable {
    case bootOrAttract = 0
    case frontendMenu = 1
    case countdown = 2
    case racing = 3
    case paused = 4
    case results = 5

    public init(cPhase: XG2GamePhase) {
        self = XG2Phase(rawValue: cPhase.rawValue) ?? .bootOrAttract
    }

    public var cPhase: XG2GamePhase {
        XG2GamePhase(rawValue: rawValue)
    }
}

/// Generic cyber-bike chassis color palettes and tactical cockpit themes (`0..11`).
public enum XG2BikeTheme: UInt8, Sendable, Equatable, CaseIterable, Identifiable {
    case cyanFlux = 0
    case cobaltTurbine = 1
    case amberHazard = 2
    case acidVolt = 3
    case crimsonLaser = 4
    case ultravioletPulse = 5
    case bioTeal = 6
    case phosphorEmerald = 7
    case afterburnerOrange = 8
    case cryoChrome = 9
    case solarYellow = 10
    case hyperionPrism = 11

    public var id: UInt8 { rawValue }

    public static func theme(forBikeID bikeID: UInt8) -> XG2BikeTheme {
        let count = UInt8(allCases.count)
        return XG2BikeTheme(rawValue: bikeID % count) ?? .cyanFlux
    }

    public var displayName: String {
        switch self {
        case .cyanFlux:          return "Cyan Flux"
        case .cobaltTurbine:     return "Cobalt Turbine"
        case .amberHazard:       return "Amber Hazard"
        case .acidVolt:          return "Acid Volt"
        case .crimsonLaser:      return "Crimson Laser"
        case .ultravioletPulse:  return "Ultraviolet Pulse"
        case .bioTeal:           return "Bio Teal"
        case .phosphorEmerald:   return "Phosphor Emerald"
        case .afterburnerOrange: return "Afterburner Orange"
        case .cryoChrome:        return "Cryo Chrome"
        case .solarYellow:       return "Solar Yellow"
        case .hyperionPrism:     return "Hyperion Prism"
        }
    }

    public var primaryRGB: (Double, Double, Double) {
        switch self {
        case .cyanFlux:          return (0.00, 0.94, 1.00) // Electric cyan
        case .cobaltTurbine:     return (0.22, 0.56, 1.00) // Turbine cobalt
        case .amberHazard:       return (1.00, 0.78, 0.08) // Hazard gold
        case .acidVolt:          return (0.56, 1.00, 0.12) // Acid green
        case .crimsonLaser:      return (1.00, 0.18, 0.28) // Crimson laser
        case .ultravioletPulse:  return (0.90, 0.20, 1.00) // Ultraviolet magenta
        case .bioTeal:           return (0.08, 0.88, 0.68) // Bio teal
        case .phosphorEmerald:   return (0.16, 0.96, 0.42) // Phosphor emerald
        case .afterburnerOrange: return (1.00, 0.36, 0.10) // Afterburner blood-orange
        case .cryoChrome:        return (0.64, 0.88, 1.00) // Cryo chrome blue
        case .solarYellow:       return (1.00, 0.90, 0.20) // Solar yellow
        case .hyperionPrism:     return (0.86, 0.98, 1.00) // Hyperion prism white
        }
    }

    public var secondaryRGB: (Double, Double, Double) {
        switch self {
        case .cyanFlux:          return (0.95, 0.25, 0.90)
        case .cobaltTurbine:     return (1.00, 0.58, 0.12)
        case .amberHazard:       return (0.30, 0.82, 1.00)
        case .acidVolt:          return (0.98, 0.84, 0.10)
        case .crimsonLaser:      return (1.00, 0.68, 0.16)
        case .ultravioletPulse:  return (0.24, 0.88, 1.00)
        case .bioTeal:           return (0.62, 1.00, 0.24)
        case .phosphorEmerald:   return (0.00, 0.82, 0.92)
        case .afterburnerOrange: return (1.00, 0.80, 0.22)
        case .cryoChrome:        return (0.32, 0.52, 1.00)
        case .solarYellow:       return (1.00, 0.32, 0.16)
        case .hyperionPrism:     return (0.18, 0.84, 1.00)
        }
    }

    public var primaryColor: Color {
        let (r, g, b) = primaryRGB
        return Color(red: r, green: g, blue: b)
    }

    public var secondaryColor: Color {
        let (r, g, b) = secondaryRGB
        return Color(red: r, green: g, blue: b)
    }

    public var deckBackgroundColor: Color {
        let (r, g, b) = primaryRGB
        return Color(red: r * 0.08, green: g * 0.08, blue: max(0.06, b * 0.10))
    }
}

/// Secondary tactical weapon ordinance categories.
public enum XG2WeaponType: UInt8, Sendable, Equatable, CaseIterable {
    case empty = 0
    case homingMissile = 1
    case railgun = 2
    case laserMine = 3
    case rearMortar = 4
    case starburst = 5
    case sonicPulse = 6
    case ionCannon = 7
    case smartBomb = 8
    case leechBeam = 9

    public static func from(rawID: UInt8) -> XG2WeaponType {
        XG2WeaponType(rawValue: rawID) ?? .homingMissile
    }

    public var displayName: String {
        switch self {
        case .empty:         return "Empty Slot"
        case .homingMissile: return "Homing Missile"
        case .railgun:       return "Railgun"
        case .laserMine:     return "Laser Mine"
        case .rearMortar:    return "Rear Mortar"
        case .starburst:     return "Starburst"
        case .sonicPulse:    return "Sonic Pulse"
        case .ionCannon:     return "Ion Cannon"
        case .smartBomb:     return "Smart Bomb"
        case .leechBeam:     return "Leech Beam"
        }
    }

    public var shortCode: String {
        switch self {
        case .empty:         return "--"
        case .homingMissile: return "HM"
        case .railgun:       return "RG"
        case .laserMine:     return "LM"
        case .rearMortar:    return "RM"
        case .starburst:     return "SB"
        case .sonicPulse:    return "SP"
        case .ionCannon:     return "IC"
        case .smartBomb:     return "MB"
        case .leechBeam:     return "LB"
        }
    }

    public var symbolName: String {
        switch self {
        case .empty:         return "circle.dotted"
        case .homingMissile: return "scope"
        case .railgun:       return "bolt.horizontal.fill"
        case .laserMine:     return "diamond.fill"
        case .rearMortar:    return "arrow.down.to.line.compact"
        case .starburst:     return "sparkles"
        case .sonicPulse:    return "dot.radiowaves.left.and.right"
        case .ionCannon:     return "rays"
        case .smartBomb:     return "burst.fill"
        case .leechBeam:     return "waveform.path.ecg"
        }
    }
}

/// Typed Swift value wrapper around `XG2RadarBlip`.
public struct XG2RadarContact: Sendable, Equatable {
    public var normX: Float
    public var normY: Float
    public var headingRad: Float
    public var bikeID: UInt8
    public var rank: UInt8
    public var isPlayer: Bool
    public var isAlive: Bool

    public init(
        normX: Float,
        normY: Float,
        headingRad: Float = 0,
        bikeID: UInt8 = 0,
        rank: UInt8 = 1,
        isPlayer: Bool = false,
        isAlive: Bool = true
    ) {
        self.normX = normX
        self.normY = normY
        self.headingRad = headingRad
        self.bikeID = bikeID
        self.rank = rank
        self.isPlayer = isPlayer
        self.isAlive = isAlive
    }

    public init(cBlip: XG2RadarBlip) {
        self.normX = cBlip.norm_x
        self.normY = cBlip.norm_y
        self.headingRad = cBlip.heading_rad
        self.bikeID = cBlip.bike_id
        self.rank = cBlip.rank
        self.isPlayer = cBlip.is_player != 0
        self.isAlive = cBlip.alive != 0
    }

    public var cBlip: XG2RadarBlip {
        XG2RadarBlip(
            norm_x: normX,
            norm_y: normY,
            heading_rad: headingRad,
            bike_id: bikeID,
            rank: rank,
            is_player: isPlayer ? 1 : 0,
            alive: isAlive ? 1 : 0
        )
    }
}

/// State of one of the 8 secondary weapon bay slots.
public struct XG2WeaponSlotState: Sendable, Equatable, Identifiable {
    public var slotIndex: Int
    public var weapon: XG2WeaponType
    public var ammo: UInt8

    public var id: Int { slotIndex }

    public init(slotIndex: Int, weapon: XG2WeaponType = .empty, ammo: UInt8 = 0) {
        self.slotIndex = slotIndex
        self.weapon = weapon
        self.ammo = ammo
    }
}

/// Typed Swift live telemetry snapshot mirroring `XG2TelemetrySnapshot` in `xg2_apple_bridge.h`.
public struct XG2LiveTelemetry: Sendable, Equatable {
    public static let weaponSlotCount = 8
    public static let maxRadarBlips = 12

    public var frameSeq: UInt32
    public var phase: XG2Phase
    public var speedMph: Float
    public var isSupersonic: Bool
    public var shieldNorm: Float
    public var weaponEnergyNorm: Float
    public var activeWeaponSlot: UInt8
    public var weaponSlots: [XG2WeaponSlotState]
    public var nitrosRemaining: UInt8
    public var currentLap: UInt8
    public var totalLaps: UInt8
    public var racePosition: UInt8
    public var bikeID: UInt8
    public var trackID: UInt8
    public var pulseFlags: XG2PulseFlags
    public var radarBlips: [XG2RadarContact]

    public var bikeTheme: XG2BikeTheme {
        XG2BikeTheme.theme(forBikeID: bikeID)
    }

    public init(
        frameSeq: UInt32 = 0,
        phase: XG2Phase = .racing,
        speedMph: Float = 0,
        isSupersonic: Bool = false,
        shieldNorm: Float = 1.0,
        weaponEnergyNorm: Float = 1.0,
        activeWeaponSlot: UInt8 = 0,
        weaponSlots: [XG2WeaponSlotState]? = nil,
        nitrosRemaining: UInt8 = 3,
        currentLap: UInt8 = 1,
        totalLaps: UInt8 = 3,
        racePosition: UInt8 = 1,
        bikeID: UInt8 = 0,
        trackID: UInt8 = 0,
        pulseFlags: XG2PulseFlags = [],
        radarBlips: [XG2RadarContact] = []
    ) {
        self.frameSeq = frameSeq
        self.phase = phase
        self.speedMph = speedMph
        self.isSupersonic = isSupersonic
        self.shieldNorm = shieldNorm
        self.weaponEnergyNorm = weaponEnergyNorm
        self.activeWeaponSlot = activeWeaponSlot
        if let weaponSlots, weaponSlots.count == Self.weaponSlotCount {
            self.weaponSlots = weaponSlots
        } else {
            var normalized = (0..<Self.weaponSlotCount).map { XG2WeaponSlotState(slotIndex: $0) }
            if let weaponSlots {
                for item in weaponSlots where (0..<Self.weaponSlotCount).contains(item.slotIndex) {
                    normalized[item.slotIndex] = item
                }
            }
            self.weaponSlots = normalized
        }
        self.nitrosRemaining = nitrosRemaining
        self.currentLap = currentLap
        self.totalLaps = totalLaps
        self.racePosition = racePosition
        self.bikeID = bikeID
        self.trackID = trackID
        self.pulseFlags = pulseFlags
        self.radarBlips = Array(radarBlips.prefix(Self.maxRadarBlips))
    }

    public init(cSnapshot: XG2TelemetrySnapshot) {
        let ammos: [UInt8] = withUnsafeBytes(of: cSnapshot.weapon_ammo) { Array($0) }
        let types: [UInt8] = withUnsafeBytes(of: cSnapshot.weapon_type) { Array($0) }
        let slots: [XG2WeaponSlotState] = (0..<Self.weaponSlotCount).map { idx in
            XG2WeaponSlotState(
                slotIndex: idx,
                weapon: XG2WeaponType.from(rawID: idx < types.count ? types[idx] : 0),
                ammo: idx < ammos.count ? ammos[idx] : 0
            )
        }

        let count = min(Int(cSnapshot.radar_count), Self.maxRadarBlips)
        let blips: [XG2RadarContact] = withUnsafePointer(to: cSnapshot.radar) { tuplePtr in
            tuplePtr.withMemoryRebound(to: XG2RadarBlip.self, capacity: Self.maxRadarBlips) { bufPtr in
                (0..<count).map { XG2RadarContact(cBlip: bufPtr[$0]) }
            }
        }

        self.init(
            frameSeq: cSnapshot.frame_seq,
            phase: XG2Phase(cPhase: cSnapshot.phase),
            speedMph: cSnapshot.speed_mph,
            isSupersonic: cSnapshot.is_supersonic,
            shieldNorm: cSnapshot.shield_norm,
            weaponEnergyNorm: cSnapshot.weapon_energy_norm,
            activeWeaponSlot: cSnapshot.active_weapon_slot,
            weaponSlots: slots,
            nitrosRemaining: cSnapshot.nitros_remaining,
            currentLap: cSnapshot.current_lap,
            totalLaps: cSnapshot.total_laps,
            racePosition: cSnapshot.race_position,
            bikeID: cSnapshot.bike_id,
            trackID: cSnapshot.track_id,
            pulseFlags: XG2PulseFlags(rawValue: cSnapshot.pulse_flags),
            radarBlips: blips
        )
    }

    public func toCSnapshot() -> XG2TelemetrySnapshot {
        var snapshot = XG2TelemetrySnapshot()
        snapshot.frame_seq = frameSeq
        snapshot.phase = phase.cPhase
        snapshot.speed_mph = speedMph
        snapshot.is_supersonic = isSupersonic
        snapshot.shield_norm = shieldNorm
        snapshot.weapon_energy_norm = weaponEnergyNorm
        snapshot.active_weapon_slot = activeWeaponSlot
        snapshot.nitros_remaining = nitrosRemaining
        snapshot.current_lap = currentLap
        snapshot.total_laps = totalLaps
        snapshot.race_position = racePosition
        snapshot.bike_id = bikeID
        snapshot.track_id = trackID
        snapshot.pulse_flags = pulseFlags.rawValue

        withUnsafeMutableBytes(of: &snapshot.weapon_ammo) { rawBuf in
            for i in 0..<min(Self.weaponSlotCount, weaponSlots.count) {
                rawBuf[i] = weaponSlots[i].ammo
            }
        }
        withUnsafeMutableBytes(of: &snapshot.weapon_type) { rawBuf in
            for i in 0..<min(Self.weaponSlotCount, weaponSlots.count) {
                rawBuf[i] = weaponSlots[i].weapon.rawValue
            }
        }

        let count = min(Self.maxRadarBlips, radarBlips.count)
        snapshot.radar_count = UInt8(count)
        withUnsafeMutablePointer(to: &snapshot.radar) { tuplePtr in
            tuplePtr.withMemoryRebound(to: XG2RadarBlip.self, capacity: Self.maxRadarBlips) { bufPtr in
                for i in 0..<count {
                    bufPtr[i] = radarBlips[i].cBlip
                }
            }
        }
        return snapshot
    }

    /// Converts this snapshot into a 32-byte `WristStickKit.TelemetryPacket` for Apple Watch streaming.
    public func toWristTelemetryPacket(sequence: UInt32? = nil) -> TelemetryPacket {
        TelemetryPacket(
            sequence: sequence ?? frameSeq,
            speedMph: speedMph,
            shieldNorm: shieldNorm,
            energyNorm: weaponEnergyNorm,
            pulseFlags: pulseFlags.rawValue,
            lap: currentLap,
            totalLaps: totalLaps,
            position: racePosition,
            isSupersonic: isSupersonic ? 1 : 0
        )
    }

    /// Translates an incoming 32-byte `WristStickKit.ControlPacket` into a C `XG2ExternalPad`
    /// using standard 64-bit control mapping (`Z` = Accelerate, `A` = Primary pulse laser,
    /// `C-Right` = Use Pick-Up secondary weapon, `R` = Quick Turn / drift).
    public static func externalPad(
        from control: ControlPacket,
        autoThrottle: Bool = false
    ) -> XG2ExternalPad {
        var btns = XG2ControllerButtons(rawValue: control.buttons)
        let flags = WristLinkWire.ControlFlags(rawValue: control.flags)
        if flags.contains(.recoilImpulseFired) {
            btns.insert(.cRight)
        }
        if flags.contains(.driftLeft) || flags.contains(.driftRight) {
            btns.insert(.r)
        }
        if autoThrottle {
            btns.insert(.z)
        }
        return XG2ExternalPad(
            stick_x: control.stickX,
            stick_y: control.stickY,
            buttons: btns.rawValue,
            select_slot: control.selectSlot,
            active: 1,
            reserved: 0
        )
    }
}

/// Mockable Swift interface over the C `xg2_bridge_*` runtime boundary.
public protocol XG2BridgeControlling: Sendable {
    func setExternalPad(playerIndex: Int, pad: XG2ExternalPad)
    func readTelemetry(playerIndex: Int) -> XG2LiveTelemetry
    func setViewportConfig(_ config: XG2ViewportConfig)
    func getViewportConfig() -> XG2ViewportConfig
    @discardableResult
    func requestQuickRace(trackID: UInt8, bikeID: UInt8, laps: UInt8) -> Bool
}

/// Thread-safe in-memory implementation of `XG2BridgeControlling` for unit testing and SwiftUI previews.
public final class MockXG2Bridge: XG2BridgeControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var padsByPlayer: [Int: XG2ExternalPad] = [:]
    private var telemetryByPlayer: [Int: XG2LiveTelemetry] = [:]
    private var viewportConfig = XG2ViewportConfig(
        suppress_n64_hud: false,
        enable_rear_mirror: false,
        enable_edr_neon: true,
        edr_headroom_peak: 2.0
    )
    private var _lastQuickRaceRequest: (trackID: UInt8, bikeID: UInt8, laps: UInt8)?

    public var lastQuickRaceRequest: (trackID: UInt8, bikeID: UInt8, laps: UInt8)? {
        lock.lock()
        defer { lock.unlock() }
        return _lastQuickRaceRequest
    }

    public init(initialTelemetry: XG2LiveTelemetry = .init()) {
        self.telemetryByPlayer[0] = initialTelemetry
    }

    public func setExternalPad(playerIndex: Int, pad: XG2ExternalPad) {
        lock.lock()
        padsByPlayer[playerIndex] = pad
        lock.unlock()
    }

    public func latestExternalPad(playerIndex: Int = 0) -> XG2ExternalPad? {
        lock.lock()
        defer { lock.unlock() }
        return padsByPlayer[playerIndex]
    }

    public func writeTelemetry(_ telemetry: XG2LiveTelemetry, playerIndex: Int = 0) {
        lock.lock()
        telemetryByPlayer[playerIndex] = telemetry
        lock.unlock()
    }

    public func readTelemetry(playerIndex: Int = 0) -> XG2LiveTelemetry {
        lock.lock()
        defer { lock.unlock() }
        return telemetryByPlayer[playerIndex] ?? .init()
    }

    public func setViewportConfig(_ config: XG2ViewportConfig) {
        lock.lock()
        viewportConfig = config
        lock.unlock()
    }

    public func getViewportConfig() -> XG2ViewportConfig {
        lock.lock()
        defer { lock.unlock() }
        return viewportConfig
    }

    @discardableResult
    public func requestQuickRace(trackID: UInt8, bikeID: UInt8, laps: UInt8) -> Bool {
        lock.lock()
        _lastQuickRaceRequest = (trackID, bikeID, laps)
        lock.unlock()
        return true
    }
}

/// Thread-safe snapshot broker enforcing the C bridge ownership contract:
/// `xg2_bridge_read_telemetry` reads live C game state and MUST ONLY be sampled on the
/// deterministic game-simulation tick thread via `publishFromGameThread(...)`, while UI
/// (`CyberBikeCockpitView`), `Mach1HapticsEngine`, and `WristLinkHost` threads read the
/// latest coherent immutable `XG2LiveTelemetry` snapshot lock-safely via `latestSnapshot(playerIndex:)`.
public final class XG2CoherentTelemetryRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshotsByPlayer: [Int: XG2LiveTelemetry] = [:]

    public init(initialSnapshot: XG2LiveTelemetry = .init()) {
        self.snapshotsByPlayer[0] = initialSnapshot
    }

    /// Invoked exclusively at the end of a game-thread tick to publish a coherent snapshot.
    public func publishFromGameThread(_ snapshot: XG2LiveTelemetry, playerIndex: Int = 0) {
        lock.lock()
        snapshotsByPlayer[playerIndex] = snapshot
        lock.unlock()
    }

    /// Invoked from the game-thread tick using the raw C bridge reader function pointer.
    public func sampleFromGameThread(
        playerIndex: Int = 0,
        using cReader: (Int32, UnsafeMutablePointer<XG2TelemetrySnapshot>) -> Void
    ) -> XG2LiveTelemetry {
        var raw = XG2TelemetrySnapshot()
        cReader(Int32(playerIndex), &raw)
        let typed = XG2LiveTelemetry(cSnapshot: raw)
        publishFromGameThread(typed, playerIndex: playerIndex)
        return typed
    }

    /// Safe to read from `@MainActor` SwiftUI, `CoreHaptics`, or `WristLinkHost` UDP queues.
    public func latestSnapshot(playerIndex: Int = 0) -> XG2LiveTelemetry {
        lock.lock()
        defer { lock.unlock() }
        return snapshotsByPlayer[playerIndex] ?? .init()
    }
}

/// Live `XG2BridgeControlling` adapter binding `xg2_bridge_*` C functions loaded in the current process
/// and routing cross-thread telemetry reads through `XG2CoherentTelemetryRelay` so UI/network threads
/// never read unsynchronized C game memory directly.
public final class LiveXG2Bridge: XG2BridgeControlling, @unchecked Sendable {
    public typealias SetPadFn = @convention(c) (Int32, UnsafePointer<XG2ExternalPad>?) -> Void
    public typealias ReadTelemetryFn = @convention(c) (Int32, UnsafeMutablePointer<XG2TelemetrySnapshot>?) -> Void
    public typealias SetViewportFn = @convention(c) (UnsafePointer<XG2ViewportConfig>?) -> Void
    public typealias GetViewportFn = @convention(c) (UnsafeMutablePointer<XG2ViewportConfig>?) -> Void
    public typealias QuickRaceFn = @convention(c) (UInt8, UInt8, UInt8) -> Bool

    private let setPadFn: SetPadFn?
    private let readTelemetryFn: ReadTelemetryFn?
    private let setViewportFn: SetViewportFn?
    private let getViewportFn: GetViewportFn?
    private let quickRaceFn: QuickRaceFn?
    public let telemetryRelay: XG2CoherentTelemetryRelay
    private let viewportLock = NSLock()
    private var cachedViewport = XG2ViewportConfig(
        suppress_n64_hud: false,
        enable_rear_mirror: false,
        enable_edr_neon: true,
        edr_headroom_peak: 2.0
    )

    public init(
        telemetryRelay: XG2CoherentTelemetryRelay = .init(),
        setPadFn: SetPadFn? = nil,
        readTelemetryFn: ReadTelemetryFn? = nil,
        setViewportFn: SetViewportFn? = nil,
        getViewportFn: GetViewportFn? = nil,
        quickRaceFn: QuickRaceFn? = nil
    ) {
        self.telemetryRelay = telemetryRelay
        let handle = dlopen(nil, RTLD_LAZY)
        self.setPadFn = setPadFn ?? Self.resolve(handle, "xg2_bridge_set_external_pad", as: SetPadFn.self)
        self.readTelemetryFn = readTelemetryFn ?? Self.resolve(handle, "xg2_bridge_read_telemetry", as: ReadTelemetryFn.self)
        self.setViewportFn = setViewportFn ?? Self.resolve(handle, "xg2_bridge_set_viewport_config", as: SetViewportFn.self)
        self.getViewportFn = getViewportFn ?? Self.resolve(handle, "xg2_bridge_get_viewport_config", as: GetViewportFn.self)
        self.quickRaceFn = quickRaceFn ?? Self.resolve(handle, "xg2_bridge_request_quick_race", as: QuickRaceFn.self)
    }

    public var isLinkedToRuntime: Bool {
        setPadFn != nil && readTelemetryFn != nil
    }

    public func setExternalPad(playerIndex: Int, pad: XG2ExternalPad) {
        var copy = pad
        setPadFn?(Int32(playerIndex), &copy)
    }

    /// Call exclusively once per tick on the `XG2Core` game simulation thread to sample
    /// `xg2_bridge_read_telemetry` safely and publish an immutable snapshot for UI/UDP readers.
    @discardableResult
    public func pumpTelemetryOnGameThread(playerIndex: Int = 0) -> XG2LiveTelemetry {
        guard let readTelemetryFn else {
            return telemetryRelay.latestSnapshot(playerIndex: playerIndex)
        }
        return telemetryRelay.sampleFromGameThread(playerIndex: playerIndex) { idx, outPtr in
            readTelemetryFn(idx, outPtr)
        }
    }

    /// Thread-safe coherent telemetry read for UI, Haptics, and WristLink UDP queues.
    public func readTelemetry(playerIndex: Int = 0) -> XG2LiveTelemetry {
        telemetryRelay.latestSnapshot(playerIndex: playerIndex)
    }

    public func setViewportConfig(_ config: XG2ViewportConfig) {
        viewportLock.lock()
        cachedViewport = config
        viewportLock.unlock()
        var copy = config
        setViewportFn?(&copy)
    }

    public func getViewportConfig() -> XG2ViewportConfig {
        if let getViewportFn {
            var out = XG2ViewportConfig()
            getViewportFn(&out)
            return out
        }
        viewportLock.lock()
        defer { viewportLock.unlock() }
        return cachedViewport
    }

    @discardableResult
    public func requestQuickRace(trackID: UInt8, bikeID: UInt8, laps: UInt8) -> Bool {
        quickRaceFn?(trackID, bikeID, laps) ?? false
    }

    private static func resolve<T>(_ handle: UnsafeMutableRawPointer?, _ symbol: String, as type: T.Type) -> T? {
        guard let sym = dlsym(handle, symbol) else { return nil }
        return unsafeBitCast(sym, to: T.self)
    }
}
