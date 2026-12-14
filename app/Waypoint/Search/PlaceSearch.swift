import MapKit

/// Autocomplete via MKLocalSearchCompleter, then resolve the chosen suggestion
/// to a coordinate with MKLocalSearch.
@MainActor
final class PlaceSearch: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var query = "" {
        didSet { updateQuery() }
    }
    @Published private(set) var suggestions: [MKLocalSearchCompletion] = []
    @Published private(set) var errorMessage: String?

    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    /// If the query is a literal "lat, lon", skip search entirely.
    var parsedCoordinate: Coordinate? { Coordinate.parse(query) }

    func bias(to region: MKCoordinateRegion) {
        completer.region = region
    }

    private func updateQuery() {
        errorMessage = nil
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || parsedCoordinate != nil {
            suggestions = []
            completer.cancel()
        } else {
            completer.queryFragment = trimmed
        }
    }

    func resolve(_ completion: MKLocalSearchCompletion) async -> (Coordinate, String)? {
        let request = MKLocalSearch.Request(completion: completion)
        do {
            let response = try await MKLocalSearch(request: request).start()
            guard let item = response.mapItems.first else { return nil }
            // NOTE: placemark is deprecated on iOS 26 in favour of item.location;
            // still works, revisit once the deployment target moves up.
            return (Coordinate(item.placemark.coordinate), item.name ?? completion.title)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func reset() {
        query = ""
        suggestions = []
    }

    // MARK: MKLocalSearchCompleterDelegate (called on the main thread)

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let results = completer.results
        Task { @MainActor in self.suggestions = Array(results.prefix(8)) }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor in self.errorMessage = message }
    }
}
