import CoreLocation
import Network
import MapKit
import SwiftUI
import WaypointCore

/// UI state for the whole app. Owns the pin, the simulation status, the location
/// service, route playback and the background keep-alive. Views read it from the
/// environment; App Intents reach it through `AppModel.shared`.
@MainActor
@Observable
final class AppModel {
    /// One per process. App Intents run inside the app process (openAppWhenRun) and
    /// must drive the same session the UI shows, so they need a shared instance.
    static let shared = AppModel(service: RustLocationService(endpoint: { try AppFiles.endpoint() }))

    var pin: Coordinate?
    var pinTitle: String?
    var status: SimulationStatus = .idle
    var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    var authorization: CLAuthorizationStatus = .notDetermined
    var showSetup = !AppFiles.hasPairingFile

    let places = SavedPlaces()

    // Route playback
    var route: GPXRoute?
    var routeSpeed: RouteSpeed = .walk
    var routeLoops = false
    private(set) var routeProgress: Double = 0   // metres along the route
    private var routeTask: Task<Void, Never>?
    var isPlayingRoute: Bool { routeTask != nil }

    private let service: LocationSimulating
    var diagnostics: DeviceDiagnosing? { service as? DeviceDiagnosing }
    private let keeper = BackgroundKeeper()

    /// What the user asked for, independent of whether the connection is up right
    /// now. Auto-reconnect restores this after a drop; Stop sets it to nil.
    private var desired: Coordinate?
    private var reconnectTask: Task<Void, Never>?

    /// The user tapped Disconnect: don't auto-connect again until they Start.
    private var userDisconnected = false
    private let pathMonitor = NWPathMonitor()
    private var onWiFi = false
    private var autoConnectTask: Task<Void, Never>?

    init(service: LocationSimulating) {
        self.service = service
        authorization = keeper.authorization
        keeper.onAuthorizationChange = { [weak self] in self?.authorization = $0 }
        listenForSessionEvents()
        watchWiFi()
    }

    func onLaunch() {
        Loopback.start()
        AppFiles.protectPairingFile()
        keeper.requestWhenInUse()
        Task {
            // Not at the same moment as the location prompt: iOS shows one at a time.
            try? await Task.sleep(for: .seconds(4))
            await SigningInfo.scheduleReminders()
        }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "autotest") { Task { await autotest() } }
        #endif
    }

    /// Back in the foreground: if we meant to be simulating but the session died
    /// while suspended, reconnect now (foreground is the best time to restart the
    /// background session, too).
    func onForeground() {
        Loopback.start()
        if desired != nil, status.activeCoordinate == nil, !status.isBusy, reconnectTask == nil {
            scheduleReconnect(reason: "returned to foreground", immediately: true)
        } else {
            autoConnectIfUseful(reason: "foreground")
        }
    }

    // MARK: - Auto-connect on Wi-Fi

    /// iOS only accepts new developer-service connections while the iPhone is joined
    /// to Wi-Fi, and an open connection keeps working after Wi-Fi goes. So connect
    /// whenever Wi-Fi is there and we aren't connected, and Start works later on 5G.
    var autoConnect: Bool {
        get { UserDefaults.standard.object(forKey: "autoConnect") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoConnect") }
    }

    private func watchWiFi() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            Task { @MainActor [weak self] in
                guard let self, wifi != self.onWiFi else { return }
                self.onWiFi = wifi
                if wifi { self.autoConnectIfUseful(reason: "joined Wi-Fi") }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "waypoint.path"))
    }

    private func autoConnectIfUseful(reason: String) {
        guard autoConnect, holdConnection, onWiFi, !userDisconnected, AppFiles.hasPairingFile,
              autoConnectTask == nil, reconnectTask == nil else { return }
        switch status {
        case .idle, .failed: break
        default: return
        }
        autoConnectTask = Task { [weak self] in
            defer { self?.autoConnectTask = nil }
            // Only if the WireGuard tunnel is already on: running the VPN Shortcut
            // would throw the user into another app they didn't ask for.
            guard await VPNSwitcher.tunnelUp() else {
                LogStore.shared.append("[auto] \(reason): WireGuard tunnel is off, not connecting")
                return
            }
            guard let self else { return }
            switch self.status {
            case .idle, .failed: await self.connectQuietly(reason: reason)
            default: return
            }
        }
    }

    private func connectQuietly(reason: String) async {
        keeper.begin()
        do {
            try await service.connect()
            LogStore.shared.append("[auto] connected (\(reason))")
            if desired == nil, !status.isBusy { status = .standby }
        } catch {
            LogStore.shared.append("[auto] connect failed (\(reason)): \(error.localizedDescription)")
            if case .standby = status {} else if status.activeCoordinate == nil { keeper.end() }
        }
    }

    /// Nil when background keep-alive should work; otherwise a short explanation.
    var backgroundWarning: String? {
        switch authorization {
        case .denied, .restricted:
            "Location access is off, so iOS will suspend Waypoint in the background and the simulation will drop. Turn it on in Settings."
        case .authorizedWhenInUse:
            "Background works while the blue location pill shows. \"Always\" is more robust."
        default:
            nil
        }
    }

    func dropPin(at coordinate: Coordinate, title: String? = nil, recenter: Bool = false) {
        pin = coordinate
        pinTitle = title
        if recenter {
            camera = .region(MKCoordinateRegion(
                center: coordinate.clCoordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
            ))
        }
    }

    func clearPin() {
        pin = nil
        pinTitle = nil
    }

    /// Developer self-test, triggered by launching with `-autotest YES` (devicectl).
    /// Lets the Mac run the full on-device flow and read the result back from
    /// Library/Application Support/autotest.log without anyone tapping.
    func autotest() async {
        let log = LogStore.shared
        log.append("[autotest] start, host \(AppFiles.host), rp \(AppFiles.hasRPPairingFile)")
        let t0 = Date()
        do {
            if let d = diagnostics {
                log.append("[autotest] probe: \(try await d.probe())")
                log.append("[autotest] ddi mounted now: \(try await d.ensureDDI())")
            }
            let paris = Coordinate(latitude: 48.8584, longitude: 2.2945)
            await simulate(paris)
            log.append("[autotest] status after start (\(String(format: "%.2f", Date().timeIntervalSince(t0))) s): \(status)")
            try? await Task.sleep(for: .seconds(20))
            log.append("[autotest] status after 20 s: \(status)")
            await stop()
            log.append("[autotest] status after stop: \(status)")
        } catch {
            log.append("[autotest] FAILED: \(error.localizedDescription)")
        }
        let st = wp_loopback_stats()
        log.append("[autotest] loopback datagrams \(st.datagrams) handshakes \(st.handshakes) reflected \(st.reflected) errors \(st.errors)")
        try? log.text.write(to: AppFiles.support.appending(path: "autotest.log"), atomically: true, encoding: .utf8)
    }

    // MARK: - Start / Stop

    /// One tap from the saved-places bar: pin it, show it, and start (or move) there.
    func go(to place: SavedPlace) async {
        dropPin(at: place.coordinate, title: place.name, recenter: true)
        await start()
    }

    /// Start, or move an active simulation to the current pin.
    func start() async {
        guard let pin else { return }
        stopRoute()
        await simulate(pin)
    }

    /// Set the location to `c`, opening the session if needed.
    func simulate(_ c: Coordinate) async {
        guard !status.isBusy else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        desired = c
        userDisconnected = false
        keeper.requestAlwaysIfNeeded()
        // Keep-alive must start while we're in the foreground, before the session opens.
        keeper.begin()
        let wasConnected: Bool = {
            switch status { case .active, .standby: true; default: false }
        }()
        status = .starting(c)
        if !wasConnected {
            // A new connection needs the WireGuard tunnel; switch to it if needed.
            _ = await VPNSwitcher.ensureTunnel()
        }
        do {
            try await service.setLocation(c)
            status = .active(c)
        } catch {
            status = .failed(error.localizedDescription)
            desired = nil
            keeper.end()
        }
    }

    func stop() async {
        guard !status.isBusy else { return }
        stopRoute()
        reconnectTask?.cancel()
        reconnectTask = nil
        desired = nil
        status = .stopping
        do {
            try await service.clearLocation()
        } catch {
            status = .failed(error.localizedDescription)
            await service.disconnect()
            keeper.end()
            return
        }
        if holdConnection {
            // Stay connected (and keep running in the background) so the next Start
            // works even after Wi-Fi is gone. iOS only accepts new developer-service
            // connections while Wi-Fi is joined; an open one survives without it.
            status = .standby
        } else {
            await disconnect()
        }
    }

    /// Close the connection and let the app sleep. The next Start needs Wi-Fi.
    func disconnect() async {
        stopRoute()
        reconnectTask?.cancel()
        reconnectTask = nil
        desired = nil
        userDisconnected = true
        await service.disconnect()
        status = .idle
        keeper.end()
    }

    /// Keep the connection open after Stop. On by default; costs some battery,
    /// because the app keeps running in the background.
    var holdConnection: Bool {
        get { UserDefaults.standard.object(forKey: "holdConnection") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "holdConnection") }
    }

    var isSimulating: Bool { desired != nil }

    // MARK: - Routes

    func loadRoute(from url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let r = try GPXRoute.parse(data, fallbackName: url.deletingPathExtension().lastPathComponent)
        stopRoute()
        route = r
        routeProgress = 0
        if let first = r.points.first {
            dropPin(at: first, title: r.name, recenter: true)
        }
    }

    func clearRoute() {
        stopRoute()
        route = nil
    }

    /// Walk the route at `routeSpeed`, updating the simulated location once a second.
    /// Apple Maps interpolates between fixes, so 1 Hz looks smooth.
    func playRoute() {
        guard let route, routeTask == nil else { return }
        if routeProgress >= route.length { routeProgress = 0 }
        routeTask = Task { [weak self] in
            guard let self else { return }
            await self.simulate(route.position(at: self.routeProgress))
            guard self.status.activeCoordinate != nil else { self.routeTask = nil; return }
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { break }
                let now = ContinuousClock.now
                let dt = (now - last).seconds
                last = now
                // Pause while reconnecting; resume where we were.
                guard self.status.activeCoordinate != nil else { continue }
                self.routeProgress += self.routeSpeed.metresPerSecond * dt
                if self.routeProgress >= route.length {
                    if self.routeLoops { self.routeProgress = 0 } else { self.routeProgress = route.length }
                }
                let c = route.position(at: self.routeProgress)
                self.desired = c
                do {
                    try await self.service.setLocation(c)
                    self.status = .active(c)
                } catch {
                    // A drop event will trigger reconnect; keep the loop alive.
                }
                if self.routeProgress >= route.length && !self.routeLoops { break }
            }
            self.routeTask = nil
        }
    }

    func stopRoute() {
        routeTask?.cancel()
        routeTask = nil
    }

    // MARK: - Auto-reconnect

    private func listenForSessionEvents() {
        let events = service.events
        Task { [weak self] in
            for await event in events {
                guard let self else { return }
                switch event {
                case .dropped(let reason):
                    if self.desired != nil {
                        self.scheduleReconnect(reason: reason, immediately: false)
                    } else {
                        self.status = .failed("Connection lost: \(reason). Reconnecting needs Wi-Fi.")
                        self.keeper.end()
                    }
                }
            }
        }
    }

    /// Exponential backoff 1, 2, 4 … 30 s, for up to ~5 minutes. Keeps the background
    /// keeper running meanwhile, otherwise iOS suspends us and nothing reconnects.
    private func scheduleReconnect(reason: String, immediately: Bool) {
        guard reconnectTask == nil else { return }
        reconnectTask = Task { [weak self] in
            var delay: Double = immediately ? 0 : 1
            for attempt in 1...15 {
                guard let self, !Task.isCancelled else { return }
                self.status = .reconnecting(attempt: attempt, reason: reason)
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard !Task.isCancelled, let target = self.desired else { return }
                do {
                    try await self.service.setLocation(target)
                    self.status = .active(target)
                    self.reconnectTask = nil
                    return
                } catch {
                    delay = min(max(delay * 2, 1), 30)
                }
            }
            guard let self else { return }
            self.reconnectTask = nil
            self.desired = nil
            self.stopRoute()
            self.status = .failed("Connection lost and couldn't reconnect: \(reason)")
            self.keeper.end()
        }
    }
}

enum SimulationStatus: Equatable {
    case idle
    case starting(Coordinate)
    case active(Coordinate)
    case reconnecting(attempt: Int, reason: String)
    case stopping
    /// Real location showing, connection to the phone kept open so Start works
    /// again without Wi-Fi.
    case standby
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .starting, .stopping: true
        default: false
        }
    }

    var activeCoordinate: Coordinate? {
        if case .active(let c) = self { c } else { nil }
    }
}

private extension Duration {
    var seconds: Double {
        let (s, atto) = components
        return Double(s) + Double(atto) / 1e18
    }
}
