import Foundation

/// Configuration for viewing-plane lateral tilt steering.
///
/// Designed so the Apple Watch face remains aimed toward the user's eyes while steering
/// laterally around the viewing axis, preventing watchOS wrist-drop screen sleep.
public struct MotionSteeringConfiguration: Sendable, Equatable {
    /// Lateral tilt deadzone in degrees around zero-pose (default `2.0°`).
    public var deadzoneDegrees: Double
    /// Lateral tilt angle in degrees reaching 100% steering lock (default `18.0°`).
    public var fullLockDegrees: Double
    /// Pitch deadzone in degrees for optional fore/aft stick Y input (default `3.0°`).
    public var pitchDeadzoneDegrees: Double
    /// Pitch full-lock angle in degrees for optional fore/aft stick Y input (default `20.0°`).
    public var pitchFullLockDegrees: Double
    /// Maximum N64-compatible signed stick magnitude (default `80` -> `[-80, +80]`).
    public var maxStickMagnitude: Int8
    /// Enables automatic drift flags (`driftLeft` / `driftRight`) above `autoDriftLockThreshold`.
    public var enableAutoDrift: Bool
    /// Normalized steering magnitude threshold above which auto-drift engages (default `0.80`).
    public var autoDriftLockThreshold: Double
    /// Inverting lateral tilt polarity if worn on opposite wrist / reversed orientation.
    public var invertLateralTilt: Bool

    public init(
        deadzoneDegrees: Double = 2.0,
        fullLockDegrees: Double = 18.0,
        pitchDeadzoneDegrees: Double = 3.0,
        pitchFullLockDegrees: Double = 20.0,
        maxStickMagnitude: Int8 = 80,
        enableAutoDrift: Bool = true,
        autoDriftLockThreshold: Double = 0.80,
        invertLateralTilt: Bool = false
    ) {
        self.deadzoneDegrees = max(0.0, deadzoneDegrees)
        self.fullLockDegrees = max(self.deadzoneDegrees + 0.1, fullLockDegrees)
        self.pitchDeadzoneDegrees = max(0.0, pitchDeadzoneDegrees)
        self.pitchFullLockDegrees = max(self.pitchDeadzoneDegrees + 0.1, pitchFullLockDegrees)
        self.maxStickMagnitude = max(1, maxStickMagnitude)
        self.enableAutoDrift = enableAutoDrift
        self.autoDriftLockThreshold = min(1.0, max(0.0, autoDriftLockThreshold))
        self.invertLateralTilt = invertLateralTilt
    }
}

/// Output produced by `MotionSteeringFilter` for a single motion tick.
public struct SteeringOutput: Sendable, Equatable {
    /// N64-compatible horizontal stick value (`[-80, +80]` by default).
    public var stickX: Int8
    /// N64-compatible vertical stick value (`[-80, +80]` by default).
    public var stickY: Int8
    /// Normalized horizontal steering in `[-1.0, +1.0]`.
    public var normalizedSteer: Double
    /// Normalized vertical pitch input in `[-1.0, +1.0]`.
    public var normalizedPitch: Double
    /// True when auto-drift is enabled and left steering exceeds `80%` lock.
    public var driftLeft: Bool
    /// True when auto-drift is enabled and right steering exceeds `80%` lock.
    public var driftRight: Bool
    /// True while a recoil steer-lock clamp is holding the pre-recoil steering angle.
    public var isSteerLocked: Bool

    public static let neutral = SteeringOutput(
        stickX: 0,
        stickY: 0,
        normalizedSteer: 0,
        normalizedPitch: 0,
        driftLeft: false,
        driftRight: false,
        isSteerLocked: false
    )

    public init(
        stickX: Int8,
        stickY: Int8,
        normalizedSteer: Double,
        normalizedPitch: Double,
        driftLeft: Bool,
        driftRight: Bool,
        isSteerLocked: Bool
    ) {
        self.stickX = stickX
        self.stickY = stickY
        self.normalizedSteer = normalizedSteer
        self.normalizedPitch = normalizedPitch
        self.driftLeft = driftLeft
        self.driftRight = driftRight
        self.isSteerLocked = isSteerLocked
    }
}

/// Stateful viewing-plane lateral tilt steering filter with zero-pose calibration and recoil steer-lock clamping.
public struct MotionSteeringFilter: Sendable {
    public var configuration: MotionSteeringConfiguration

    private var zeroRollRad: Double = 0
    private var zeroPitchRad: Double = 0
    private var steerLockUntilTimestamp: TimeInterval?
    private var lastUnlockedOutput: SteeringOutput = .neutral

    public init(configuration: MotionSteeringConfiguration = .init()) {
        self.configuration = configuration
    }

    /// Sets the neutral viewing-plane zero pose to the attitude in `sample`.
    public mutating func calibrateZeroPose(from sample: MotionSample) {
        zeroRollRad = sample.rollRad
        zeroPitchRad = sample.pitchRad
    }

    /// Resets zero-pose offsets and clears any active steer-lock clamp.
    public mutating func reset() {
        zeroRollRad = 0
        zeroPitchRad = 0
        steerLockUntilTimestamp = nil
        lastUnlockedOutput = .neutral
    }

    /// Freezes steering output at the current unlocked value until `expirationTimestamp`.
    /// If already locked, extends the lock to `max(existing, expirationTimestamp)`.
    public mutating func engageSteerLock(until expirationTimestamp: TimeInterval) {
        if let existing = steerLockUntilTimestamp {
            steerLockUntilTimestamp = max(existing, expirationTimestamp)
        } else {
            steerLockUntilTimestamp = expirationTimestamp
        }
    }

    /// Clears any active recoil steer-lock clamp immediately.
    public mutating func clearSteerLock() {
        steerLockUntilTimestamp = nil
    }

    /// Evaluates steering for `sample`, honoring any active steer-lock clamp.
    public mutating func update(with sample: MotionSample) -> SteeringOutput {
        if let lockUntil = steerLockUntilTimestamp {
            if sample.timestamp < lockUntil {
                var frozen = lastUnlockedOutput
                frozen.isSteerLocked = true
                return frozen
            } else {
                steerLockUntilTimestamp = nil
            }
        }

        var deltaRoll = Self.wrapAngleRadians(sample.rollRad - zeroRollRad)
        if configuration.invertLateralTilt {
            deltaRoll = -deltaRoll
        }
        let deltaPitch = Self.wrapAngleRadians(sample.pitchRad - zeroPitchRad)

        let normX = Self.mapAngleToNormalized(
            angleRadians: deltaRoll,
            deadzoneDegrees: configuration.deadzoneDegrees,
            fullLockDegrees: configuration.fullLockDegrees
        )
        let normY = Self.mapAngleToNormalized(
            angleRadians: deltaPitch,
            deadzoneDegrees: configuration.pitchDeadzoneDegrees,
            fullLockDegrees: configuration.pitchFullLockDegrees
        )

        let maxMag = Double(configuration.maxStickMagnitude)
        let stickX = Int8(clamping: Int((normX * maxMag).rounded()))
        let stickY = Int8(clamping: Int((normY * maxMag).rounded()))

        let driftLeft = configuration.enableAutoDrift && normX < -configuration.autoDriftLockThreshold
        let driftRight = configuration.enableAutoDrift && normX > configuration.autoDriftLockThreshold

        let output = SteeringOutput(
            stickX: stickX,
            stickY: stickY,
            normalizedSteer: normX,
            normalizedPitch: normY,
            driftLeft: driftLeft,
            driftRight: driftRight,
            isSteerLocked: false
        )
        lastUnlockedOutput = output
        return output
    }

    private static func wrapAngleRadians(_ angle: Double) -> Double {
        var wrapped = (angle + .pi).truncatingRemainder(dividingBy: 2.0 * .pi)
        if wrapped < 0 {
            wrapped += 2.0 * .pi
        }
        return wrapped - .pi
    }

    private static func mapAngleToNormalized(
        angleRadians: Double,
        deadzoneDegrees: Double,
        fullLockDegrees: Double
    ) -> Double {
        let degrees = angleRadians * 180.0 / .pi
        let absDeg = abs(degrees)
        guard absDeg > deadzoneDegrees else {
            return 0.0
        }
        let span = max(0.001, fullLockDegrees - deadzoneDegrees)
        let rawProgress = min(1.0, (absDeg - deadzoneDegrees) / span)
        // Subtle Hermite blend near deadzone edge while keeping full linearity & crisp endpoints:
        // 85% linear + 15% smoothstep gives smooth deadzone exit without mushy mid-corner feel.
        let smooth = rawProgress * rawProgress * (3.0 - 2.0 * rawProgress)
        let shaped = 0.85 * rawProgress + 0.15 * smooth
        return degrees >= 0 ? shaped : -shaped
    }
}
