import AppIntents

/// Shortcuts / Siri / Action button / Control Center: start and stop simulation.
///
/// Why `openAppWhenRun`: the simulated location only lasts while this process holds
/// the DVT connection, and iOS only lets us keep running in the background if the
/// background location session started while we were in the foreground. So the
/// intent brings the app forward, starts, and the user can leave again.

struct SavedPlaceEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Saved Place"
    static let defaultQuery = SavedPlaceQuery()

    var id: UUID
    var name: String
    var latitude: Double
    var longitude: Double

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)",
                              subtitle: "\(String(format: "%.5f, %.5f", latitude, longitude))")
    }

    init(_ p: SavedPlace) {
        id = p.id; name = p.name; latitude = p.latitude; longitude = p.longitude
    }
}

struct SavedPlaceQuery: EntityStringQuery {
    func entities(for identifiers: [UUID]) async throws -> [SavedPlaceEntity] {
        SavedPlaces.load().filter { identifiers.contains($0.id) }.map(SavedPlaceEntity.init)
    }
    func entities(matching string: String) async throws -> [SavedPlaceEntity] {
        SavedPlaces.load().filter { $0.name.localizedCaseInsensitiveContains(string) }.map(SavedPlaceEntity.init)
    }
    func suggestedEntities() async throws -> [SavedPlaceEntity] {
        SavedPlaces.load().map(SavedPlaceEntity.init)
    }
}

struct SimulatePlaceIntent: AppIntent {
    static let title: LocalizedStringResource = "Simulate Location at Saved Place"
    static let description = IntentDescription("Moves this iPhone's location to a saved place until you stop it.")
    static let openAppWhenRun = true

    @Parameter(title: "Place") var place: SavedPlaceEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Simulate location at \(\.$place)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let c = Coordinate(latitude: place.latitude, longitude: place.longitude)
        let model = AppModel.shared
        model.dropPin(at: c, title: place.name, recenter: true)
        await model.simulate(c)
        if case .failed(let msg) = model.status { throw IntentError.message(msg) }
        return .result(dialog: "Simulating \(place.name).")
    }
}

struct SimulateCoordinateIntent: AppIntent {
    static let title: LocalizedStringResource = "Simulate Location at Coordinates"
    static let openAppWhenRun = true

    @Parameter(title: "Latitude") var latitude: Double
    @Parameter(title: "Longitude") var longitude: Double

    @MainActor
    func perform() async throws -> some IntentResult {
        let c = Coordinate(latitude: latitude, longitude: longitude)
        guard c.isValid else { throw IntentError.message("Coordinates out of range.") }
        AppModel.shared.dropPin(at: c, recenter: true)
        await AppModel.shared.simulate(c)
        if case .failed(let msg) = AppModel.shared.status { throw IntentError.message(msg) }
        return .result()
    }
}

struct StopSimulationIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Simulating Location"
    static let description = IntentDescription("Returns this iPhone to its real location.")
    // Stopping needs no foreground: if the app is alive it holds the session; if it
    // was killed, the phone already reverted.
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        await AppModel.shared.stop()
        return .result(dialog: "Back to your real location.")
    }
}

/// Toggle for the Action button / one-tap Shortcut: stops if simulating, otherwise
/// starts at the given place (or the last pin).
struct ToggleSimulationIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Simulated Location"
    static let openAppWhenRun = true

    @Parameter(title: "Place") var place: SavedPlaceEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = AppModel.shared
        if model.isSimulating {
            await model.stop()
            return .result(dialog: "Stopped. Real location restored.")
        }
        let target: Coordinate? = place.map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) } ?? model.pin
        guard let target else { throw IntentError.message("No place chosen and no pin on the map.") }
        await model.simulate(target)
        if case .failed(let msg) = model.status { throw IntentError.message(msg) }
        return .result(dialog: "Simulating location.")
    }
}

enum IntentError: Error, CustomLocalizedStringResourceConvertible {
    case message(String)
    var localizedStringResource: LocalizedStringResource {
        switch self { case .message(let m): "\(m)" }
    }
}

struct WaypointShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ToggleSimulationIntent(),
                    phrases: ["Toggle \(.applicationName)", "Toggle location in \(.applicationName)"],
                    shortTitle: "Toggle", systemImageName: "location.fill.viewfinder")
        AppShortcut(intent: SimulatePlaceIntent(),
                    phrases: ["Go to \(\.$place) with \(.applicationName)"],
                    shortTitle: "Go to Place", systemImageName: "mappin.and.ellipse")
        AppShortcut(intent: StopSimulationIntent(),
                    phrases: ["Stop \(.applicationName)"],
                    shortTitle: "Stop", systemImageName: "stop.fill")
    }
}
