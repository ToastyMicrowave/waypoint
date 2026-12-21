import CoreLocation

/// Keeps the app process alive in the background while a simulation is running.
///
/// Why: the DVT connection lives inside this process. If iOS suspends the app, the
/// socket stops being serviced, the connection drops, and the phone reverts to the
/// real location within seconds. iOS only lets an App Store-style app run
/// indefinitely in the background for a few reasons; continuous location updates
/// (UIBackgroundModes = location) is the one that fits.
///
/// Two pieces, both needed:
/// - `startUpdatingLocation` with `allowsBackgroundLocationUpdates` is what actually
///   keeps the process running.
/// - `CLBackgroundActivitySession` (iOS 17+) marks this as a user-visible background
///   location session (blue status-bar pill). That keeps it alive with only
///   When In Use permission, as long as it was started while the app was in front.
///
/// We don't care about the fixes themselves, so we ask for as little as possible
/// (see init). If iOS suspends us anyway, the session drops and AppModel reconnects
/// when the app is next in front or the phone next joins Wi-Fi.
@MainActor
final class BackgroundKeeper: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var activity: CLBackgroundActivitySession?
    private(set) var isRunning = false

    var onAuthorizationChange: ((CLAuthorizationStatus) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        // Coarsest accuracy plus a big distance filter: iOS can serve this from cell
        // towers, never needs to power the GPS for us, and almost never wakes us with
        // a fix. The process still counts as "updating location", which is all we want.
        // Other apps' requests are unaffected: locationd runs at the best level any app
        // asks for, so Maps navigation still gets full GPS.
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = 3_000
        manager.pausesLocationUpdatesAutomatically = false  // otherwise iOS may pause us when "stationary"
        manager.activityType = .other
    }

    var authorization: CLAuthorizationStatus { manager.authorizationStatus }

    /// Step 1, on first launch. iOS requires When In Use before it will offer Always.
    func requestWhenInUse() {
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
    }

    /// Step 2, on the first Start. iOS shows the upgrade prompt at most once;
    /// after that the user has to change it in Settings.
    func requestAlwaysIfNeeded() {
        if manager.authorizationStatus == .authorizedWhenInUse {
            manager.requestAlwaysAuthorization()
        }
    }

    func begin() {
        guard !isRunning else { return }
        // Crashes if UIBackgroundModes doesn't contain "location"; project.yml sets it.
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        activity = CLBackgroundActivitySession()
        manager.startUpdatingLocation()
        isRunning = true
    }

    func end() {
        guard isRunning else { return }
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        activity?.invalidate()
        activity = nil
        isRunning = false
    }

    // MARK: CLLocationManagerDelegate

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Intentionally ignored: updates exist only to keep the process alive.
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        print("[BackgroundKeeper] location error: \(error.localizedDescription)")
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in self.onAuthorizationChange?(status) }
    }
}
