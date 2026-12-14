import CoreLocation
import Foundation

/// A polyline loaded from a GPX file: track points, else route points, else waypoints.
struct GPXRoute: Sendable, Equatable {
    var name: String
    var points: [Coordinate]

    /// Cumulative distance in metres at each point; same count as `points`.
    let cumulative: [Double]
    var length: Double { cumulative.last ?? 0 }

    init(name: String, points: [Coordinate]) {
        self.name = name
        self.points = points
        var acc: [Double] = []
        var total = 0.0
        for (i, p) in points.enumerated() {
            if i > 0 { total += Self.distance(points[i - 1], p) }
            acc.append(total)
        }
        cumulative = acc
    }

    /// Position after travelling `d` metres along the route (clamped to the ends),
    /// linearly interpolated between points. Plain lat/lon interpolation is fine at
    /// GPX point spacing (metres to hundreds of metres).
    func position(at d: Double) -> Coordinate {
        guard let first = points.first else { return Coordinate(latitude: 0, longitude: 0) }
        if d <= 0 || points.count == 1 { return first }
        if d >= length { return points[points.count - 1] }
        // Binary search for the segment containing d.
        var lo = 0, hi = cumulative.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if cumulative[mid] <= d { lo = mid } else { hi = mid }
        }
        let seg = cumulative[hi] - cumulative[lo]
        let t = seg > 0 ? (d - cumulative[lo]) / seg : 0
        let a = points[lo], b = points[hi]
        return Coordinate(latitude: a.latitude + (b.latitude - a.latitude) * t,
                          longitude: a.longitude + (b.longitude - a.longitude) * t)
    }

    static func distance(_ a: Coordinate, _ b: Coordinate) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    enum ParseError: LocalizedError {
        case noPoints
        var errorDescription: String? { "No track, route or waypoints found in that GPX file." }
    }

    static func parse(_ data: Data, fallbackName: String) throws -> GPXRoute {
        let delegate = Parser()
        let p = XMLParser(data: data)
        p.delegate = delegate
        guard p.parse() else { throw p.parserError ?? ParseError.noPoints }
        let pts = !delegate.trk.isEmpty ? delegate.trk : (!delegate.rte.isEmpty ? delegate.rte : delegate.wpt)
        guard !pts.isEmpty else { throw ParseError.noPoints }
        return GPXRoute(name: delegate.name ?? fallbackName, points: pts)
    }

    private final class Parser: NSObject, XMLParserDelegate {
        var trk: [Coordinate] = [], rte: [Coordinate] = [], wpt: [Coordinate] = []
        var name: String?
        private var text = ""
        private var depthInPoint = false

        func parser(_ parser: XMLParser, didStartElement el: String, namespaceURI: String?,
                    qualifiedName: String?, attributes a: [String: String] = [:]) {
            text = ""
            let local = el.split(separator: ":").last.map(String.init) ?? el
            guard ["trkpt", "rtept", "wpt"].contains(local),
                  let lat = a["lat"].flatMap(Double.init), let lon = a["lon"].flatMap(Double.init) else { return }
            let c = Coordinate(latitude: lat, longitude: lon)
            guard c.isValid else { return }
            depthInPoint = true
            switch local {
            case "trkpt": trk.append(c)
            case "rtept": rte.append(c)
            default: wpt.append(c)
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement el: String, namespaceURI: String?, qualifiedName: String?) {
            let local = el.split(separator: ":").last.map(String.init) ?? el
            if ["trkpt", "rtept", "wpt"].contains(local) { depthInPoint = false }
            // First <name> outside a point (metadata, trk or rte) names the route.
            if local == "name", !depthInPoint, name == nil {
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { name = t }
            }
        }
    }
}

enum RouteSpeed: String, CaseIterable, Identifiable, Sendable {
    case walk, run, cycle, drive
    var id: String { rawValue }
    var metresPerSecond: Double {
        switch self {
        case .walk: 1.4
        case .run: 3.0
        case .cycle: 5.5
        case .drive: 13.9
        }
    }
    var label: String {
        switch self {
        case .walk: "Walk"
        case .run: "Run"
        case .cycle: "Cycle"
        case .drive: "Drive"
        }
    }
}
