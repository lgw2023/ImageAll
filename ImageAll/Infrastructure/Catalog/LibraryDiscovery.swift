import CoreGraphics
import CoreLocation
import Foundation
import GRDB
import UniformTypeIdentifiers

struct DiscoveryMatch: Identifiable, Sendable, Equatable {
    let id: UUID
    let revision: Int
    let fileName: String?
    let facts: Facts

    // Only this projection crosses the Agent boundary.
    struct Facts: Codable, Sendable, Equatable {
        enum Origin: String, Codable, Sendable {
            case folder, applePhotos, iPhoneArchive
        }
        let origin: Origin
        let capturedAt: String
        let place: String?
        let nearbyCity: String?
        let tags: [String]
        let pending: [String]
        let kind: String
        let format: String
        let seconds: Double?
        let width, height: Int?
        let availability: String
        var canAttemptLocalRead: Bool {
            availability == "available" || (origin == .applePhotos && availability == "localCheckRequired")
        }
    }
}

struct DiscoveryResult: Sendable {
    var matches: [DiscoveryMatch] = []
    var missing: [String: Int] = [:]
    var truncated = false

    var pendingCount: Int { matches.filter { !$0.facts.pending.isEmpty }.count }
}

struct LibraryDiscovery: Sendable {
    let database: CatalogDatabase
    var geography: @Sendable () -> DiscoveryGeography = { .bundled }

    struct TagUsage: Codable, Equatable, Sendable {
        let name: String
        let photo, video: Int
    }

    // The global tag list includes unrelated sources and unused names.
    func tagUsage(source: UUID, period: SemanticFilters) async throws -> [TagUsage] {
        let interval = try period.captureInterval(now: Date(), zone: .current)
        return try await CatalogBlockingExecutor.shared.run {
            try database.pool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT t.name,
                           SUM(asset.media_kind = 'image') AS photos,
                           SUM(asset.media_kind = 'video') AS videos
                    FROM asset JOIN source ON source.id = asset.source_id
                    JOIN asset_tag_decision d ON d.asset_id = asset.id AND d.decision = 'accepted'
                    JOIN tag t ON t.id = d.tag_id AND t.state = 'active'
                    WHERE source.state = 'active' AND asset.source_id = ?
                      AND \(GRDBAssetCatalogQueryRepository.inspectorVisibilitySQL)
                      AND asset.media_created_at_ms >= ? AND asset.media_created_at_ms < ?
                    GROUP BY t.id
                    ORDER BY COUNT(*) DESC, t.normalized_name, t.id
                    """, arguments: [source.uuidString.lowercased(),
                                     Int64(interval.start.timeIntervalSince1970 * 1000),
                                     Int64(interval.end.timeIntervalSince1970 * 1000)])
                    .map { TagUsage(name: $0["name"], photo: $0["photos"], video: $0["videos"]) }
            }
        }
    }

    func currentMatch(_ id: UUID, filters: SemanticFilters, source: UUID) async throws -> DiscoveryMatch? {
        try await CatalogBlockingExecutor.shared.run(priority: .userInitiated) {
            try search(filters, source: source, only: id).matches.first
        }
    }

    func search(_ filters: SemanticFilters, source: UUID, now: Date = Date(),
                zone: TimeZone = .current, only: UUID? = nil) throws -> DiscoveryResult {
        let interval = try filters.captureInterval(now: now, zone: zone)
        let iso = ISO8601DateFormatter()
        iso.timeZone = zone
        let sourceKey = source.uuidString.lowercased()
        let scope = only == nil ? "" : " AND asset.id = ?"
        let required = [filters.tag, filters.scene.map { $0 == "scene.water" ? "水域" : "户外" }].compactMap { $0 }
        let locations = [filters.country, filters.place].compactMap { $0 }
        let map = geography()
        let countryShape = filters.country.flatMap { country in
            Self.countryPolygon(country, bundle: map.bundle)
        }
        let center = filters.latitude.flatMap { lat in filters.longitude.map { CLLocation(latitude: lat, longitude: $0) } }
        let wantedFormat = filters.format?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let fileType = wantedFormat.flatMap { UTType(filenameExtension: $0) }
        return try database.pool.read { db in
            var result = DiscoveryResult()
            var accepted = [String: [String]]()
            var rejected = [String: Set<String>]()
            var pending = [String: Set<String>]()
            var args: [DatabaseValueConvertible] = [sourceKey]
            if let only { args.append(only.uuidString.lowercased()) }
            let decisions = try Row.fetchCursor(db, sql: """
                SELECT d.asset_id, d.decision, t.name FROM asset_tag_decision d
                JOIN asset ON asset.id = d.asset_id
                JOIN tag t ON t.id = d.tag_id AND t.state = 'active'
                WHERE asset.source_id = ? \(scope) ORDER BY t.name
                """, arguments: StatementArguments(args))
            while let row = try decisions.next() {
                let key: String = row["asset_id"]
                let name: String = row["name"]
                if row["decision"] as String == "accepted" {
                    accepted[key, default: []].append(name)
                } else {
                    rejected[key, default: []].insert(Self.normalize(name))
                }
            }
            if !required.isEmpty {
                for kind in MediaKind.allCases {
                    let k = kind.rawValue
                    let pairs = GRDBPersonalizationReviewRepository.pendingPairsSQL(
                        sourceClause: only == nil ? " AND a.source_id = ?" : " AND a.id = ?")
                    let key = only?.uuidString.lowercased() ?? sourceKey
                    let rows = try Row.fetchCursor(db, sql: """
                        \(pairs)
                        SELECT p.asset_id, t.name FROM pending_pairs p JOIN tag t ON t.id = p.tag_id
                        """, arguments: [k, k, key, k, key, k, k, key])
                    while let row = try rows.next() {
                        pending[row["asset_id"], default: []].insert(Self.normalize(row["name"]))
                    }
                }
            }
            args.append(Int64(interval.start.timeIntervalSince1970 * 1000))
            args.append(Int64(interval.end.timeIntervalSince1970 * 1000))
            let rows = try Row.fetchCursor(db, sql: """
                SELECT asset.id, l.source_kind AS location_kind, asset.media_kind, asset.media_type, asset.duration_ms, asset.content_revision,
                       asset.media_created_at_ms, asset.file_name, asset.width, asset.height, asset.availability,
                       l.latitude, l.longitude, p.canonical_name, source.kind AS source_kind,
                       phone.asset_id IS NOT NULL AS phone_copy
                FROM asset JOIN source ON source.id = asset.source_id
                LEFT JOIN phone_library_asset phone ON phone.asset_id = asset.id
                LEFT JOIN asset_location l ON l.asset_id = asset.id
                LEFT JOIN place p ON p.id = l.place_id
                WHERE source.state = 'active' AND asset.source_id = ? \(scope)
                  AND \(GRDBAssetCatalogQueryRepository.inspectorVisibilitySQL)
                  AND (asset.media_created_at_ms IS NULL OR
                       (asset.media_created_at_ms >= ? AND asset.media_created_at_ms < ?))
                ORDER BY asset.media_created_at_ms, asset.id
                """, arguments: StatementArguments(args))
            while let row = try rows.next() {
                try Task.checkCancellation()
                let key: String = row["id"]
                let kind = (row["media_kind"] as String) == "video" ? "video" : "photo"
                guard filters.kind == nil || filters.kind == kind else { continue }
                let file: String? = row["file_name"]
                let type: String = row["media_type"]
                let ext = (file as NSString?)?.pathExtension.lowercased() ?? ""
                let format = ext.isEmpty ? UTType(type)?.preferredFilenameExtension ?? type : ext
                if let wantedFormat, wantedFormat != format, wantedFormat != type,
                   fileType?.identifier != type { continue }
                let seconds = (row["duration_ms"] as Int64?).map { Double($0) / 1000 }
                var unknown = [String]()
                if filters.minSeconds != nil || filters.maxSeconds != nil {
                    guard kind == "video" else { continue }
                    if let seconds {
                        guard seconds >= filters.minSeconds ?? 0, seconds <= filters.maxSeconds ?? .infinity else { continue }
                    } else { unknown.append("时长") }
                }
                let tags = accepted[key] ?? []
                let names = Set(tags.map(Self.normalize))
                let place: String? = row["canonical_name"]
                let denied = rejected[key] ?? []
                guard !locations.contains(where: { denied.contains(Self.normalize($0)) }),
                      !required.contains(where: { denied.contains(Self.normalize($0)) }) else { continue }
                var guesses = [String]()
                for tag in required where !names.contains(Self.normalize(tag)) {
                    if pending[key]?.contains(Self.normalize(tag)) == true { guesses.append(tag) }
                    else { unknown.append("标签") }
                }
                let locationKind: String? = row["location_kind"]
                let gps = locationKind == "embeddedGPS" || locationKind == "photosGPS"
                let lat: Double? = row["latitude"]
                let lon: Double? = row["longitude"]
                func confirmed(_ name: String) -> Bool {
                    names.contains(Self.normalize(name)) || place.map(Self.normalize) == Self.normalize(name)
                }
                var confirmedPlace = place
                if let name = filters.country {
                    if confirmed(name) {
                        confirmedPlace = place ?? name
                    } else if gps, let countryShape, let lat, let lon,
                       countryShape.contains(CGPoint(x: lon, y: lat), using: .evenOdd) {
                        guesses.append("国界估算 · " + name)
                    } else { unknown.append("地点") }
                }
                var nearbyCity: String?
                if let name = filters.place, confirmed(name) {
                    confirmedPlace = place ?? name
                } else if gps, let lat, let lon, (filters.place != nil || unknown.isEmpty),
                          let city = map.nearest(latitude: lat, longitude: lon, rejected: denied) {
                    if let name = filters.place {
                        if city.aliases.contains(DiscoveryGeography.City.key(name)) {
                            nearbyCity = city.name
                            guesses.append("估计在" + city.name + "附近")
                        } else { unknown.append("地点") }
                    } else {
                        nearbyCity = city.name
                    }
                } else if filters.place != nil { unknown.append("地点") }
                if let center, let radius = filters.radiusKm {
                    if let lat: Double = row["latitude"], let lon: Double = row["longitude"] {
                        guard center.distance(from: CLLocation(latitude: lat, longitude: lon)) <= radius * 1000 else { continue }
                    } else { unknown.append("坐标") }
                }
                let ms: Int64? = row["media_created_at_ms"]
                if ms == nil { unknown.append("拍摄时间") }
                if !unknown.isEmpty {
                    for field in Set(unknown) { result.missing[field, default: 0] += 1 }
                    continue
                }
                guard let ms, let id = UUID(uuidString: key) else { continue }
                guard result.matches.count < 1000 else { result.truncated = true; break }
                let origin: DiscoveryMatch.Facts.Origin = row["source_kind"] as String == "photos"
                    ? .applePhotos : (row["phone_copy"] as Bool ? .iPhoneArchive : .folder)
                let catalogState: String = row["availability"]
                let facts = DiscoveryMatch.Facts(
                    origin: origin,
                    capturedAt: iso.string(from: Date(timeIntervalSince1970: Double(ms) / 1000)),
                    place: confirmedPlace, nearbyCity: nearbyCity, tags: tags, pending: guesses, kind: kind, format: format,
                    seconds: seconds, width: row["width"], height: row["height"],
                    availability: origin == .applePhotos && catalogState == "available" ? "localCheckRequired" : catalogState)
                result.matches.append(DiscoveryMatch(id: id, revision: row["content_revision"], fileName: file, facts: facts))
            }
            return result
        }
    }

    // Read the bundled map as data only. Its generalized coastline is never treated as a confirmed location.
    static func countryPolygon(_ country: String, bundle: Bundle) -> CGPath? {
        guard let url = bundle.url(forResource: "natural-earth-countries", withExtension: "js", subdirectory: "WorldMap"),
              let bytes = try? Data(contentsOf: url), let start = bytes.firstIndex(of: 123),
              let end = bytes.lastIndex(of: 125), start < end,
              let map = try? JSONSerialization.jsonObject(with: bytes[start...end]) as? [String: Any],
              let features = map["features"] as? [[String: Any]] else { return nil }
        for feature in features {
            guard let properties = feature["properties"] as? [String: Any],
                  ["NAME_ZH", "NAME_EN", "ADMIN", "ISO_A2"].contains(where: {
                      guard let value = properties[$0] as? String, value != "-99" else { return false }
                      return normalize(value) == normalize(country)
                  }), let geometry = feature["geometry"] as? [String: Any] else { continue }
            let polygons: [[[[Double]]]]
            if let polygon = geometry["coordinates"] as? [[[Double]]] { polygons = [polygon] }
            else if let multi = geometry["coordinates"] as? [[[[Double]]]] { polygons = multi }
            else { return nil }
            let path = CGMutablePath()
            for ring in polygons.joined() {
                let points = ring.compactMap { pair in
                    pair.count == 2 ? CGPoint(x: pair[0], y: pair[1]) : nil
                }
                guard points.count >= 3 else { return nil }
                path.addLines(between: points)
                path.closeSubpath()
            }
            return path.copy()
        }
        return nil
    }

    private static func normalize(_ name: String) -> String {
        (try? TagNameNormalizer.validateAndNormalize(name).get().normalizedName) ?? ""
    }
}
