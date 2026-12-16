import Foundation
import Network

/// UDP host listener accepting 100 Hz `ControlPacket` datagrams and replying with `TelemetryPacket`s.
/// Supports both Bonjour (`_xg2wrist._udp`) advertising and direct localhost/LAN port binding.
///
/// - Note: Packet and error callbacks are invoked on the internal serial transport queue
///   outside the callback-registration lock. UI consumers should hop explicitly to `@MainActor`.
public final class WristLinkHost: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.machveil.wristlink.host", qos: .userInteractive)
    private let callbacksLock = NSLock()

    private var _onControlPacket: (@Sendable (ControlPacket) -> Void)?
    private var _onPacketError: (@Sendable (Error) -> Void)?
    private var _onStateChange: (@Sendable (NWListener.State) -> Void)?

    public var onControlPacket: (@Sendable (ControlPacket) -> Void)? {
        get {
            callbacksLock.lock()
            defer { callbacksLock.unlock() }
            return _onControlPacket
        }
        set {
            callbacksLock.lock()
            _onControlPacket = newValue
            callbacksLock.unlock()
        }
    }

    public var onPacketError: (@Sendable (Error) -> Void)? {
        get {
            callbacksLock.lock()
            defer { callbacksLock.unlock() }
            return _onPacketError
        }
        set {
            callbacksLock.lock()
            _onPacketError = newValue
            callbacksLock.unlock()
        }
    }

    public var onStateChange: (@Sendable (NWListener.State) -> Void)? {
        get {
            callbacksLock.lock()
            defer { callbacksLock.unlock() }
            return _onStateChange
        }
        set {
            callbacksLock.lock()
            _onStateChange = newValue
            callbacksLock.unlock()
        }
    }

    // Confined exclusively to `queue`
    private var sessionID: UInt64 = 0
    private var listener: NWListener?
    private var peerConnections: [ObjectIdentifier: NWConnection] = [:]
    private var latestPeerConnection: NWConnection?

    public init() {}

    /// Starts (or replaces) the UDP host listener and awaits the bound UDP port.
    /// - Parameters:
    ///   - port: Specific UDP port (`0` for an ephemeral OS-assigned port).
    ///   - bonjourName: If non-nil, advertises `_xg2wrist._udp` via Bonjour.
    /// - Returns: The actual bound local UDP port.
    public func start(port: UInt16 = 0, bonjourName: String? = nil) async throws -> UInt16 {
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

        final class ContinuationGate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<UInt16, Error>?

            func install(_ cont: CheckedContinuation<UInt16, Error>) {
                lock.lock()
                continuation = cont
                lock.unlock()
            }

            func resume(with result: Result<UInt16, Error>) -> Bool {
                lock.lock()
                let cont = continuation
                continuation = nil
                lock.unlock()
                guard let cont else { return false }
                cont.resume(with: result)
                return true
            }
        }

        let gate = ContinuationGate()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)

                self.queue.async { [self] in
                    // Tear down any previous listener & peer connections before starting a new session
                    self.teardownCurrentSessionOnQueue()
                    self.sessionID &+= 1
                    let mySession = self.sessionID

                    if Task.isCancelled {
                        _ = gate.resume(with: .failure(CancellationError()))
                        return
                    }

                    nwListener.newConnectionHandler = { [weak self] connection in
                        guard let self else {
                            connection.cancel()
                            return
                        }
                        guard self.sessionID == mySession else {
                            connection.cancel()
                            return
                        }
                        self.acceptPeerOnQueue(connection, sessionID: mySession)
                    }

                    nwListener.stateUpdateHandler = { [weak self] state in
                        guard let self, self.sessionID == mySession else { return }
                        self.emitStateChange(state)

                        switch state {
                        case .ready:
                            let actualPort = nwListener.port?.rawValue ?? port
                            _ = gate.resume(with: .success(actualPort))
                        case .waiting(let error):
                            self.emitPacketError(error)
                            if gate.resume(with: .failure(error)) {
                                self.teardownCurrentSessionOnQueue()
                            }
                        case .failed(let error):
                            if !gate.resume(with: .failure(error)) {
                                self.emitPacketError(error)
                            }
                            self.teardownCurrentSessionOnQueue()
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
                    self.teardownCurrentSessionOnQueue()
                } else {
                    nwListener.cancel()
                }
                _ = gate.resume(with: .failure(CancellationError()))
            }
        }
    }

    /// Broadcasts a 32-byte `TelemetryPacket` back to the active Watch/client UDP peer(s).
    public func sendTelemetry(_ packet: TelemetryPacket) {
        let data = packet.encode()
        queue.async { [weak self] in
            guard let self else { return }
            let mySession = self.sessionID
            if let primary = self.latestPeerConnection {
                primary.send(content: data, completion: .contentProcessed { [weak self] error in
                    guard let self, self.sessionID == mySession else { return }
                    if let error {
                        self.emitPacketError(error)
                    }
                })
            } else {
                for conn in self.peerConnections.values {
                    conn.send(content: data, completion: .idempotent)
                }
            }
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.teardownCurrentSessionOnQueue()
        }
    }

    private func teardownCurrentSessionOnQueue() {
        sessionID &+= 1
        for conn in peerConnections.values {
            conn.cancel()
        }
        peerConnections.removeAll()
        latestPeerConnection = nil
        listener?.cancel()
        listener = nil
    }

    private func acceptPeerOnQueue(_ connection: NWConnection, sessionID: UInt64) {
        let id = ObjectIdentifier(connection)
        peerConnections[id] = connection
        latestPeerConnection = connection

        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.sessionID == sessionID else { return }
            switch state {
            case .failed, .cancelled:
                self.peerConnections.removeValue(forKey: id)
                if self.latestPeerConnection === connection {
                    self.latestPeerConnection = self.peerConnections.values.first
                }
            default:
                break
            }
        }

        connection.start(queue: queue)
        receiveNextControlDatagramOnQueue(on: connection, sessionID: sessionID)
    }

    private func receiveNextControlDatagramOnQueue(on connection: NWConnection, sessionID: UInt64) {
        connection.receiveMessage { [weak self] content, _, _, error in
            guard let self, self.sessionID == sessionID else { return }
            if let content, !content.isEmpty {
                do {
                    let packet = try ControlPacket.decode(from: content)
                    self.latestPeerConnection = connection
                    self.emitControlPacket(packet)
                } catch {
                    self.emitPacketError(error)
                }
            }
            if let error {
                self.emitPacketError(error)
                return
            }
            self.receiveNextControlDatagramOnQueue(on: connection, sessionID: sessionID)
        }
    }

    private func emitControlPacket(_ packet: ControlPacket) {
        let handler = onControlPacket
        handler?(packet)
    }

    private func emitPacketError(_ error: Error) {
        let handler = onPacketError
        handler?(error)
    }

    private func emitStateChange(_ state: NWListener.State) {
        let handler = onStateChange
        handler?(state)
    }
}

/// UDP client sending 100 Hz `ControlPacket`s to a `WristLinkHost` and receiving `TelemetryPacket`s.
/// Supports both Bonjour (`_xg2wrist._udp`) discovery and direct `(host, port)` binding.
///
/// - Note: Packet, discovery, and error callbacks are invoked on the internal serial transport queue
///   outside the callback-registration lock. UI consumers should hop explicitly to `@MainActor`.
public final class WristLinkClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.machveil.wristlink.client", qos: .userInteractive)
    private let callbacksLock = NSLock()

    private var _onTelemetryPacket: (@Sendable (TelemetryPacket) -> Void)?
    private var _onDiscoveredEndpoints: (@Sendable ([NWEndpoint]) -> Void)?
    private var _onPacketError: (@Sendable (Error) -> Void)?
    private var _onStateChange: (@Sendable (NWConnection.State) -> Void)?

    public var onTelemetryPacket: (@Sendable (TelemetryPacket) -> Void)? {
        get {
            callbacksLock.lock()
            defer { callbacksLock.unlock() }
            return _onTelemetryPacket
        }
        set {
            callbacksLock.lock()
            _onTelemetryPacket = newValue
            callbacksLock.unlock()
        }
    }

    public var onDiscoveredEndpoints: (@Sendable ([NWEndpoint]) -> Void)? {
        get {
            callbacksLock.lock()
            defer { callbacksLock.unlock() }
            return _onDiscoveredEndpoints
        }
        set {
            callbacksLock.lock()
            _onDiscoveredEndpoints = newValue
            callbacksLock.unlock()
        }
    }

    public var onPacketError: (@Sendable (Error) -> Void)? {
        get {
            callbacksLock.lock()
            defer { callbacksLock.unlock() }
            return _onPacketError
        }
        set {
            callbacksLock.lock()
            _onPacketError = newValue
            callbacksLock.unlock()
        }
    }

    public var onStateChange: (@Sendable (NWConnection.State) -> Void)? {
        get {
            callbacksLock.lock()
            defer { callbacksLock.unlock() }
            return _onStateChange
        }
        set {
            callbacksLock.lock()
            _onStateChange = newValue
            callbacksLock.unlock()
        }
    }

    // Confined exclusively to `queue`
    private var connectionSessionID: UInt64 = 0
    private var browserSessionID: UInt64 = 0
    private var connection: NWConnection?
    private var browser: NWBrowser?

    public init() {}

    /// Connects directly to a specific `(host, port)` (e.g. `"127.0.0.1"` for loopback or LAN IP).
    public func connect(host: String, port: UInt16) async throws {
        guard port != 0, let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw WristLinkPacketError.invalidLength(Int(port))
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        try await connect(to: endpoint)
    }

    /// Connects to a discovered Bonjour or explicit `NWEndpoint`, cancelling any prior connection.
    public func connect(to endpoint: NWEndpoint) async throws {
        let params = NWParameters.udp
        let conn = NWConnection(to: endpoint, using: params)

        final class ConnectGate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Error>?

            func install(_ cont: CheckedContinuation<Void, Error>) {
                lock.lock()
                continuation = cont
                lock.unlock()
            }

            func resume(with result: Result<Void, Error>) -> Bool {
                lock.lock()
                let cont = continuation
                continuation = nil
                lock.unlock()
                guard let cont else { return false }
                cont.resume(with: result)
                return true
            }
        }

        let gate = ConnectGate()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                gate.install(continuation)

                self.queue.async { [self] in
                    self.connection?.cancel()
                    self.connection = nil
                    self.connectionSessionID &+= 1
                    let mySession = self.connectionSessionID

                    if Task.isCancelled {
                        _ = gate.resume(with: .failure(CancellationError()))
                        return
                    }

                    conn.stateUpdateHandler = { [weak self] state in
                        guard let self, self.connectionSessionID == mySession, self.connection === conn else {
                            return
                        }
                        self.emitStateChange(state)

                        switch state {
                        case .ready:
                            if gate.resume(with: .success(())) {
                                self.receiveNextTelemetryDatagramOnQueue(on: conn, sessionID: mySession)
                            }
                        case .waiting(let error):
                            self.emitPacketError(error)
                            if gate.resume(with: .failure(error)) {
                                self.connectionSessionID &+= 1
                                conn.cancel()
                                self.connection = nil
                            }
                        case .failed(let error):
                            if !gate.resume(with: .failure(error)) {
                                self.emitPacketError(error)
                            }
                            self.connectionSessionID &+= 1
                            conn.cancel()
                            self.connection = nil
                        case .cancelled:
                            _ = gate.resume(with: .failure(CancellationError()))
                        default:
                            break
                        }
                    }

                    self.connection = conn
                    conn.start(queue: self.queue)
                }
            }
        } onCancel: {
            self.queue.async {
                if self.connection === conn {
                    self.connectionSessionID &+= 1
                    self.connection?.cancel()
                    self.connection = nil
                } else {
                    conn.cancel()
                }
                _ = gate.resume(with: .failure(CancellationError()))
            }
        }
    }

    /// Starts browsing for `_xg2wrist._udp` Bonjour hosts on the local network.
    public func startBonjourDiscovery(autoConnectFirst: Bool = false) {
        let descriptor = NWBrowser.Descriptor.bonjour(
            type: WristLinkWire.bonjourServiceType,
            domain: nil
        )
        let nwBrowser = NWBrowser(for: descriptor, using: .udp)
        queue.async { [self] in
            self.browser?.cancel()
            self.browserSessionID &+= 1
            let myBrowserSession = self.browserSessionID

            nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self, self.browserSessionID == myBrowserSession, self.browser === nwBrowser else {
                    return
                }
                let endpoints = results.map(\.endpoint)
                self.emitDiscoveredEndpoints(endpoints)
                if autoConnectFirst, self.connection == nil, let first = endpoints.first {
                    Task {
                        try? await self.connect(to: first)
                    }
                }
            }

            self.browser = nwBrowser
            nwBrowser.start(queue: self.queue)
        }
    }

    public func stopBonjourDiscovery() {
        queue.async {
            self.browserSessionID &+= 1
            self.browser?.cancel()
            self.browser = nil
        }
    }

    /// Sends a 32-byte `ControlPacket` datagram over UDP on the active session.
    public func sendControl(_ packet: ControlPacket) {
        let data = packet.encode()
        queue.async { [weak self] in
            guard let self, let conn = self.connection else { return }
            let mySession = self.connectionSessionID
            conn.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self, self.connectionSessionID == mySession, self.connection === conn else {
                    return
                }
                if let error {
                    self.emitPacketError(error)
                }
            })
        }
    }

    public func disconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.browserSessionID &+= 1
            self.browser?.cancel()
            self.browser = nil

            self.connectionSessionID &+= 1
            self.connection?.cancel()
            self.connection = nil
        }
    }

    private func receiveNextTelemetryDatagramOnQueue(on connection: NWConnection, sessionID: UInt64) {
        connection.receiveMessage { [weak self] content, _, _, error in
            guard let self, self.connectionSessionID == sessionID, self.connection === connection else {
                return
            }
            if let content, !content.isEmpty {
                do {
                    let packet = try TelemetryPacket.decode(from: content)
                    self.emitTelemetryPacket(packet)
                } catch {
                    self.emitPacketError(error)
                }
            }
            if let error {
                self.emitPacketError(error)
                return
            }
            self.receiveNextTelemetryDatagramOnQueue(on: connection, sessionID: sessionID)
        }
    }

    private func emitTelemetryPacket(_ packet: TelemetryPacket) {
        let handler = onTelemetryPacket
        handler?(packet)
    }

    private func emitDiscoveredEndpoints(_ endpoints: [NWEndpoint]) {
        let handler = onDiscoveredEndpoints
        handler?(endpoints)
    }

    private func emitPacketError(_ error: Error) {
        let handler = onPacketError
        handler?(error)
    }

    private func emitStateChange(_ state: NWConnection.State) {
        let handler = onStateChange
        handler?(state)
    }
}
