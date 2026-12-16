import Foundation
import Network
import WristStickKit

/// Represents an unpaired Apple Watch UDP socket session requesting WristLink control over `_xg2wrist._udp`.
struct WatchPairingCandidate: Equatable, Sendable {
    let connectionToken: UInt64
    let canonicalHost: String
    let displayHost: String
}

/// Verified control frame emitted by an explicitly approved WristLink socket session.
struct VerifiedWristControlEvent: Sendable {
    let pairingEpoch: UInt64
    let packet: ControlPacket
    let triggerQuickRaceOnce: Bool
}

/// Connection-pinned `_xg2wrist._udp` UDP listener using `WristStickKit` wire codecs (`ControlPacket` & `TelemetryPacket`).
///
/// Security & session properties:
/// 1. Unpaired peers never drive gameplay or receive telemetry; valid packets from an unpaired socket only surface a
///    non-intrusive `WatchPairingCandidate` for explicit user approval (or blocking).
/// 2. Authorization is pinned exclusively to the single approved `NWConnection` (`connectionToken`) and caller-supplied
///    `pairingEpoch`. New connections — even from the same or reassigned IP address — never inherit authorization
///    without explicit re-approval.
/// 3. Sequence validation within an approved `NWConnection` is strictly forward-monotonic (`0 < seq &- prev < 2^31`),
///    so delayed or replayed old datagrams can never reset the sequence baseline or re-fire Quick Race.
final class PeerScopedWristLinkHost: @unchecked Sendable {
    private static let maxPendingConnections = 4
    private static let deadAuthorizedSocketSilenceSeconds: TimeInterval = 2.0

    private struct PeerSession {
        let token: UInt64
        let canonicalHost: String
        let displayHost: String
        let port: UInt16
        var lastAcceptedSequence: UInt32?
        var lastObservedUnpairedSequence: UInt32?
        var lastObservedUnpairedQuickFlag: Bool = false
        var lastPacketUptime: TimeInterval = 0
        var wasQuickRaceFlagSet: Bool = false

        mutating func recordUnpairedPacket(_ packet: ControlPacket, now: TimeInterval) {
            if let prev = lastObservedUnpairedSequence {
                let diff = packet.sequence &- prev
                guard diff > 0 && diff < 0x8000_0000 else {
                    return
                }
            }
            lastObservedUnpairedSequence = packet.sequence
            lastObservedUnpairedQuickFlag = WristLinkWire.ControlFlags(rawValue: packet.flags)
                .contains(.quickRaceRequested)
            lastPacketUptime = now
        }

        mutating func acceptControlPacket(
            _ packet: ControlPacket,
            now: TimeInterval
        ) -> (accepted: Bool, fireQuickRaceOnce: Bool) {
            let flags = WristLinkWire.ControlFlags(rawValue: packet.flags)
            let quickFlag = flags.contains(.quickRaceRequested)

            if let prevSeq = lastAcceptedSequence {
                let diff = packet.sequence &- prevSeq
                guard diff > 0 && diff < 0x8000_0000 else {
                    return (false, false)
                }
            }

            lastAcceptedSequence = packet.sequence
            lastPacketUptime = now
            let fireEdge = quickFlag && !wasQuickRaceFlagSet
            wasQuickRaceFlagSet = quickFlag
            return (true, fireEdge)
        }
    }

    private let queue = DispatchQueue(label: "com.machveil.iosduo.wristlink.authhost", qos: .userInteractive)
    private let callbacksLock = NSLock()

    private var _onVerifiedControlEvent: (@Sendable (VerifiedWristControlEvent) -> Void)?
    private var _onPairingCandidateChanged: (@Sendable (WatchPairingCandidate?) -> Void)?
    private var _onAuthorizedHostChanged: (@Sendable (String?, UInt64) -> Void)?
    private var _onStateChange: (@Sendable (NWListener.State) -> Void)?
    private var _onPacketError: (@Sendable (Error) -> Void)?

    var onVerifiedControlEvent: (@Sendable (VerifiedWristControlEvent) -> Void)? {
        get { callbacksLock.withLock { _onVerifiedControlEvent } }
        set { callbacksLock.withLock { _onVerifiedControlEvent = newValue } }
    }

    var onPairingCandidateChanged: (@Sendable (WatchPairingCandidate?) -> Void)? {
        get { callbacksLock.withLock { _onPairingCandidateChanged } }
        set { callbacksLock.withLock { _onPairingCandidateChanged = newValue } }
    }

    var onAuthorizedHostChanged: (@Sendable (String?, UInt64) -> Void)? {
        get { callbacksLock.withLock { _onAuthorizedHostChanged } }
        set { callbacksLock.withLock { _onAuthorizedHostChanged = newValue } }
    }

    var onStateChange: (@Sendable (NWListener.State) -> Void)? {
        get { callbacksLock.withLock { _onStateChange } }
        set { callbacksLock.withLock { _onStateChange = newValue } }
    }

    var onPacketError: (@Sendable (Error) -> Void)? {
        get { callbacksLock.withLock { _onPacketError } }
        set { callbacksLock.withLock { _onPacketError = newValue } }
    }

    // Confined exclusively to `queue`
    private var listenerGeneration: UInt64 = 0
    private var nextConnectionToken: UInt64 = 1
    private var listener: NWListener?
    private var peerConnections: [UInt64: NWConnection] = [:]
    private var peerArrivalOrder: [UInt64] = []
    private var peerSessions: [UInt64: PeerSession] = [:]

    private var authorizedConnectionToken: UInt64?
    private var authorizedEpoch: UInt64 = 0
    private var pendingCandidate: WatchPairingCandidate?
    private var pendingCandidateLastUptime: TimeInterval = 0
    private var blockedHosts: Set<String> = []

    init() {}

    func start(port: UInt16 = 0, bonjourName: String? = nil) async throws -> UInt16 {
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true

        let nwListener: NWListener
        if let nwPort = NWEndpoint.Port(rawValue: port), port != 0 {
            nwListener = try NWListener(using: params, on: nwPort)
        } else {
            nwListener = try NWListener(using: params)
        }

        if let bonjourName {
            nwListener.service = NWListener.Service(
                name: bonjourName,
                type: WristLinkWire.bonjourServiceType
            )
        }

        final class StartContinuationGate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<UInt16, Error>?

            func install(_ cont: CheckedContinuation<UInt16, Error>) {
                lock.withLock { continuation = cont }
            }

            func resume(with result: Result<UInt16, Error>) -> Bool {
                let cont: CheckedContinuation<UInt16, Error>? = lock.withLock {
                    let c = continuation
                    continuation = nil
                    return c
                }
                guard let cont else { return false }
                cont.resume(with: result)
                return true
            }
        }

        let gate = StartContinuationGate()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)

                self.queue.async { [self] in
                    self.teardownListenerOnQueue()
                    self.listenerGeneration &+= 1
                    let gen = self.listenerGeneration

                    if Task.isCancelled {
                        _ = gate.resume(with: .failure(CancellationError()))
                        return
                    }

                    nwListener.newConnectionHandler = { [weak self] connection in
                        guard let self, self.listenerGeneration == gen else {
                            connection.cancel()
                            return
                        }
                        self.handleNewConnectionOnQueue(connection, generation: gen)
                    }

                    nwListener.stateUpdateHandler = { [weak self] state in
                        guard let self, self.listenerGeneration == gen else { return }
                        self.emitStateChange(state)

                        switch state {
                        case .ready:
                            let boundPort = nwListener.port?.rawValue ?? port
                            _ = gate.resume(with: .success(boundPort))
                        case .waiting(let err):
                            // NWListener enters `.waiting` during temporary network outages and automatically
                            // transitions to `.ready` once a local interface comes online — never tear it down here.
                            self.emitPacketError(err)
                        case .failed(let err):
                            if !gate.resume(with: .failure(err)) {
                                self.emitPacketError(err)
                            }
                            self.teardownListenerOnQueue()
                        case .cancelled:
                            _ = gate.resume(with: .failure(CancellationError()))
                        default:
                            break
                        }
                    }

                    self.listener = nwListener
                    nwListener.start(queue: self.queue)
                }
            }
        } onCancel: {
            self.queue.async {
                if self.listener === nwListener {
                    self.teardownListenerOnQueue()
                } else {
                    nwListener.cancel()
                }
                _ = gate.resume(with: .failure(CancellationError()))
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.teardownListenerOnQueue()
        }
    }

    /// Explicitly approves the exact socket session identified by `candidate.connectionToken` under `epoch`.
    func approvePairing(_ candidate: WatchPairingCandidate, epoch: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            let token = candidate.connectionToken
            guard var sess = self.peerSessions[token], self.peerConnections[token] != nil else {
                self.authorizedConnectionToken = nil
                self.authorizedEpoch = 0
                if self.pendingCandidate?.connectionToken == token {
                    self.pendingCandidate = nil
                    self.emitPairingCandidate(nil)
                }
                self.emitAuthorizedHost(nil, epoch: epoch)
                return
            }

            self.blockedHosts.remove(candidate.canonicalHost)
            self.authorizedConnectionToken = token
            self.authorizedEpoch = epoch

            if self.pendingCandidate != nil {
                self.pendingCandidate = nil
                self.emitPairingCandidate(nil)
            }

            // Cancel all other tracked UDP connections so only the approved socket remains open
            let otherTokens = Array(self.peerConnections.keys).filter { $0 != token }
            for other in otherTokens {
                self.cancelAndRemoveConnectionOnQueue(token: other, notifyIfAuthorizedRemoved: false)
            }

            self.emitAuthorizedHost(candidate.displayHost, epoch: epoch)

            // Seed sequence baseline from the highest monotonically observed pre-approval packet WITHOUT replaying
            // pre-approval controls or Quick Race flags; only fresh post-approval datagrams drive gameplay.
            sess.lastAcceptedSequence = sess.lastObservedUnpairedSequence
            sess.wasQuickRaceFlagSet = sess.lastObservedUnpairedQuickFlag
            sess.lastPacketUptime = ProcessInfo.processInfo.systemUptime
            self.peerSessions[token] = sess
        }
    }

    /// Blocks `candidate.canonicalHost` for the remainder of the session and cancels its connections.
    func blockPairingCandidate(_ candidate: WatchPairingCandidate) {
        queue.async { [weak self] in
            guard let self else { return }
            let host = candidate.canonicalHost
            self.blockedHosts.insert(host)
            let tokensToCancel = self.peerSessions.values
                .filter { $0.canonicalHost == host }
                .map(\.token)
            for tok in tokensToCancel {
                self.cancelAndRemoveConnectionOnQueue(token: tok, notifyIfAuthorizedRemoved: true)
            }
            if self.pendingCandidate?.canonicalHost == host {
                self.pendingCandidate = nil
                self.emitPairingCandidate(nil)
            }
        }
    }

    /// Revokes the currently paired Apple Watch socket and closes all active peer connections.
    func unpairCurrentPeer() {
        queue.async { [weak self] in
            guard let self else { return }
            let revokedEpoch = self.authorizedEpoch
            self.authorizedConnectionToken = nil
            self.authorizedEpoch = 0
            let allTokens = Array(self.peerConnections.keys)
            for tok in allTokens {
                self.cancelAndRemoveConnectionOnQueue(token: tok, notifyIfAuthorizedRemoved: false)
            }
            if self.pendingCandidate != nil {
                self.pendingCandidate = nil
                self.emitPairingCandidate(nil)
            }
            if revokedEpoch != 0 {
                self.emitAuthorizedHost(nil, epoch: revokedEpoch)
            }
        }
    }

    /// Expires a stale unpaired candidate once it stops transmitting for >`maxIdleSeconds`.
    func expireStalePairingCandidate(maxIdleSeconds: TimeInterval = 3.0) {
        queue.async { [weak self] in
            guard let self, self.pendingCandidate != nil else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if (now - self.pendingCandidateLastUptime) > maxIdleSeconds {
                self.pendingCandidate = nil
                self.emitPairingCandidate(nil)
            }
        }
    }

    /// Sends a 32-byte `TelemetryPacket` exclusively to the exact approved `NWConnection`.
    func sendTelemetry(_ packet: TelemetryPacket) {
        let data = packet.encode()
        queue.async { [weak self] in
            guard let self,
                  let activeToken = self.authorizedConnectionToken,
                  let conn = self.peerConnections[activeToken]
            else {
                return
            }
            let gen = self.listenerGeneration
            conn.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self, self.listenerGeneration == gen else { return }
                if let error {
                    self.emitPacketError(error)
                }
            })
        }
    }

    // MARK: - Transport Queue Implementation

    private func teardownListenerOnQueue() {
        listenerGeneration &+= 1
        let wasAuthorized = (authorizedConnectionToken != nil)
        let prevEpoch = authorizedEpoch
        authorizedConnectionToken = nil
        authorizedEpoch = 0
        for conn in peerConnections.values {
            conn.cancel()
        }
        peerConnections.removeAll()
        peerArrivalOrder.removeAll()
        peerSessions.removeAll()
        if pendingCandidate != nil {
            pendingCandidate = nil
            emitPairingCandidate(nil)
        }
        if wasAuthorized {
            emitAuthorizedHost(nil, epoch: prevEpoch)
        }
        listener?.cancel()
        listener = nil
    }

    private func cancelAndRemoveConnectionOnQueue(token: UInt64, notifyIfAuthorizedRemoved: Bool) {
        let wasAuthorized = (authorizedConnectionToken == token)
        if let conn = peerConnections.removeValue(forKey: token) {
            conn.cancel()
        }
        peerSessions.removeValue(forKey: token)
        peerArrivalOrder.removeAll { $0 == token }
        if wasAuthorized {
            let prevEpoch = authorizedEpoch
            authorizedConnectionToken = nil
            authorizedEpoch = 0
            if notifyIfAuthorizedRemoved {
                emitAuthorizedHost(nil, epoch: prevEpoch)
            }
        }
        if pendingCandidate?.connectionToken == token {
            pendingCandidate = nil
            emitPairingCandidate(nil)
        }
    }

    private func handleNewConnectionOnQueue(_ connection: NWConnection, generation: UInt64) {
        guard let (canonHost, dispHost, remotePort) = Self.extractHostAndPort(from: connection.endpoint) else {
            connection.cancel()
            return
        }

        if blockedHosts.contains(canonHost) {
            connection.cancel()
            return
        }

        // If an authorized socket is currently actively streaming, reject all new connections immediately
        if let authTok = authorizedConnectionToken,
           let authSess = peerSessions[authTok],
           (ProcessInfo.processInfo.systemUptime - authSess.lastPacketUptime) <= Self.deadAuthorizedSocketSilenceSeconds {
            connection.cancel()
            return
        }

        // Bound total tracked UDP peer connections to prevent resource exhaustion
        while peerConnections.count >= Self.maxPendingConnections {
            let pendingTok = pendingCandidate?.connectionToken
            let preferredEvict = peerArrivalOrder.first { tok in
                tok != authorizedConnectionToken && tok != pendingTok
            }
            if let evictTok = preferredEvict ?? peerArrivalOrder.first(where: { $0 != authorizedConnectionToken }) {
                cancelAndRemoveConnectionOnQueue(token: evictTok, notifyIfAuthorizedRemoved: false)
            } else {
                break
            }
        }

        let token = nextConnectionToken
        nextConnectionToken &+= 1
        let dispLabel = remotePort > 0 ? "\(dispHost):\(remotePort)" : dispHost

        peerConnections[token] = connection
        peerArrivalOrder.append(token)
        peerSessions[token] = PeerSession(
            token: token,
            canonicalHost: canonHost,
            displayHost: dispLabel,
            port: remotePort
        )

        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.listenerGeneration == generation else { return }
            switch state {
            case .failed, .cancelled:
                self.cancelAndRemoveConnectionOnQueue(token: token, notifyIfAuthorizedRemoved: true)
            default:
                break
            }
        }

        connection.start(queue: queue)
        receiveNextDatagramOnQueue(on: connection, token: token, generation: generation)
    }

    private func receiveNextDatagramOnQueue(
        on connection: NWConnection,
        token: UInt64,
        generation: UInt64
    ) {
        connection.receiveMessage { [weak self] content, _, _, error in
            guard let self,
                  self.listenerGeneration == generation,
                  self.peerConnections[token] != nil
            else {
                return
            }

            if let content, !content.isEmpty {
                do {
                    let packet = try ControlPacket.decode(from: content)
                    self.processDecodedPacketOnQueue(packet, token: token)
                } catch {
                    self.emitPacketError(error)
                }
            }

            if let error {
                self.emitPacketError(error)
                self.cancelAndRemoveConnectionOnQueue(token: token, notifyIfAuthorizedRemoved: true)
                return
            }

            if self.peerConnections[token] != nil {
                self.receiveNextDatagramOnQueue(on: connection, token: token, generation: generation)
            }
        }
    }

    private func processDecodedPacketOnQueue(_ packet: ControlPacket, token: UInt64) {
        guard var session = peerSessions[token] else { return }
        let now = ProcessInfo.processInfo.systemUptime

        if blockedHosts.contains(session.canonicalHost) {
            cancelAndRemoveConnectionOnQueue(token: token, notifyIfAuthorizedRemoved: true)
            return
        }

        // Exact-socket check: ONLY the explicitly approved `connectionToken` may supply gameplay input
        if let authTok = authorizedConnectionToken {
            if token == authTok {
                let outcome = session.acceptControlPacket(packet, now: now)
                peerSessions[token] = session
                if outcome.accepted {
                    emitVerifiedControl(
                        VerifiedWristControlEvent(
                            pairingEpoch: authorizedEpoch,
                            packet: packet,
                            triggerQuickRaceOnce: outcome.fireQuickRaceOnce
                        )
                    )
                }
                return
            }

            // Different UDP socket arrived while paired:
            // If the paired socket is still live, reject the new socket; if the paired socket has been silent >2s,
            // retire the dead socket and require fresh user pairing approval for the new socket.
            if let authSess = peerSessions[authTok],
               (now - authSess.lastPacketUptime) <= Self.deadAuthorizedSocketSilenceSeconds {
                cancelAndRemoveConnectionOnQueue(token: token, notifyIfAuthorizedRemoved: false)
                return
            }
            cancelAndRemoveConnectionOnQueue(token: authTok, notifyIfAuthorizedRemoved: true)
        }

        // Unpaired socket: record monotonic sequence baseline and surface pairing prompt option without driving gameplay
        session.recordUnpairedPacket(packet, now: now)
        peerSessions[token] = session

        if pendingCandidate?.connectionToken == token {
            pendingCandidateLastUptime = now
        } else if pendingCandidate == nil || (now - pendingCandidateLastUptime) > 2.0 {
            let candidate = WatchPairingCandidate(
                connectionToken: token,
                canonicalHost: session.canonicalHost,
                displayHost: session.displayHost
            )
            pendingCandidate = candidate
            pendingCandidateLastUptime = now
            emitPairingCandidate(candidate)
        }
    }

    // MARK: - Endpoint Normalization & Callbacks

    private static func extractHostAndPort(from endpoint: NWEndpoint) -> (canonical: String, display: String, port: UInt16)? {
        guard case let .hostPort(host, port) = endpoint else { return nil }
        let rawHost: String
        switch host {
        case .ipv4(let v4):
            rawHost = "\(v4)"
        case .ipv6(let v6):
            rawHost = "\(v6)"
        case .name(let hostname, _):
            rawHost = hostname
        @unknown default:
            rawHost = "\(host)"
        }
        let canon = normalizeHostString(rawHost)
        guard !canon.isEmpty else { return nil }
        let disp = displayHostString(from: canon)
        return (canon, disp, port.rawValue)
    }

    nonisolated static func normalizeHostString(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
            trimmed.removeFirst()
            trimmed.removeLast()
        }
        if trimmed.hasPrefix("::ffff:") {
            trimmed = String(trimmed.dropFirst("::ffff:".count))
        }
        return trimmed
    }

    private static func displayHostString(from canonical: String) -> String {
        if let pct = canonical.firstIndex(of: "%") {
            return String(canonical[..<pct])
        }
        return canonical
    }

    private func emitVerifiedControl(_ event: VerifiedWristControlEvent) {
        let handler = onVerifiedControlEvent
        handler?(event)
    }

    private func emitPairingCandidate(_ candidate: WatchPairingCandidate?) {
        let handler = onPairingCandidateChanged
        handler?(candidate)
    }

    private func emitAuthorizedHost(_ host: String?, epoch: UInt64) {
        let handler = onAuthorizedHostChanged
        handler?(host, epoch)
    }

    private func emitStateChange(_ state: NWListener.State) {
        let handler = onStateChange
        handler?(state)
    }

    private func emitPacketError(_ error: Error) {
        let handler = onPacketError
        handler?(error)
    }
}
