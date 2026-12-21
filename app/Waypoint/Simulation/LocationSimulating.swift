import Foundation

/// The seam between the UI and the device-services backend.
///
/// IMPORTANT (measured on iOS 27.2.1 with the Rust CLI): the simulated location only
/// holds while the DVT connection stays open, and reverts a few seconds after it closes.
/// So an implementation is a long-lived session, not a fire-and-forget call:
///
///   setLocation   – opens the session if needed (tunnel → lockdown → DVT), sends the
///                   location, and KEEPS THE CONNECTION OPEN. Calling it again while the
///                   session is open just moves the location.
///   clearLocation – sends the clear, then closes the session.
///   events        – the backend reports a dropped session here (VPN died, phone locked
///                   for too long, etc.), so the UI stops claiming it is simulating.
///
/// Phase 3: a Rust static lib exposes something like
///     wp_session_t *wp_session_open(...);
///     int32_t wp_session_set(wp_session_t *, double lat, double lon);
///     int32_t wp_session_clear_and_close(wp_session_t *);
/// and `RustLocationService` conforms to this protocol, holding the session pointer.
protocol LocationSimulating: Sendable {
    func setLocation(_ coordinate: Coordinate) async throws
    /// Restore the real location. Keeps the connection open, so the next
    /// setLocation doesn't need to reconnect (which only works on Wi-Fi).
    func clearLocation() async throws
    /// Close the connection to the phone's developer services.
    func disconnect() async
    /// Open the connection (and mount the DDI) without setting a location.
    func connect() async throws
    var events: AsyncStream<SessionEvent> { get }
}

enum SessionEvent: Sendable, Equatable {
    /// The connection closed without clearLocation being called. The phone has
    /// already reverted (or will within seconds) to the real location.
    case dropped(reason: String)
}

enum LocationSimulationError: LocalizedError {
    case notConnected
    case backend(code: Int32, message: String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            "Not connected to device services."
        case .backend(let code, let message):
            "Backend error \(code): \(message)"
        }
    }
}

/// Fake backend: models the open/closed session, waits a bit, logs, and can fail
/// or drop the session so the error UI can be exercised.
actor StubLocationService: LocationSimulating {
    nonisolated let events: AsyncStream<SessionEvent>
    private nonisolated let continuation: AsyncStream<SessionEvent>.Continuation

    private(set) var isSessionOpen = false
    private(set) var current: Coordinate?
    private let latency: Duration
    private let failureRate: Double

    init(latency: Duration = .milliseconds(400), failureRate: Double = 0) {
        self.latency = latency
        self.failureRate = failureRate
        (events, continuation) = AsyncStream.makeStream(of: SessionEvent.self)
    }

    func setLocation(_ coordinate: Coordinate) async throws {
        if !isSessionOpen {
            try await Task.sleep(for: latency)   // pretend: tunnel + lockdown + DVT handshake
            try maybeFail()
            isSessionOpen = true
            print("[Stub] session opened")
        }
        try await Task.sleep(for: .milliseconds(50))
        try maybeFail()
        current = coordinate
        print("[Stub] set \(coordinate.formatted)")
    }

    func disconnect() async {}

    func connect() async throws {}

    func clearLocation() async throws {
        guard isSessionOpen else { return }
        try await Task.sleep(for: latency)
        try maybeFail()
        current = nil
        isSessionOpen = false
        print("[Stub] cleared, session closed")
    }

    /// Debug helper: behave as if the connection died.
    func simulateDrop() {
        guard isSessionOpen else { return }
        isSessionOpen = false
        current = nil
        continuation.yield(.dropped(reason: "Simulated connection loss"))
    }

    private func maybeFail() throws {
        if Double.random(in: 0..<1) < failureRate {
            throw LocationSimulationError.backend(code: -1, message: "Simulated failure")
        }
    }
}

/// Optional extra a backend can offer for the Setup screen.
protocol DeviceDiagnosing: Sendable {
    /// JSON from the core: name, iOS version, developer_mode, ddi_mounted.
    func probe() async throws -> String
    /// Mount the DDI if needed. True if it had to mount.
    func ensureDDI() async throws -> Bool
}
