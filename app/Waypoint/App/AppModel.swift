import CoreLocation
import MapKit
import SwiftUI

/// UI state for the whole app. Owns the pin, the simulation status, the location
/// service and the background keep-alive. Views read it from the environment.
@MainActor
@Observable
final class AppModel {
    var pin: Coordinate?
    var pinTitle: String?
    var status: SimulationStatus = .idle
    var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    var authorization: CLAuthorizationStatus = .notDetermined

    var showSetup = !AppFiles.hasPairingFile

    private let service: LocationSimulating
    var diagnostics: DeviceDiagnosing? { service as? DeviceDiagnosing }
    private let keeper = BackgroundKeeper()

    init(service: LocationSimulating) {
        self.service = service
        authorization = keeper.authorization
        keeper.onAuthorizationChange = { [weak self] in self?.authorization = $0 }
        listenForSessionEvents()
    }

    func onLaunch() {
        keeper.requestWhenInUse()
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

    /// Start, or move an active simulation to the current pin.
    func start() async {
        guard let pin, !status.isBusy else { return }
        keeper.requestAlwaysIfNeeded()
        // Keep-alive must start while we're in the foreground, before the session opens.
        keeper.begin()
        status = .starting(pin)
        do {
            try await service.setLocation(pin)
            status = .active(pin)
        } catch {
            status = .failed(error.localizedDescription)
            keeper.end()
        }
    }

    func stop() async {
        guard !status.isBusy else { return }
        status = .stopping
        do {
            try await service.clearLocation()
            status = .idle
        } catch {
            status = .failed(error.localizedDescription)
        }
        // Even if the clear failed, don't keep the app alive with no session to protect.
        // The phone reverts on its own once the connection is gone.
        keeper.end()
    }

    private func listenForSessionEvents() {
        let events = service.events
        Task { [weak self] in
            for await event in events {
                guard let self else { return }
                switch event {
                case .dropped(let reason):
                    self.status = .failed("Connection lost: \(reason)")
                    self.keeper.end()
                }
            }
        }
    }
}

enum SimulationStatus: Equatable {
    case idle
    case starting(Coordinate)
    case active(Coordinate)
    case stopping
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
