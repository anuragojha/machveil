import Foundation
import simd

/// A single 9-DOF device-motion sample in a consistent right-handed frame.
/// - Attitude angles (`rollRad`, `pitchRad`, `yawRad`) are in radians.
/// - Linear user accelerations (`userAccelX/Y/Z`) exclude gravity and are in `g`.
/// - Rotation rates (`rotRateX/Y/Z`) are in `rad/s`.
public struct MotionSample: Sendable, Codable, Equatable {
    public var timestamp: TimeInterval
    public var rollRad: Double
    public var pitchRad: Double
    public var yawRad: Double
    public var userAccelX: Double
    public var userAccelY: Double
    public var userAccelZ: Double
    public var rotRateX: Double
    public var rotRateY: Double
    public var rotRateZ: Double

    public init(
        timestamp: TimeInterval,
        rollRad: Double,
        pitchRad: Double = 0,
        yawRad: Double = 0,
        userAccelX: Double = 0,
        userAccelY: Double = 0,
        userAccelZ: Double = 0,
        rotRateX: Double = 0,
        rotRateY: Double = 0,
        rotRateZ: Double = 0
    ) {
        self.timestamp = timestamp
        self.rollRad = rollRad
        self.pitchRad = pitchRad
        self.yawRad = yawRad
        self.userAccelX = userAccelX
        self.userAccelY = userAccelY
        self.userAccelZ = userAccelZ
        self.rotRateX = rotRateX
        self.rotRateY = rotRateY
        self.rotRateZ = rotRateZ
    }

    public var userAcceleration: SIMD3<Double> {
        SIMD3<Double>(userAccelX, userAccelY, userAccelZ)
    }

    public var rotationRate: SIMD3<Double> {
        SIMD3<Double>(rotRateX, rotRateY, rotRateZ)
    }
}

/// A producer of 100 Hz (or deterministic offline) `MotionSample` values.
public protocol MotionSampleSource: AnyObject, Sendable {
    /// Starts delivering motion samples to `handler`, invalidating any prior active run.
    func start(handler: @escaping @Sendable (MotionSample) -> Void)
    /// Stops delivering motion samples and invalidates in-flight callbacks from the current run.
    func stop()
    /// Captures the next incoming attitude as the zero-pose reference.
    func recalibrateZeroPose()
}

/// Thread-safe generation gate shared by live and recorded motion sources so `stop()` or
/// replacing a session with a new `start(handler:)` immediately invalidates older in-flight deliveries.
internal final class MotionSessionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var activeGeneration: UInt64 = 0
    private var isActive = false

    func beginNewSession() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        activeGeneration &+= 1
        isActive = true
        return activeGeneration
    }

    func invalidateCurrentSession() {
        lock.lock()
        activeGeneration &+= 1
        isActive = false
        lock.unlock()
    }

    func isCurrent(_ generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isActive && activeGeneration == generation
    }
}

public enum RecordedMotionFormatError: Error, Sendable, Equatable {
    case invalidUTF8
    case malformedCSVRow(line: Int, content: String)
}

/// Deterministic CSV/JSON trace loader and recorder for offline testing and telemetry capture.
public final class RecordedMotionSource: MotionSampleSource, @unchecked Sendable {
    public static let csvHeader =
        "timestamp,rollRad,pitchRad,yawRad,userAccelX,userAccelY,userAccelZ,rotRateX,rotRateY,rotRateZ"

    private let lock = NSLock()
    private let sessionGate = MotionSessionGate()
    private var samplesStorage: [MotionSample]
    private var zeroOffsetRoll: Double = 0
    private var zeroOffsetPitch: Double = 0
    private var zeroOffsetYaw: Double = 0
    private var pendingZeroCalibration = false

    public init(samples: [MotionSample] = []) {
        self.samplesStorage = samples
    }

    public convenience init(jsonData: Data) throws {
        let decoded = try JSONDecoder().decode([MotionSample].self, from: jsonData)
        self.init(samples: decoded)
    }

    public convenience init(csvString: String) throws {
        let parsed = try Self.parseCSV(csvString)
        self.init(samples: parsed)
    }

    public var recordedSamples: [MotionSample] {
        lock.lock()
        defer { lock.unlock() }
        return samplesStorage
    }

    /// Appends a sample when acting as a trace recorder.
    public func record(_ sample: MotionSample) {
        lock.lock()
        samplesStorage.append(sample)
        lock.unlock()
    }

    public func clearRecordedSamples() {
        lock.lock()
        samplesStorage.removeAll()
        lock.unlock()
    }

    public func exportJSON(prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        }
        return try encoder.encode(recordedSamples)
    }

    public func exportCSV() -> String {
        let snapshot = recordedSamples
        var lines: [String] = [Self.csvHeader]
        lines.reserveCapacity(snapshot.count + 1)
        for s in snapshot {
            lines.append(
                "\(s.timestamp),\(s.rollRad),\(s.pitchRad),\(s.yawRad)," +
                "\(s.userAccelX),\(s.userAccelY),\(s.userAccelZ)," +
                "\(s.rotRateX),\(s.rotRateY),\(s.rotRateZ)"
            )
        }
        return lines.joined(separator: "\n")
    }

    public func recalibrateZeroPose() {
        lock.lock()
        pendingZeroCalibration = true
        lock.unlock()
    }

    /// Synchronously replays all stored samples in deterministic order to `handler`.
    /// Each `start` begins a new delivery generation, immediately terminating any older active replay.
    public func start(handler: @escaping @Sendable (MotionSample) -> Void) {
        let runGeneration = sessionGate.beginNewSession()
        let snapshot: [MotionSample]
        lock.lock()
        snapshot = samplesStorage
        lock.unlock()

        for raw in snapshot {
            guard sessionGate.isCurrent(runGeneration) else { break }

            lock.lock()
            if pendingZeroCalibration {
                zeroOffsetRoll = raw.rollRad
                zeroOffsetPitch = raw.pitchRad
                zeroOffsetYaw = raw.yawRad
                pendingZeroCalibration = false
            }
            let dRoll = zeroOffsetRoll
            let dPitch = zeroOffsetPitch
            let dYaw = zeroOffsetYaw
            lock.unlock()

            guard sessionGate.isCurrent(runGeneration) else { break }
            var calibrated = raw
            calibrated.rollRad -= dRoll
            calibrated.pitchRad -= dPitch
            calibrated.yawRad -= dYaw
            handler(calibrated)
        }
    }

    public func stop() {
        sessionGate.invalidateCurrentSession()
    }

    public static func parseCSV(_ csv: String) throws -> [MotionSample] {
        var results: [MotionSample] = []
        let rawLines = csv.components(separatedBy: .newlines)
        for (idx, rawLine) in rawLines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            if idx == 0 && trimmed.lowercased().hasPrefix("timestamp") {
                continue
            }
            let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false)
            guard parts.count == 10,
                  let timestamp = Double(parts[0].trimmingCharacters(in: .whitespaces)),
                  let roll = Double(parts[1].trimmingCharacters(in: .whitespaces)),
                  let pitch = Double(parts[2].trimmingCharacters(in: .whitespaces)),
                  let yaw = Double(parts[3].trimmingCharacters(in: .whitespaces)),
                  let ax = Double(parts[4].trimmingCharacters(in: .whitespaces)),
                  let ay = Double(parts[5].trimmingCharacters(in: .whitespaces)),
                  let az = Double(parts[6].trimmingCharacters(in: .whitespaces)),
                  let rx = Double(parts[7].trimmingCharacters(in: .whitespaces)),
                  let ry = Double(parts[8].trimmingCharacters(in: .whitespaces)),
                  let rz = Double(parts[9].trimmingCharacters(in: .whitespaces))
            else {
                throw RecordedMotionFormatError.malformedCSVRow(line: idx + 1, content: trimmed)
            }
            results.append(
                MotionSample(
                    timestamp: timestamp,
                    rollRad: roll,
                    pitchRad: pitch,
                    yawRad: yaw,
                    userAccelX: ax,
                    userAccelY: ay,
                    userAccelZ: az,
                    rotRateX: rx,
                    rotRateY: ry,
                    rotRateZ: rz
                )
            )
        }
        return results
    }
}

#if canImport(CoreMotion) && (os(iOS) || os(watchOS))
import CoreMotion

/// Live 100 Hz CoreMotion adapter with `CMAttitude.multiply(byInverseOf:)` zero-pose calibration
/// and generation-scoped callback invalidation across `stop()` and restarts.
public final class CoreMotionSource: MotionSampleSource, @unchecked Sendable {
    private let motionManager: CMMotionManager
    private let queue: OperationQueue
    private let updateInterval: TimeInterval
    private let lock = NSLock()
    private let sessionGate = MotionSessionGate()
    private var referenceAttitude: CMAttitude?
    private var needsReferenceCapture = true

    public init(sampleRateHz: Double = 100.0) {
        self.motionManager = CMMotionManager()
        self.updateInterval = 1.0 / max(1.0, sampleRateHz)
        let opQueue = OperationQueue()
        opQueue.name = "com.machveil.wriststick.coremotion"
        opQueue.maxConcurrentOperationCount = 1
        opQueue.qualityOfService = .userInteractive
        self.queue = opQueue
    }

    public var isAvailable: Bool {
        motionManager.isDeviceMotionAvailable
    }

    public func recalibrateZeroPose() {
        lock.lock()
        needsReferenceCapture = true
        lock.unlock()
    }

    public func start(handler: @escaping @Sendable (MotionSample) -> Void) {
        lock.lock()
        let runGeneration = sessionGate.beginNewSession()
        guard motionManager.isDeviceMotionAvailable else {
            sessionGate.invalidateCurrentSession()
            lock.unlock()
            return
        }
        motionManager.stopDeviceMotionUpdates()
        queue.cancelAllOperations()
        motionManager.deviceMotionUpdateInterval = updateInterval
        motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { [weak self] motion, _ in
            guard let self, self.sessionGate.isCurrent(runGeneration), let motion else { return }
            guard let attitudeCopy = motion.attitude.copy() as? CMAttitude else { return }

            self.lock.lock()
            guard self.sessionGate.isCurrent(runGeneration) else {
                self.lock.unlock()
                return
            }
            if self.needsReferenceCapture || self.referenceAttitude == nil {
                self.referenceAttitude = motion.attitude.copy() as? CMAttitude
                self.needsReferenceCapture = false
            }
            let ref = self.referenceAttitude
            self.lock.unlock()

            if let ref {
                attitudeCopy.multiply(byInverseOf: ref)
            }

            let sample = MotionSample(
                timestamp: motion.timestamp,
                rollRad: attitudeCopy.roll,
                pitchRad: attitudeCopy.pitch,
                yawRad: attitudeCopy.yaw,
                userAccelX: motion.userAcceleration.x,
                userAccelY: motion.userAcceleration.y,
                userAccelZ: motion.userAcceleration.z,
                rotRateX: motion.rotationRate.x,
                rotRateY: motion.rotationRate.y,
                rotRateZ: motion.rotationRate.z
            )

            guard self.sessionGate.isCurrent(runGeneration) else { return }
            handler(sample)
        }
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        sessionGate.invalidateCurrentSession()
        motionManager.stopDeviceMotionUpdates()
        queue.cancelAllOperations()
        lock.unlock()
    }
}
#endif
