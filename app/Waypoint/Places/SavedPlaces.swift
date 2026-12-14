import Foundation

struct SavedPlace: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var latitude: Double
    var longitude: Double

    var coordinate: Coordinate { Coordinate(latitude: latitude, longitude: longitude) }
}

/// Saved places as a JSON file in Application Support. A handful of entries, so a
/// file beats SwiftData: no schema migrations, trivially readable from App Intents.
@MainActor
@Observable
final class SavedPlaces {
    private(set) var places: [SavedPlace] = []
    private let url = AppFiles.support.appending(path: "places.json")

    init() {
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([SavedPlace].self, from: data) {
            places = decoded
        }
    }

    func add(_ c: Coordinate, name: String) {
        places.append(SavedPlace(name: name, latitude: c.latitude, longitude: c.longitude))
        save()
    }

    func remove(at offsets: IndexSet) {
        places.remove(atOffsets: offsets)
        save()
    }

    func move(from: IndexSet, to: Int) {
        places.move(fromOffsets: from, toOffset: to)
        save()
    }

    func rename(_ id: SavedPlace.ID, to name: String) {
        guard let i = places.firstIndex(where: { $0.id == id }) else { return }
        places[i].name = name
        save()
    }

    func contains(_ c: Coordinate) -> Bool {
        places.contains { abs($0.latitude - c.latitude) < 1e-6 && abs($0.longitude - c.longitude) < 1e-6 }
    }

    /// Read-only snapshot for App Intents, which may run before any view exists.
    nonisolated static func load() -> [SavedPlace] {
        let url = AppFiles.support.appending(path: "places.json")
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([SavedPlace].self, from: data)) ?? []
    }

    private func save() {
        do {
            try JSONEncoder().encode(places).write(to: url, options: .atomic)
        } catch {
            print("[SavedPlaces] save failed: \(error)")
        }
    }
}
