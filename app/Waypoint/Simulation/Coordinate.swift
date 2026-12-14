import CoreLocation

/// Plain lat/lon value. Deliberately not CLLocationCoordinate2D: this is the type
/// that crosses the FFI boundary later (maps 1:1 to a `#[repr(C)] struct { f64, f64 }`),
/// and it is Equatable/Sendable, which CLLocationCoordinate2D is not.
struct Coordinate: Equatable, Hashable, Sendable {
    var latitude: Double
    var longitude: Double

    init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    init(_ cl: CLLocationCoordinate2D) {
        self.init(latitude: cl.latitude, longitude: cl.longitude)
    }

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var isValid: Bool {
        (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }

    /// 6 decimals ≈ 0.11 m at the equator, more precision than GPS gives anyway.
    var formatted: String {
        String(format: "%.6f, %.6f", latitude, longitude)
    }

    /// Parses "37.3349, -122.0090" (comma and/or whitespace separated).
    static func parse(_ text: String) -> Coordinate? {
        let parts = text
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map(String.init)
        guard parts.count == 2,
              let lat = Double(parts[0]),
              let lon = Double(parts[1]) else { return nil }
        let c = Coordinate(latitude: lat, longitude: lon)
        return c.isValid ? c : nil
    }
}
