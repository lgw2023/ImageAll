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
    let suggestions: [Suggestion]

    // Keep actionable identities local. Location estimates have no backing tag decision.
    struct Suggestion: Identifiable, Equatable, Sendable {
        let id: UUID
        let sourceID: UUID
        let name: String
        let isPersonal: Bool
        let label: String
    }

    // Only this projection crosses the Agent boundary.
    struct Facts: Codable, Sendable, Equatable {
        enum Origin: String, Codable, Sendable {
            case folder, applePhotos, iPhoneArchive
        }
        let origin: Origin
        let capturedAt: String
        let place: String?
        let nearbyCity: String?
        let tags, scenes: [String]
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

    func review(_ suggestion: DiscoveryMatch.Suggestion, on item: DiscoveryMatch,
                decision: PersistableTagDecision, now: Int64) async throws -> TagMutationPriorStateSnapshot {
        guard item.suggestions.contains(suggestion) else { throw CatalogQueryError.tagUndoConflict }
        return try await CatalogBlockingExecutor.shared.run(priority: .userInitiated) {
            try GRDBTagCatalogRepository(database: database).decidePending(
                tagID: suggestion.id, assetID: item.id, revision: item.revision, decision: decision, now: now,
                expected: (suggestion.sourceID, suggestion.name))
        }
    }

    // Observe commits from both the Mac and paired clients. Never search on GRDB's writer.
    func tagCommits() async throws -> (AsyncThrowingStream<Void, Error>, AnyDatabaseCancellable) {
        try await CatalogBlockingExecutor.shared.run {
            let (stream, events) = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let region = DatabaseRegionObservation(tracking: Table("asset_tag_decision"), Table("tag"))
            let observer = region.start(in: database.pool) { error in
                events.finish(throwing: error)
            } onChange: { _ in events.yield(()) }
            // Close the gap if the first search raced observer registration.
            events.yield(())
            return (stream, observer)
        }
    }

    enum TagKey: Hashable, Sendable {
        case personal(String)
        case scene(String)

        static func read(_ row: Row) -> Self? {
            guard let ontology: String = row["ontology_id"] else { return .personal(row["name"]) }
            let concept: String = row["concept_id"]
            return DiscoveryScene.all.first { $0.ontology == ontology && $0.concept == concept }
                .map { .scene($0.id) }
        }

        var personalName: String? {
            if case .personal(let name) = self { return name }
            return nil
        }

        var sceneCode: String? {
            if case .scene(let code) = self { return code }
            return nil
        }

        var normalized: Self {
            if case .personal(let name) = self { return .personal(LibraryDiscovery.normalize(name)) }
            return self
        }

        var label: String {
            switch self {
            case .personal(let name): name
            case .scene(let id): DiscoveryScene.lookup(id)?.title ?? id
            }
        }
    }

    struct TagUsage: Codable, Equatable, Sendable, Identifiable {
        let name: String
        let photo, video: Int
        var scene: String? = nil
        var id: TagKey { scene.map(TagKey.scene) ?? .personal(name) }
    }

    // The global tag list includes unrelated sources and unused names.
    func tagUsage(source: UUID, period: SemanticFilters) async throws -> [TagUsage] {
        let interval = try period.captureInterval(now: Date(), zone: .current)
        return try await CatalogBlockingExecutor.shared.run {
            try database.pool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT t.name, b.ontology_id, b.concept_id,
                           SUM(asset.media_kind = 'image') AS photos,
                           SUM(asset.media_kind = 'video') AS videos
                    FROM asset JOIN source ON source.id = asset.source_id
                    JOIN asset_tag_decision d ON d.asset_id = asset.id AND d.decision = 'accepted'
                    JOIN tag t ON t.id = d.tag_id AND t.state = 'active'
                    LEFT JOIN standard_tag_binding b ON b.tag_id = t.id
                    WHERE source.state = 'active' AND asset.source_id = ?
                      AND \(GRDBAssetCatalogQueryRepository.inspectorVisibilitySQL)
                      AND asset.media_created_at_ms >= ? AND asset.media_created_at_ms < ?
                    GROUP BY t.id
                    ORDER BY COUNT(*) DESC, t.normalized_name, t.id
                    """, arguments: [source.uuidString.lowercased(),
                                     Int64(interval.start.timeIntervalSince1970 * 1000),
                                     Int64(interval.end.timeIntervalSince1970 * 1000)])
                    .compactMap { row in
                        guard let key = TagKey.read(row) else { return nil }
                        return TagUsage(name: row["name"], photo: row["photos"], video: row["videos"],
                                        scene: key.sceneCode)
                    }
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
        let required = [filters.tag.map(TagKey.personal), filters.scene.map(TagKey.scene)].compactMap { $0 }
        let reviewKeys = Set(required.map(\.normalized))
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
            var accepted = [String: [TagKey]]()
            var rejected = [String: Set<TagKey>]()
            var pending = [String: [TagKey: DiscoveryMatch.Suggestion]]()
            var args: [DatabaseValueConvertible] = [sourceKey]
            if let only { args.append(only.uuidString.lowercased()) }
            let decisions = try Row.fetchCursor(db, sql: """
                SELECT d.asset_id, d.decision, t.name, b.ontology_id, b.concept_id FROM asset_tag_decision d
                JOIN asset ON asset.id = d.asset_id
                JOIN tag t ON t.id = d.tag_id AND t.state = 'active'
                LEFT JOIN standard_tag_binding b ON b.tag_id = t.id
                WHERE asset.source_id = ? \(scope) ORDER BY t.name
                """, arguments: StatementArguments(args))
            while let row = try decisions.next() {
                let key: String = row["asset_id"]
                guard let tag = TagKey.read(row) else { continue }
                if row["decision"] as String == "accepted" {
                    accepted[key, default: []].append(tag)
                } else {
                    rejected[key, default: []].insert(tag.normalized)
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
                        SELECT p.asset_id, p.tag_id, t.name, b.ontology_id, b.concept_id
                        FROM pending_pairs p JOIN tag t ON t.id = p.tag_id
                        LEFT JOIN standard_tag_binding b ON b.tag_id = t.id
                        """, arguments: [k, k, key, k, key, k, k, key])
                    while let row = try rows.next() {
                        guard let tag = TagKey.read(row), reviewKeys.contains(tag.normalized),
                              let id = UUID(uuidString: row["tag_id"]) else { continue }
                        let label = tag.personalName.map { "个人标签 · " + $0 } ?? tag.label
                        pending[row["asset_id"], default: [:]][tag.normalized] = .init(
                            id: id, sourceID: source, name: row["name"], isPersonal: tag.personalName != nil, label: label)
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
                let names = Set(tags.map(\.normalized))
                let place: String? = row["canonical_name"]
                let denied = rejected[key] ?? []
                guard !locations.contains(where: { denied.contains(.personal(Self.normalize($0))) }),
                      !required.contains(where: { denied.contains($0.normalized) }) else { continue }
                var guesses = [String]()
                var suggestions = [DiscoveryMatch.Suggestion]()
                for tag in required where !names.contains(tag.normalized) {
                    if let suggestion = pending[key]?[tag.normalized] {
                        guesses.append(tag.label)
                        suggestions.append(suggestion)
                    } else if case .scene = tag { unknown.append("场景") }
                    else { unknown.append("标签") }
                }
                let locationKind: String? = row["location_kind"]
                let gps = locationKind == "embeddedGPS" || locationKind == "photosGPS"
                let lat: Double? = row["latitude"]
                let lon: Double? = row["longitude"]
                func confirmed(_ name: String) -> Bool {
                    names.contains(.personal(Self.normalize(name))) || place.map(Self.normalize) == Self.normalize(name)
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
                          let city = map.nearest(latitude: lat, longitude: lon, rejected: Set(denied.compactMap(\.personalName))) {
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
                    place: confirmedPlace, nearbyCity: nearbyCity, tags: tags.compactMap(\.personalName),
                    scenes: tags.compactMap(\.sceneCode).sorted(), pending: guesses, kind: kind, format: format,
                    seconds: seconds, width: row["width"], height: row["height"],
                    availability: origin == .applePhotos && catalogState == "available" ? "localCheckRequired" : catalogState)
                result.matches.append(DiscoveryMatch(id: id, revision: row["content_revision"], fileName: file,
                                                     facts: facts, suggestions: suggestions))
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
