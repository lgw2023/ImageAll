import CoreLocation
import Foundation

/// The coordinates in this index are public town centers. Never expose a capture
/// location, distance, or map query to a model or to the Agent.
struct DiscoveryGeography: Sendable {
    static let bundled = DiscoveryGeography(bundle: .main)
    let bundle: Bundle
    private var bands: [Int: [City]] = [:]

    struct City: Sendable {
        let name: String
        let aliases: Set<String>
        let latitude: Double
        let longitude: Double

        static func key(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = trimmed.count > 2 && trimmed.hasSuffix("市") ? String(trimmed.dropLast()) : trimmed
            return name.lowercased()
        }
    }

    init(bundle: Bundle) {
        self.bundle = bundle
        guard let url = bundle.url(forResource: "cities", withExtension: "tsv", subdirectory: "Discovery"),
              let data = try? String(contentsOf: url, encoding: .utf8) else { return }
        for line in data.split(separator: "\n") {
            let fields = line.split(separator: "\t")
            guard fields.count >= 4, let lat = Double(fields[0]), let lon = Double(fields[1]),
                  (-90...90).contains(lat), (-180...180).contains(lon) else { continue }
            let aliases = Set(fields.dropFirst(3).map { City.key(String($0)) })
            let city = City(name: "\(fields[3])（\(fields[2])）", aliases: aliases, latitude: lat, longitude: lon)
            bands[Int(floor(lat * 4)), default: []].append(city)
        }
    }

    func nearest(latitude: Double, longitude: Double, rejected: Set<String>) -> City? {
        // 20 km spans less than one quarter degree of latitude. Ignore distant
        // longitudes conservatively, then let Core Location measure the distance.
        let band = Int(floor(latitude * 4))
        let scale = cos(min(90, abs(latitude) + 0.25) * .pi / 180)
        let origin = CLLocation(latitude: latitude, longitude: longitude)
        var best: City?
        var limit = 20_000.0
        for index in (band - 1)...(band + 1) {
            for city in bands[index] ?? [] {
                let delta = abs(city.longitude - longitude)
                guard min(delta, 360 - delta) * scale < 0.25 else { continue }
                let distance = origin.distance(from: CLLocation(latitude: city.latitude, longitude: city.longitude))
                if distance <= limit {
                    limit = distance
                    best = city
                }
            }
        }
        guard let best, !rejected.contains(where: { best.aliases.contains(City.key($0)) }) else { return nil }
        return best
    }
}
