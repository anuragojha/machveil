import Foundation
import simd

/// Configuration for the orthogonal jerk-back recoil missile trigger.
public struct RecoilImpulseConfiguration: Sendable, Equatable {
    /// Unit vector defining the orthogonal recoil acceleration axis in device coordinates.
    /// Defaults to `+Z` (`(0, 0, 1)`), pointing out of the Watch/iPhone display toward the user's eyes.
    public var recoilAxis: SIMD3<Double>
    /// Rising recoil acceleration threshold in `g` that immediately freezes steering (default `0.9g`).
    public var preLockG: Double
    /// Duration in seconds to hold `MotionSteeringFilter` clamped after crossing `preLockG` (default `0.15s`).
    public var steerLockDuration: TimeInterval
    /// Peak recoil acceleration threshold in `g` required to fire the weapon impulse (default `1.8g`).
    public var triggerG: Double
    /// Minimum positive jerk `da/dt` in `g/s` required on the rising trigger edge (default `5.0 g/s`).
    public var minimumPositiveJerkGPerSec: Double
    /// Refractory cooldown in seconds after a trigger so the negative stopping rebound never double-fires (default `0.25s`).
    public var cooldownDuration: TimeInterval
    /// Optional pitch rotation-rate axis (`rotRateX` by default) monitored alongside linear recoil.
    public var pitchRotRateAxis: SIMD3<Double>

    public init(
        recoilAxis: SIMD3<Double> = SIMD3<Double>(0, 0, 1),
        preLockG: Double = 0.9,
        steerLockDuration: TimeInterval = 0.15,
        triggerG: Double = 1.8,
        minimumPositiveJerkGPerSec: Double = 5.0,
        cooldownDuration: TimeInterval = 0.25,
        pitchRotRateAxis: SIMD3<Double> = SIMD3<Double>(1, 0, 0)
    ) {
        let len = simd_length(recoilAxis)
        self.recoilAxis = len > 1e-9 ? (recoilAxis / len) : SIMD3<Double>(0, 0, 1)
        self.preLockG = max(0.1, preLockG)
        self.steerLockDuration = max(0.0, steerLockDuration)
        self.triggerG = max(self.preLockG, triggerG)
        self.minimumPositiveJerkGPerSec = max(0.0, minimumPositiveJerkGPerSec)
        self.cooldownDuration = max(0.0, cooldownDuration)
        let pitchLen = simd_length(pitchRotRateAxis)
        self.pitchRotRateAxis = pitchLen > 1e-9 ? (pitchRotRateAxis / pitchLen) : SIMD3<Double>(1, 0, 0)
    }
}

/// Per-sample evaluation result from `RecoilImpulseDetector`.
public struct RecoilImpulseEvent: Sendable, Equatable {
    /// True on the exact tick a recoil weapon impulse fires.
    public var didTrigger: Bool
    /// True on ticks where a fresh pre-lock crossing or shot engaged/anchored the 150 ms steer-lock clamp.
    public var engagedSteerLock: Bool
    /// Expiration timestamp for the 150 ms steer-lock clamp if active (`[start, steerLockUntil)`).
    public var steerLockUntil: TimeInterval?
    /// Projected linear acceleration along `recoilAxis` in `g`.
    public var recoilAccelerationG: Double
    /// Computed linear jerk `da/dt` along `recoilAxis` in `g/s`.
    public var recoilJerkGPerSec: Double
    /// Projected pitch rotation rate in `rad/s`.
    public var pitchRotationRateRadPerSec: Double
    /// True while inside the 250 ms post-trigger rebound cooldown window (`[trigger, trigger + cooldown)`).
    public var isInCooldown: Bool

    public init(
        didTrigger: Bool,
        engagedSteerLock: Bool,
        steerLockUntil: TimeInterval?,
        recoilAccelerationG: Double,
        recoilJerkGPerSec: Double,
        pitchRotationRateRadPerSec: Double,
        isInCooldown: Bool
    ) {
        self.didTrigger = didTrigger
        self.engagedSteerLock = engagedSteerLock
        self.steerLockUntil = steerLockUntil
        self.recoilAccelerationG = recoilAccelerationG
        self.recoilJerkGPerSec = recoilJerkGPerSec
        self.pitchRotationRateRadPerSec = pitchRotationRateRadPerSec
        self.isInCooldown = isInCooldown
    }
}

/// Detects sharp orthogonal recoil gestures, engaging a 150 ms pre-lock clamp on `MotionSteeringFilter`
/// on a fresh upward `preLockG` crossing and enforcing a 250 ms refractory cooldown against rebound spikes.
public struct RecoilImpulseDetector: Sendable {
    public var configuration: RecoilImpulseConfiguration

    private var previousTimestamp: TimeInterval?
    private var previousRecoilAccelG: Double = 0
    private var cooldownUntilTimestamp: TimeInterval?
    private var activeSteerLockUntil: TimeInterval?
    private var armedForRisingEdge: Bool = true
    private var preLockArmed: Bool = true
    private var wasInCooldownLastSample: Bool = false

    public init(configuration: RecoilImpulseConfiguration = .init()) {
        self.configuration = configuration
    }

    public mutating func reset() {
        previousTimestamp = nil
        previousRecoilAccelG = 0
        cooldownUntilTimestamp = nil
        activeSteerLockUntil = nil
        armedForRisingEdge = true
        preLockArmed = true
        wasInCooldownLastSample = false
    }

    /// Evaluates `sample` and automatically engages the 150 ms steer-lock clamp on `steeringFilter`
    /// *before* updating `steeringFilter`, ensuring wrist twitch on the rising recoil edge never swerves steering.
    public mutating func process(
        sample: MotionSample,
        steeringFilter: inout MotionSteeringFilter
    ) -> (steering: SteeringOutput, recoil: RecoilImpulseEvent) {
        let recoil = evaluate(sample: sample)
        if recoil.engagedSteerLock, let lockUntil = recoil.steerLockUntil {
            steeringFilter.engageSteerLock(until: lockUntil)
        }
        let steering = steeringFilter.update(with: sample)
        return (steering, recoil)
    }

    /// Evaluates `sample` for pre-lock clamping and impulse triggering.
    public mutating func evaluate(sample: MotionSample) -> RecoilImpulseEvent {
        let recoilAccel = simd_dot(sample.userAcceleration, configuration.recoilAxis)
        let pitchRotRate = simd_dot(sample.rotationRate, configuration.pitchRotRateAxis)
        let prevAccelBeforeSample = previousRecoilAccelG

        let jerk: Double
        if let prevT = previousTimestamp {
            let dt = sample.timestamp - prevT
            if dt > 1e-6 {
                jerk = (recoilAccel - prevAccelBeforeSample) / dt
            } else {
                jerk = 0
            }
        } else {
            jerk = recoilAccel > 0 ? (recoilAccel / 0.01) : 0
        }

        previousTimestamp = sample.timestamp
        previousRecoilAccelG = recoilAccel

        if let lockUntil = activeSteerLockUntil, sample.timestamp >= lockUntil {
            activeSteerLockUntil = nil
        }

        let inCooldown: Bool
        if let cdUntil = cooldownUntilTimestamp {
            if sample.timestamp < cdUntil {
                inCooldown = true
            } else {
                cooldownUntilTimestamp = nil
                inCooldown = false
            }
        } else {
            inCooldown = false
        }

        let rearmThreshold = configuration.preLockG * 0.5

        if inCooldown {
            // Suppress any re-arming during cooldown so an excursion that starts or crosses threshold
            // inside the 250 ms cooldown window cannot fire on the first post-cooldown sample.
            armedForRisingEdge = false
            preLockArmed = false
        } else {
            // Re-arm once acceleration rests below 0.5 * preLockG outside cooldown,
            // OR immediately at cooldown expiry if the preceding sample was already at rest (< 0.5 * preLockG).
            if recoilAccel < rearmThreshold || (wasInCooldownLastSample && prevAccelBeforeSample < rearmThreshold) {
                armedForRisingEdge = true
                preLockArmed = true
            }
        }

        // 150 ms Steer-Lock Clamp: engages ONCE per fresh upward crossing of preLockG (0.9g),
        // preventing sustained hovering above preLockG from extending the hold indefinitely.
        var engagedLock = false
        if !inCooldown && preLockArmed && recoilAccel >= configuration.preLockG && jerk > 0 {
            let targetLockUntil = sample.timestamp + configuration.steerLockDuration
            activeSteerLockUntil = max(activeSteerLockUntil ?? targetLockUntil, targetLockUntil)
            preLockArmed = false
            engagedLock = true
        }

        // Trigger & Rebound Cooldown: fires when recoilAccel >= triggerG (1.8g) with positive jerk da/dt
        var didTrigger = false
        if !inCooldown
            && armedForRisingEdge
            && recoilAccel >= configuration.triggerG
            && jerk > configuration.minimumPositiveJerkGPerSec
        {
            didTrigger = true
            armedForRisingEdge = false
            preLockArmed = false
            cooldownUntilTimestamp = sample.timestamp + configuration.cooldownDuration
            let targetLockUntil = sample.timestamp + configuration.steerLockDuration
            activeSteerLockUntil = max(activeSteerLockUntil ?? targetLockUntil, targetLockUntil)
            engagedLock = true
        }

        let finalInCooldown: Bool
        if let cdUntil = cooldownUntilTimestamp, sample.timestamp < cdUntil {
            finalInCooldown = true
        } else {
            finalInCooldown = false
        }
        wasInCooldownLastSample = finalInCooldown

        return RecoilImpulseEvent(
            didTrigger: didTrigger,
            engagedSteerLock: engagedLock,
            steerLockUntil: activeSteerLockUntil,
            recoilAccelerationG: recoilAccel,
            recoilJerkGPerSec: jerk,
            pitchRotationRateRadPerSec: pitchRotRate,
            isInCooldown: finalInCooldown
        )
    }
}
