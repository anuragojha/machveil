import Foundation
import WatchConnectivity
import WatchKit

/// Serializes all ROM presence checks and incoming WatchConnectivity ROM installations so overlapping
/// transfers never race on `Documents/baserom.us.z64` or publish out-of-order fingerprints.
private actor RomInstallCoordinator {
    enum Outcome: Sendable {
        case notInstalled(seq: UInt64)
        case installed(fingerprint: String?, seq: UInt64)
        case failed(message: String, seq: UInt64)
    }

    private var commitSequence: UInt64 = 0

    func checkExistingRom(at romURL: URL) -> Outcome {
        commitSequence &+= 1
        let seq = commitSequence
        let path = romURL.path
        guard FileManager.default.fileExists(atPath: path) else {
            return .notInstalled(seq: seq)
        }
        var err: NSString?
        guard WatchEngineBridge.shared().validateRom(atPath: path, errorMessage: &err) else {
            let msg = (err as String?) ?? "Invalid ROM"
            return .failed(message: msg, seq: seq)
        }
        return .installed(fingerprint: Self.computeFingerprint(atPath: path), seq: seq)
    }

    func installStagedFile(at stagingURL: URL, destination romURL: URL, docsDir: URL) -> Outcome {
        commitSequence &+= 1
        let seq = commitSequence
        let fm = FileManager.default
        defer { try? fm.removeItem(at: stagingURL) }

        var validationErr: NSString?
        guard WatchEngineBridge.shared().validateRom(atPath: stagingURL.path, errorMessage: &validationErr) else {
            return .failed(message: (validationErr as String?) ?? "Invalid ROM", seq: seq)
        }

        do {
            try fm.createDirectory(at: docsDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: romURL.path) {
                _ = try fm.replaceItemAt(romURL, withItemAt: stagingURL)
            } else {
                try fm.moveItem(at: stagingURL, to: romURL)
            }
            return .installed(fingerprint: Self.computeFingerprint(atPath: romURL.path), seq: seq)
        } catch {
            return .failed(message: "Install failed", seq: seq)
        }
    }

    func installMessageData(_ data: Data, destination romURL: URL, docsDir: URL) -> Outcome {
        let stagingURL = docsDir.appendingPathComponent("wcdata_\(UUID().uuidString).tmp")
        do {
            try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
            try data.write(to: stagingURL, options: .atomic)
            return installStagedFile(at: stagingURL, destination: romURL, docsDir: docsDir)
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
            commitSequence &+= 1
            return .failed(message: "Write failed", seq: commitSequence)
        }
    }

    private static func computeFingerprint(atPath path: String) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let ino = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return String(format: "%llu:%llu:%.3f", ino, size, mtime)
    }
}

/// Receives user-supplied `.z64` ROM transfers over `WatchConnectivity` (`WCSession`)
/// and validates/installs them off the UI thread at `Documents/baserom.us.z64` (never bundled in `.app`).
@MainActor
final class WatchRomReceiver: NSObject, ObservableObject {
    nonisolated static let romFileName = "baserom.us.z64"

    @Published private(set) var isRomInstalled: Bool = false
    @Published private(set) var isValidating: Bool = false
    @Published private(set) var romFingerprint: String?
    @Published private(set) var statusNote: String = ""
    @Published private(set) var isReachable: Bool = false

    private let coordinator = RomInstallCoordinator()
    private var lastAppliedSequence: UInt64 = 0

    nonisolated static var documentsDirectoryURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    nonisolated static var romFileURL: URL {
        documentsDirectoryURL.appendingPathComponent(romFileName)
    }

    var documentsDirectoryURL: URL { Self.documentsDirectoryURL }
    var romFileURL: URL { Self.romFileURL }

    override init() {
        super.init()
        activateSessionIfSupported()
        refreshRomPresence()
    }

    func refreshRomPresence() {
        let dest = Self.romFileURL
        let coord = coordinator
        isValidating = true
        Task { [weak self] in
            let outcome = await coord.checkExistingRom(at: dest)
            self?.applyCoordinatorOutcome(outcome, playFeedback: false)
        }
    }

    private func activateSessionIfSupported() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    func recheckDivergence() {
        updateDivergenceNoteIfNeeded(installedFingerprint: romFingerprint)
    }

    private func updateDivergenceNoteIfNeeded(installedFingerprint: String?) {
        if WatchEngineBridge.shared().isEngineStarted,
           let loaded = WatchEngineBridge.shared().loadedRomFingerprint,
           let current = installedFingerprint,
           loaded != current {
            statusNote = "Relaunch for new ROM"
        } else {
            statusNote = ""
        }
    }

    fileprivate func applyCoordinatorOutcome(_ outcome: RomInstallCoordinator.Outcome, playFeedback: Bool) {
        switch outcome {
        case .notInstalled(let seq):
            guard seq >= lastAppliedSequence else { return }
            lastAppliedSequence = seq
            isValidating = false
            isRomInstalled = false
            romFingerprint = nil
        case .installed(let fp, let seq):
            guard seq >= lastAppliedSequence else { return }
            lastAppliedSequence = seq
            isValidating = false
            isRomInstalled = true
            romFingerprint = fp
            updateDivergenceNoteIfNeeded(installedFingerprint: fp)
            if playFeedback {
                WKInterfaceDevice.current().play(.success)
            }
        case .failed(let msg, let seq):
            guard seq >= lastAppliedSequence else { return }
            lastAppliedSequence = seq
            isValidating = false
            if !playFeedback {
                isRomInstalled = false
                romFingerprint = nil
            }
            statusNote = msg
            if playFeedback {
                WKInterfaceDevice.current().play(.failure)
            }
        }
    }
}

extension WatchRomReceiver: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            self?.isReachable = reachable
            self?.refreshRomPresence()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            self?.isReachable = reachable
        }
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        // Copy synchronously once before WatchConnectivity reclaims `file.fileURL`, then serialize installation.
        let fm = FileManager.default
        let docs = Self.documentsDirectoryURL
        let dest = Self.romFileURL
        let stagingURL = docs.appendingPathComponent("wcsession_\(UUID().uuidString).tmp")
        do {
            try fm.createDirectory(at: docs, withIntermediateDirectories: true)
            try fm.copyItem(at: file.fileURL, to: stagingURL)
        } catch {
            Task { @MainActor [weak self] in
                self?.statusNote = "Copy failed"
                WKInterfaceDevice.current().play(.failure)
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self else {
                try? FileManager.default.removeItem(at: stagingURL)
                return
            }
            self.isValidating = true
            let outcome = await self.coordinator.installStagedFile(
                at: stagingURL,
                destination: dest,
                docsDir: docs
            )
            self.applyCoordinatorOutcome(outcome, playFeedback: true)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        let docs = Self.documentsDirectoryURL
        let dest = Self.romFileURL
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isValidating = true
            let outcome = await self.coordinator.installMessageData(
                messageData,
                destination: dest,
                docsDir: docs
            )
            self.applyCoordinatorOutcome(outcome, playFeedback: true)
        }
    }
}
