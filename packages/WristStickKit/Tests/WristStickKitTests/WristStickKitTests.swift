import Foundation
import Testing
@testable import WristStickKit

@Suite("WristStickKit Motion, Recoil & UDP Tests")
struct WristStickKitTests {

    private static func deg(_ degrees: Double) -> Double {
        degrees * .pi / 180.0
    }

    @Test("Deadzone, full-lock saturation, zero-pose recentering, >80% auto-drift, and half-open [start, expiry) steer-lock interval")
    func steeringFilterDeadzoneSaturationZeroPoseAndDrift() {
        var filter = MotionSteeringFilter(
            configuration: MotionSteeringConfiguration(
                deadzoneDegrees: 2.0,
                fullLockDegrees: 18.0,
                maxStickMagnitude: 80,
                enableAutoDrift: true,
                autoDriftLockThreshold: 0.80
            )
        )

        let insideDeadzone = filter.update(with: MotionSample(timestamp: 0.00, rollRad: Self.deg(1.85)))
        #expect(insideDeadzone.stickX == 0)
        #expect(insideDeadzone.normalizedSteer == 0.0)
        #expect(!insideDeadzone.driftLeft && !insideDeadzone.driftRight)

        let fullRight = filter.update(with: MotionSample(timestamp: 0.01, rollRad: Self.deg(18.0)))
        #expect(fullRight.stickX == 80)
        #expect(abs(fullRight.normalizedSteer - 1.0) < 1e-9)
        #expect(fullRight.driftRight && !fullRight.driftLeft)

        let overLeft = filter.update(with: MotionSample(timestamp: 0.02, rollRad: Self.deg(-25.0)))
        #expect(overLeft.stickX == -80)
        #expect(overLeft.driftLeft && !overLeft.driftRight)

        let midRight = filter.update(with: MotionSample(timestamp: 0.03, rollRad: Self.deg(10.0)))
        #expect(midRight.stickX == 40)
        #expect(!midRight.driftRight && !midRight.driftLeft)

        // Pin half-open steer-lock interval [0.03, 0.18):
        // Held just before deadline (0.1799s), released at exact deadline (0.18s)
        filter.engageSteerLock(until: 0.18)
        let heldBeforeDeadline = filter.update(with: MotionSample(timestamp: 0.1799, rollRad: Self.deg(-18.0)))
        #expect(heldBeforeDeadline.isSteerLocked == true)
        #expect(heldBeforeDeadline.stickX == 40)

        let releasedAtDeadline = filter.update(with: MotionSample(timestamp: 0.18, rollRad: Self.deg(-18.0)))
        #expect(releasedAtDeadline.isSteerLocked == false)
        #expect(releasedAtDeadline.stickX == -80)

        // Zero-pose recentering
        filter.calibrateZeroPose(from: MotionSample(timestamp: 0.20, rollRad: Self.deg(12.0)))
        let recentered = filter.update(with: MotionSample(timestamp: 0.21, rollRad: Self.deg(13.2)))
        #expect(recentered.stickX == 0)
    }

    @Test("RecordedMotionSource CSV/JSON round-trip and generation invalidation on stop() or overlapping start()")
    func recordedMotionSourceRoundTripAndSessionInvalidation() throws {
        let recorder = RecordedMotionSource()
        for i in 0..<10 {
            recorder.record(
                MotionSample(
                    timestamp: Double(i) * 0.01,
                    rollRad: Double(i) * 0.05,
                    pitchRad: -0.02,
                    yawRad: 0.01,
                    userAccelX: 0.1,
                    userAccelY: -0.2,
                    userAccelZ: Double(i) * 0.5,
                    rotRateX: 0.3,
                    rotRateY: 0.4,
                    rotRateZ: 0.5
                )
            )
        }

        let csv = recorder.exportCSV()
        let fromCSV = try RecordedMotionSource(csvString: csv)
        #expect(fromCSV.recordedSamples.count == 10)

        let json = try recorder.exportJSON()
        let fromJSON = try RecordedMotionSource(jsonData: json)
        #expect(fromJSON.recordedSamples == recorder.recordedSamples)

        // Replacing an active session mid-replay immediately stops the older replay generation!
        final class RunBox: @unchecked Sendable {
            var run1Timestamps: [TimeInterval] = []
            var run2Timestamps: [TimeInterval] = []
        }
        let box = RunBox()
        fromCSV.start { sample in
            box.run1Timestamps.append(sample.timestamp)
            if box.run1Timestamps.count == 3 {
                // Starting a second session mid-callback must retire run 1 after this sample!
                fromCSV.start { s2 in
                    box.run2Timestamps.append(s2.timestamp)
                    if box.run2Timestamps.count == 2 {
                        fromCSV.stop()
                    }
                }
            }
        }
        #expect(box.run1Timestamps.count == 3)
        #expect(box.run2Timestamps.count == 2)
    }

    @Test("100 Hz synthetic recoil pulse (+2.2g then -1.9g rebound) fires once and freezes steering within <= 1 unit across 150 ms")
    func recoilPulseFiresExactlyOnceAndClampsSteeringDuringWiggle() {
        var filter = MotionSteeringFilter()
        var detector = RecoilImpulseDetector()

        let baseRollDeg = 6.0
        var baselineStickX: Int8 = 0
        var triggerTicks: [Int] = []
        var lockedWindowStickDiffs: [Int] = []

        for tick in 0..<100 {
            let t = Double(tick) * 0.01
            var rollDeg = baseRollDeg
            var recoilZ = 0.0
            var pitchRate = 0.0

            switch tick {
            case 20:
                recoilZ = 1.05
                rollDeg = baseRollDeg + 7.5
                pitchRate = 2.4
            case 21:
                recoilZ = 1.65
                rollDeg = baseRollDeg - 8.0
                pitchRate = 3.8
            case 22:
                recoilZ = 2.20
                rollDeg = baseRollDeg + 8.0
                pitchRate = 4.5
            case 23:
                recoilZ = 0.80
                rollDeg = baseRollDeg - 6.5
                pitchRate = 1.0
            case 24...27:
                recoilZ = -1.90
                rollDeg = baseRollDeg + (tick.isMultiple(of: 2) ? 8.0 : -8.0)
                pitchRate = -4.1
            case 28...31:
                recoilZ = (tick == 29) ? 1.92 : 0.4
                rollDeg = baseRollDeg + 5.5
            case 32...34:
                recoilZ = 0.0
                rollDeg = baseRollDeg - 7.5
            default:
                break
            }

            let sample = MotionSample(
                timestamp: t,
                rollRad: Self.deg(rollDeg),
                userAccelZ: recoilZ,
                rotRateX: pitchRate
            )

            let (steering, recoil) = detector.process(sample: sample, steeringFilter: &filter)

            if tick == 19 {
                baselineStickX = steering.stickX
                #expect(baselineStickX > 0)
            }
            if recoil.didTrigger {
                triggerTicks.append(tick)
            }
            if (20...34).contains(tick) {
                #expect(steering.isSteerLocked)
                let diff = abs(Int(steering.stickX) - Int(baselineStickX))
                lockedWindowStickDiffs.append(diff)
            }
        }

        #expect(triggerTicks == [22])
        #expect(lockedWindowStickDiffs.allSatisfy { $0 <= 1 })
    }

    @Test("Rebound crossing threshold inside cooldown does not fire at cooldown expiry, and hovering above preLockG does not extend 150 ms lock")
    func recoilBoundaryCooldownExpiryAndNonExtendingHover() {
        var detector = RecoilImpulseDetector()

        // Part A: Sol's exact boundary reproduction:
        // - Trigger at 1.000 s (cooldown until 1.250 s)
        // - Dip negative at 1.100 s (-1.9g)
        // - Rebound crosses threshold INSIDE cooldown at 1.240 s (1.85g) and continues rising at 1.250 s (2.10g)
        // Must NOT fire a second trigger at 1.250 s!
        _ = detector.evaluate(sample: MotionSample(timestamp: 0.990, rollRad: 0, userAccelZ: 0.0))
        let shot1 = detector.evaluate(sample: MotionSample(timestamp: 1.000, rollRad: 0, userAccelZ: 2.0))
        #expect(shot1.didTrigger == true)

        _ = detector.evaluate(sample: MotionSample(timestamp: 1.100, rollRad: 0, userAccelZ: -1.9))
        let insideCooldownHigh = detector.evaluate(sample: MotionSample(timestamp: 1.240, rollRad: 0, userAccelZ: 1.85))
        #expect(insideCooldownHigh.didTrigger == false)
        #expect(insideCooldownHigh.isInCooldown == true)

        let atExpiryStillRising = detector.evaluate(sample: MotionSample(timestamp: 1.250, rollRad: 0, userAccelZ: 2.10))
        #expect(atExpiryStillRising.didTrigger == false)
        #expect(atExpiryStillRising.isInCooldown == false)

        // Once hand genuinely returns to rest (< 0.45g) at 1.300 s, a fresh deliberate shot at 1.310 s fires cleanly!
        _ = detector.evaluate(sample: MotionSample(timestamp: 1.300, rollRad: 0, userAccelZ: 0.05))
        let genuineShot2 = detector.evaluate(sample: MotionSample(timestamp: 1.310, rollRad: 0, userAccelZ: 2.05))
        #expect(genuineShot2.didTrigger == true)

        // Part B: Hovering/oscillating above preLockG (0.9g .. 1.5g) without firing or relaxing below re-arm
        // must NOT extend the initial 150 ms steer-lock deadline!
        detector.reset()
        _ = detector.evaluate(sample: MotionSample(timestamp: 2.000, rollRad: 0, userAccelZ: 0.1))
        let preLockCross = detector.evaluate(sample: MotionSample(timestamp: 2.010, rollRad: 0, userAccelZ: 0.95))
        #expect(preLockCross.engagedSteerLock == true)
        let originalDeadline = try! #require(preLockCross.steerLockUntil)
        #expect(abs(originalDeadline - 2.160) < 1e-9)

        // Positive jerk oscillations between 1.0g and 1.4g across the next 200 ms:
        for step in 1...20 {
            let t = 2.010 + Double(step) * 0.010
            let z = step.isMultiple(of: 2) ? 1.40 : 1.00
            let ev = detector.evaluate(sample: MotionSample(timestamp: t, rollRad: 0, userAccelZ: z))
            #expect(ev.engagedSteerLock == false)
            if t < originalDeadline {
                #expect(ev.steerLockUntil == originalDeadline)
            } else {
                #expect(ev.steerLockUntil == nil)
            }
        }
    }

    @Test("Rapid ±18° chicane steering snaps without 1.8g recoil axis produce zero false missile triggers")
    func rapidChicaneSteeringSnapsProduceZeroFalseTriggers() {
        var filter = MotionSteeringFilter()
        var detector = RecoilImpulseDetector()

        var falseTriggers = 0
        var reachedLeftFullLock = false
        var reachedRightFullLock = false

        for tick in 0..<300 {
            let t = Double(tick) * 0.01
            let phase = 2.0 * .pi * 3.5 * t
            let rollRad = Self.deg(18.0) * sin(phase)
            let rollRate = Self.deg(18.0) * 2.0 * .pi * 3.5 * cos(phase)

            let sample = MotionSample(
                timestamp: t,
                rollRad: rollRad,
                userAccelX: 1.45 * cos(phase),
                userAccelY: 1.10 * sin(phase),
                userAccelZ: 0.55 * sin(2.0 * phase),
                rotRateX: 0.4 * cos(phase),
                rotRateY: 0.6 * sin(phase),
                rotRateZ: rollRate
            )

            let (steering, recoil) = detector.process(sample: sample, steeringFilter: &filter)
            if recoil.didTrigger {
                falseTriggers += 1
            }
            if steering.stickX == -80 { reachedLeftFullLock = true }
            if steering.stickX == 80 { reachedRightFullLock = true }
        }

        #expect(falseTriggers == 0)
        #expect(reachedLeftFullLock && reachedRightFullLock)
    }

    @Test("Golden 32-byte wire vectors, CRC-16/CCITT-FALSE standard vector, host restart replacement, and UDP loopback")
    func binaryPacketGoldenVectorsAndUDPLocalhostLoopback() async throws {
        // Standard CRC-16/CCITT-FALSE check vector ("123456789" -> 0x29B1)
        #expect(WristLinkWire.crc16(Array("123456789".utf8)) == 0x29B1)

        let controlOut = ControlPacket(
            sequence: 42,
            stickX: -64,
            stickY: 12,
            buttons: 0xA000,
            selectSlot: 3,
            flags: WristLinkWire.ControlFlags([.recoilImpulseFired, .driftLeft]).rawValue,
            timestampMicros: 123_456_789
        )
        let encodedControl = controlOut.encode()
        #expect(encodedControl.count == 32)
        // Pin little-endian magic 0x5753 -> literal wire bytes [0x53, 0x57] at offsets 0..1
        #expect(encodedControl[0] == 0x53 && encodedControl[1] == 0x57)
        #expect(encodedControl[2] == 0x01 && encodedControl[3] == 0x01)
        #expect(try ControlPacket.decode(from: encodedControl) == controlOut)

        var corrupted = encodedControl
        corrupted[8] ^= 0x01
        #expect(throws: WristLinkPacketError.self) {
            _ = try ControlPacket.decode(from: corrupted)
        }

        let telemetryOut = TelemetryPacket(
            sequence: 99,
            speedMph: 762.5,
            shieldNorm: 0.75,
            energyNorm: 0.50,
            pulseFlags: 0x01,
            lap: 2,
            totalLaps: 3,
            position: 1,
            isSupersonic: 1
        )
        let encodedTelemetry = telemetryOut.encode()
        #expect(encodedTelemetry.count == 32)
        #expect(encodedTelemetry[0] == 0x53 && encodedTelemetry[1] == 0x57)
        #expect(encodedTelemetry[2] == 0x01 && encodedTelemetry[3] == 0x02)
        #expect(try TelemetryPacket.decode(from: encodedTelemetry) == telemetryOut)

        // Verify host restart cleanly cancels/replaces prior listener and client reconnect retires old session
        let host = WristLinkHost()
        let client = WristLinkClient()
        defer {
            client.disconnect()
            host.stop()
        }

        let firstPort = try await host.start(port: 0, bonjourName: nil)
        #expect(firstPort > 0)
        // Second start() must tear down the first listener and bind a new session cleanly
        let boundPort = try await host.start(port: 0, bonjourName: nil)
        #expect(boundPort > 0)

        let controlStream = AsyncStream<ControlPacket> { continuation in
            host.onControlPacket = { packet in
                continuation.yield(packet)
            }
        }
        let telemetryStream = AsyncStream<TelemetryPacket> { continuation in
            client.onTelemetryPacket = { packet in
                continuation.yield(packet)
            }
        }

        // First connect, then immediately replace with a second connect to verify session replacement
        try await client.connect(host: "127.0.0.1", port: boundPort)
        try await client.connect(host: "127.0.0.1", port: boundPort)
        client.sendControl(controlOut)

        var controlIterator = controlStream.makeAsyncIterator()
        let receivedControl = await controlIterator.next()
        #expect(receivedControl == controlOut)

        host.sendTelemetry(telemetryOut)

        var telemetryIterator = telemetryStream.makeAsyncIterator()
        let receivedTelemetry = await telemetryIterator.next()
        #expect(receivedTelemetry == telemetryOut)
    }
}
