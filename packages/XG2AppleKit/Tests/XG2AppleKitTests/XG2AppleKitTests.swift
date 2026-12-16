import Foundation
import SwiftUI
import Testing
import WristStickKit
import DuoDeckKit
@testable import XG2AppleKit

@Suite("XG2AppleKit Bridge, Mach-1 Haptics, Ghost Codec & Cockpit Tests")
struct XG2AppleKitTests {

    @Test("Mach1HapticsEngine ramps subsonic turbine, fires 1.0 Mach-1 boom at 748 -> 755 mph, and drops immediately to 0.0 supersonic silence")
    func mach1HapticsSonicBoomAndImmediateSupersonicSilence() {
        var engine = Mach1HapticsEngine()

        // 0 mph idle turbine hum -> [0.15 intensity, 0.20 sharpness]
        let idlePlan = engine.nextPlan(for: XG2LiveTelemetry(speedMph: 0, isSupersonic: false))
        #expect(abs(idlePlan.continuousIntensity - 0.15) < 1e-5)
        #expect(abs(idlePlan.continuousSharpness - 0.20) < 1e-5)
        #expect(!idlePlan.isSupersonicSilence)
        #expect(idlePlan.transients.isEmpty)

        // 748 mph subsonic peak right below Mach-1 barrier
        let subsonicPeak = engine.nextPlan(
            for: XG2LiveTelemetry(
                frameSeq: 100,
                speedMph: 748,
                isSupersonic: false
            )
        )
        #expect(subsonicPeak.continuousIntensity > 0.84 && subsonicPeak.continuousIntensity <= 0.85)
        #expect(subsonicPeak.continuousSharpness > 0.89 && subsonicPeak.continuousSharpness <= 0.90)
        #expect(!subsonicPeak.isSupersonicSilence)
        #expect(subsonicPeak.transients.isEmpty)

        // 748 -> 755 mph crossing sonic barrier: emits 1.0/1.0 Mach-1 shockwave AND immediate 0.0 continuous silence!
        let boomPlan = engine.nextPlan(
            for: XG2LiveTelemetry(
                frameSeq: 101,
                speedMph: 755,
                isSupersonic: true,
                pulseFlags: [.mach1Boom]
            )
        )
        #expect(boomPlan.continuousIntensity == 0.0)
        #expect(boomPlan.continuousSharpness == 0.0)
        #expect(boomPlan.isSupersonicSilence == true)
        #expect(
            boomPlan.transients == [
                HapticTransientCommand(kind: .mach1SonicShockwave, intensity: 1.0, sharpness: 1.0)
            ]
        )

        // Subsequent supersonic frame (790 mph): stays in 0.0 frictionless silence without re-booming,
        // while still emitting crisp weapon/shield/nitro transients when pulsed!
        let cruisingSupersonic = engine.nextPlan(
            for: XG2LiveTelemetry(
                frameSeq: 102,
                speedMph: 790,
                isSupersonic: true,
                pulseFlags: [.missileFired, .shieldHit, .nitroBoost]
            )
        )
        #expect(cruisingSupersonic.continuousIntensity == 0.0)
        #expect(cruisingSupersonic.isSupersonicSilence == true)
        #expect(cruisingSupersonic.transients.map(\.kind) == [.missileFired, .shieldHit, .nitroBoost])

        // Dropping back below Mach-1 (710 mph): turbine vibration resumes immediately
        let backSubsonic = engine.nextPlan(
            for: XG2LiveTelemetry(
                frameSeq: 103,
                speedMph: 710,
                isSupersonic: false
            )
        )
        #expect(backSubsonic.continuousIntensity > 0.80)
        #expect(!backSubsonic.isSupersonicSilence)
    }

    #if canImport(CoreHaptics) && (os(iOS) || os(macOS))
    @Test("Mach1CoreHapticsDriver serializes reset/stop/apply, honors stop intent, retries failed player starts, and isolates async stop generations")
    func coreHapticsDriverLifecycleAndRecovery() throws {
        struct MockHapticError: Error {}

        final class FakePlayer: HapticContinuousPlaying {
            var failNextStart = false
            var startCount = 0
            var stopCount = 0
            var lastIntensity: Float = -1

            func startImmediate() throws {
                if failNextStart {
                    failNextStart = false
                    throw MockHapticError()
                }
                startCount += 1
            }

            func stopImmediate() throws {
                stopCount += 1
            }

            func updateContinuous(intensity: Float, sharpness: Float) throws {
                lastIntensity = intensity
            }
        }

        final class FakeEngine: HapticEngineControlling, @unchecked Sendable {
            var onReset: (@Sendable () -> Void)?
            var onStopped: (@Sendable () -> Void)?
            var failNextStart = false
            var startCount = 0
            var pendingStopCompletions: [@Sendable () -> Void] = []
            let player = FakePlayer()

            func startSync() throws {
                if failNextStart {
                    failNextStart = false
                    throw MockHapticError()
                }
                startCount += 1
            }

            func stopAsync(completion: @escaping @Sendable () -> Void) {
                pendingStopCompletions.append(completion)
            }

            func makeContinuousTurbinePlayer() throws -> HapticContinuousPlaying {
                player
            }

            func playTransients(_ commands: [HapticTransientCommand]) throws {}
        }

        final class EngineFactory: @unchecked Sendable {
            var created: [FakeEngine] = []
            func make() -> FakeEngine {
                let e = FakeEngine()
                created.append(e)
                return e
            }
        }

        let factory = EngineFactory()
        let driver = Mach1CoreHapticsDriver(
            hardwareSupportsHaptics: { true },
            makeEngine: { factory.make() }
        )

        try driver.start()
        let engine1 = try #require(factory.created.first)
        #expect(driver.debugSnapshot.isEngineRunning == true)

        // 1. Throwing player.startImmediate() must NOT mark player active, allowing retry on next frame
        engine1.player.failNextStart = true
        let subsonicPlan = HapticFramePlan(
            continuousIntensity: 0.60,
            continuousSharpness: 0.55,
            isSupersonicSilence: false,
            transients: []
        )
        driver.apply(subsonicPlan)
        #expect(driver.debugSnapshot.isContinuousActive == false)
        #expect(engine1.player.startCount == 0)

        // Next frame retries and succeeds
        driver.apply(subsonicPlan)
        #expect(driver.debugSnapshot.isContinuousActive == true)
        #expect(engine1.player.startCount == 1)
        #expect(abs(engine1.player.lastIntensity - 0.60) < 1e-5)

        // 2. Throwing engine.startSync() inside resetHandler must leave isEngineRunning == false
        engine1.failNextStart = true
        engine1.onReset?()
        #expect(driver.debugSnapshot.isEngineRunning == false)

        // Subsequent reset succeeds while wantsPlayback == true
        engine1.onReset?()
        #expect(driver.debugSnapshot.isEngineRunning == true)

        // 3. Explicit stop() sets wantsPlayback = false; off-main resetHandler must NOT auto-restart!
        driver.stop()
        #expect(driver.debugSnapshot.wantsPlayback == false)
        #expect(driver.debugSnapshot.isEngineRunning == false)
        let startsBeforeResetAfterStop = engine1.startCount
        engine1.onReset?()
        #expect(engine1.startCount == startsBeforeResetAfterStop)
        #expect(driver.debugSnapshot.isEngineRunning == false)

        // 4. Restarting while engine1's async stop completion is still pending creates engine2
        // and completing engine1's delayed stop callback does NOT clobber engine2!
        try driver.start()
        #expect(factory.created.count == 2)
        let engine2 = factory.created[1]
        for pending in engine1.pendingStopCompletions {
            pending()
        }
        #expect(driver.debugSnapshot.isEngineRunning == true)
        driver.apply(subsonicPlan)
        #expect(engine2.player.startCount == 1)
    }
    #endif

    @Test("XG2GhostCodec compresses a full 3-minute 30 Hz race (5,400 ticks) under 2,500 bytes and decodes bit-exact")
    func ghostCodecThreeMinuteRaceCompressionAndBitExactRoundTrip() throws {
        var ticks: [XG2GhostPadTick] = []
        ticks.reserveCapacity(5_400)

        var currentSteer = 0
        for tick in 0..<5_400 {
            let lapTick = tick % 1_800
            let targetSteer: Int
            switch lapTick {
            case 0..<320:
                targetSteer = 0
            case 320..<520:
                targetSteer = 54
            case 520..<680:
                targetSteer = -80
            case 680..<980:
                targetSteer = 0
            case 980..<1160:
                targetSteer = 72
            case 1160..<1320:
                targetSteer = -68
            case 1320..<1560:
                targetSteer = 32
            default:
                targetSteer = 0
            }

            if currentSteer < targetSteer {
                currentSteer = min(targetSteer, currentSteer + 4)
            } else if currentSteer > targetSteer {
                currentSteer = max(targetSteer, currentSteer - 4)
            }

            var buttons: XG2ControllerButtons = [.a]
            if abs(currentSteer) >= 68 {
                buttons.insert(.r)
            }
            if (710..<740).contains(lapTick) {
                buttons.insert(.b)
            }
            if lapTick == 850 || lapTick == 1420 {
                buttons.insert(.z)
            }
            if lapTick == 60 {
                buttons.insert(.cUp)
            }

            let stickY: Int8 = (690..<730).contains(lapTick) ? -18 : 0
            ticks.append(
                XG2GhostPadTick(
                    stickX: Int8(clamping: currentSteer),
                    stickY: stickY,
                    buttons: buttons.rawValue
                )
            )
        }

        let recording = XG2GhostRecording(
            trackID: 4,
            bikeID: XG2BikeTheme.amberHazard.rawValue,
            laps: 3,
            tickRateHz: 30,
            bestLapMillis: 58_420,
            ticks: ticks
        )

        let binaryData = try XG2GhostCodec.encodeToData(recording)
        let ghostURL = try XG2GhostCodec.encodeToURL(recording)
        let urlByteSize = ghostURL.absoluteString.utf8.count

        #expect(ghostURL.scheme == "xg2")
        #expect(binaryData.count < 2_500)
        #expect(urlByteSize < 2_500)

        let decoded = try XG2GhostCodec.decode(from: ghostURL)
        #expect(decoded == recording)

        // Tamper test: corrupt 1 byte inside compressed payload and assert decode rejects it
        var corrupted = binaryData
        let mid = corrupted.count / 2
        corrupted[mid] ^= 0xFF
        #expect(throws: XG2GhostCodecError.self) {
            _ = try XG2GhostCodec.decode(from: corrupted)
        }
    }

    @Test("XG2GhostCodec enforces pre-allocation caps, trailing/truncated Deflate rejection, zero-tick strictness, and dynamic high-entropy streaming")
    func ghostCodecSecurityBoundsAndStreamCompleteness() throws {
        // 1. Empty 0-tick recording round-trips cleanly, but rejects any trailing bytes or non-zero RLE header
        let emptyRec = XG2GhostRecording(trackID: 1, bikeID: 2, laps: 1, ticks: [])
        let emptyData = try XG2GhostCodec.encodeToData(emptyRec)
        #expect(try XG2GhostCodec.decode(from: emptyData) == emptyRec)

        var emptyWithTrailing = emptyData
        emptyWithTrailing.append(0x00)
        #expect(throws: XG2GhostCodecError.decompressionFailed) {
            _ = try XG2GhostCodec.decode(from: emptyWithTrailing)
        }

        // 2. Forged header claiming huge tickCount (e.g. UInt32.max) is rejected BEFORE allocation
        var forgedTicks = [UInt8](emptyData)
        forgedTicks[12] = 0xFF
        forgedTicks[13] = 0xFF
        forgedTicks[14] = 0xFF
        forgedTicks[15] = 0x7F
        #expect(throws: XG2GhostCodecError.self) {
            _ = try XG2GhostCodec.decode(from: Data(forgedTicks))
        }

        // 3. Forged header claiming RLE length > tickCount * 8 is rejected BEFORE allocation
        let smallRec = XG2GhostRecording(
            trackID: 0,
            bikeID: 0,
            laps: 1,
            ticks: [XG2GhostPadTick(stickX: 12, stickY: -4, buttons: 0x8000)]
        )
        let smallData = try XG2GhostCodec.encodeToData(smallRec)
        var forgedRLE = [UInt8](smallData)
        // tickCount = 1 -> max allowed RLE = 8; set rawRLELength = 99
        forgedRLE[24] = 99
        forgedRLE[25] = 0
        forgedRLE[26] = 0
        forgedRLE[27] = 0
        #expect(throws: XG2GhostCodecError.self) {
            _ = try XG2GhostCodec.decode(from: Data(forgedRLE))
        }

        // 4. Trailing byte appended after a complete valid Deflate stream MUST fail decompression
        var trailingGarbage = smallData
        trailingGarbage.append(0x42)
        #expect(throws: XG2GhostCodecError.decompressionFailed) {
            _ = try XG2GhostCodec.decode(from: trailingGarbage)
        }

        // 5. Truncated Deflate stream MUST fail decompression
        let truncated = smallData.dropLast(2)
        #expect(throws: XG2GhostCodecError.decompressionFailed) {
            _ = try XG2GhostCodec.decode(from: Data(truncated))
        }

        // 5b. Overlong Deflate stream (header claims smaller rleByteLength than actual zlib stream produces) MUST fail
        let twoTickRec = XG2GhostRecording(
            trackID: 0,
            bikeID: 0,
            laps: 1,
            ticks: [
                XG2GhostPadTick(stickX: 10, stickY: 20, buttons: 0x8001),
                XG2GhostPadTick(stickX: 30, stickY: 40, buttons: 0x4002)
            ]
        )
        let twoTickData = try XG2GhostCodec.encodeToData(twoTickRec)
        var shrunkExpectedRLE = [UInt8](twoTickData)
        // Claim tickCount = 1 and rleByteLength = 4 while supplying an 8-byte zlib stream
        shrunkExpectedRLE[12] = 1
        shrunkExpectedRLE[24] = 4
        #expect(throws: XG2GhostCodecError.decompressionFailed) {
            _ = try XG2GhostCodec.decode(from: Data(shrunkExpectedRLE))
        }

        // 5c. RLE literal overflow (valid 6-byte zlib stream of non-zero literals when expectedPlanarCount == 4) MUST fail
        var literalOverflowSource = [UInt8](twoTickData)
        // Keep genuine 8-byte zlib stream (rleByteLength = 8 <= maxAllowed 8 for tickCount = 1),
        // so zlib succeeds with 8 literal bytes while zeroRunRLEDecode expects only 4 planar bytes!
        literalOverflowSource[12] = 1
        #expect(throws: XG2GhostCodecError.corruptedRLEStream) {
            _ = try XG2GhostCodec.decode(from: Data(literalOverflowSource))
        }

        // 6. Oversized URL rejected before Base64 decoding
        let hugeQuery = String(repeating: "A", count: XG2GhostCodec.maxEncodedURLLength + 32)
        let hugeURL = try #require(URL(string: "xg2://ghost/v1?d=\(hugeQuery)"))
        #expect(throws: XG2GhostCodecError.self) {
            _ = try XG2GhostCodec.decode(from: hugeURL)
        }

        // 7. High-entropy pseudo-random recording where RLE expands alternating zeros/literals
        // streams cleanly through deflateCompressStream & deflateDecompressStream without buffer failure
        var state: UInt32 = 0xC0FFEE42
        var noisyTicks: [XG2GhostPadTick] = []
        noisyTicks.reserveCapacity(12_000)
        for i in 0..<12_000 {
            state = state &* 1_664_525 &+ 1_013_904_223
            let sx: Int8 = i.isMultiple(of: 2) ? Int8(truncatingIfNeeded: state >> 24) : Int8(truncatingIfNeeded: state >> 16)
            let sy: Int8 = i.isMultiple(of: 3) ? 0 : Int8(truncatingIfNeeded: state >> 8)
            let btn: UInt16 = i.isMultiple(of: 2) ? UInt16(truncatingIfNeeded: state) : 0
            noisyTicks.append(XG2GhostPadTick(stickX: sx, stickY: sy, buttons: btn))
        }
        let noisyRec = XG2GhostRecording(trackID: 7, bikeID: 5, laps: 3, ticks: noisyTicks)
        let noisyEncoded = try XG2GhostCodec.encodeToData(noisyRec)
        let noisyDecoded = try XG2GhostCodec.decode(from: noisyEncoded)
        #expect(noisyDecoded == noisyRec)
    }

    @Test("C bridge struct interop, LiveXG2Bridge game-thread coherent telemetry relay, WristLink translation, and CyberBikeCockpitView")
    @MainActor
    func cStructBridgeInteropAndCockpitModels() {
        let slots: [XG2WeaponSlotState] = (0..<8).map { idx in
            switch idx {
            case 0: return XG2WeaponSlotState(slotIndex: 0, weapon: .homingMissile, ammo: 4)
            case 1: return XG2WeaponSlotState(slotIndex: 1, weapon: .railgun, ammo: 2)
            case 2: return XG2WeaponSlotState(slotIndex: 2, weapon: .sonicPulse, ammo: 1)
            default: return XG2WeaponSlotState(slotIndex: idx, weapon: .empty, ammo: 0)
            }
        }
        let telemetry = XG2LiveTelemetry(
            frameSeq: 777,
            phase: .racing,
            speedMph: 764.25,
            isSupersonic: true,
            shieldNorm: 0.82,
            weaponEnergyNorm: 0.64,
            activeWeaponSlot: 1,
            weaponSlots: slots,
            nitrosRemaining: 2,
            currentLap: 2,
            totalLaps: 3,
            racePosition: 1,
            bikeID: XG2BikeTheme.cobaltTurbine.rawValue,
            trackID: 3,
            pulseFlags: [.mach1Boom, .nitroBoost],
            radarBlips: [
                XG2RadarContact(normX: 0.0, normY: 0.1, headingRad: 1.57, bikeID: 1, rank: 1, isPlayer: true),
                XG2RadarContact(normX: -0.25, normY: -0.4, headingRad: 1.40, bikeID: 4, rank: 2, isPlayer: false)
            ]
        )

        let cSnapshot = telemetry.toCSnapshot()
        #expect(cSnapshot.frame_seq == 777)
        #expect(cSnapshot.phase == XG2_PHASE_RACING)
        #expect(cSnapshot.is_supersonic == true)
        #expect(cSnapshot.radar_count == 2)

        let roundTripped = XG2LiveTelemetry(cSnapshot: cSnapshot)
        #expect(roundTripped == telemetry)
        #expect(roundTripped.bikeTheme == .cobaltTurbine)

        let control = ControlPacket(
            sequence: 12,
            stickX: 55,
            stickY: 0,
            buttons: XG2ControllerButtons.a.rawValue,
            selectSlot: 1,
            flags: WristLinkWire.ControlFlags([.recoilImpulseFired, .driftRight]).rawValue
        )
        let pad = XG2LiveTelemetry.externalPad(from: control, autoThrottle: true)
        #expect(pad.stick_x == 55)
        #expect(pad.select_slot == 1)
        #expect(pad.active == 1)
        let decodedBtns = XG2ControllerButtons(rawValue: pad.buttons)
        #expect(decodedBtns.contains(.z) && decodedBtns.contains(.a) && decodedBtns.contains(.cRight) && decodedBtns.contains(.r))

        let bridge = MockXG2Bridge(initialTelemetry: telemetry)
        bridge.setExternalPad(playerIndex: 0, pad: pad)
        #expect(bridge.latestExternalPad(playerIndex: 0)?.stick_x == 55)
        #expect(bridge.requestQuickRace(trackID: 3, bikeID: 1, laps: 1))
        #expect(bridge.lastQuickRaceRequest?.trackID == 3)

        // Verify game-thread coherent telemetry relay used by LiveXG2Bridge
        let liveBridge = LiveXG2Bridge(
            readTelemetryFn: { _, outPtr in
                guard let outPtr else { return }
                var snap = XG2TelemetrySnapshot()
                snap.frame_seq = 901
                snap.phase = XG2_PHASE_RACING
                snap.speed_mph = 780.0
                snap.is_supersonic = true
                outPtr.pointee = snap
            }
        )
        let pumped = liveBridge.pumpTelemetryOnGameThread(playerIndex: 0)
        #expect(pumped.frameSeq == 901)
        #expect(liveBridge.readTelemetry(playerIndex: 0).speedMph == 780.0)

        let cockpit = CyberBikeCockpitView(telemetry: bridge.readTelemetry())
        _ = cockpit.body
    }
}
