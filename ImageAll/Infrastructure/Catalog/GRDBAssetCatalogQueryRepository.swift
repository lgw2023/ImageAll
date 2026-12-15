import Foundation
import GRDB

struct GRDBAssetCatalogQueryRepository: AssetCatalogQueryPort, Sendable {
    let database: CatalogDatabase
    private struct EmptySearch: Sendable {
        let text: String
        let mediaKinds: [MediaKind]
        let sort: AssetPageSort
    }

    private let emptySearch = CatalogReadSnapshotCache<EmptySearch?>()
    private let galleryOverviewCache = CatalogReadSnapshotCache<GalleryOverviewSnapshot>()

    /// Only the current PhotoKit video revision may accept observations from its
    /// already-authorized playback resource. This does not modify media identity.
    func recordPhotoKitVideoTechnicalMetadata(
        assetID: UUID, expectedRevision: Int, metadata: VideoTechnicalMetadata, timestampMs: Int64
    ) throws -> Bool {
        guard let json = metadata.encodedJSON, json.utf8.count <= 4096,
              metadata.codec != nil || metadata.nominalFrameRate != nil
                || metadata.estimatedDataRate != nil || metadata.audioTrackCount != nil else { return false }
        return try database.pool.write { db in
            try db.execute(sql: """
                UPDATE asset SET video_technical_metadata_json = ?, record_updated_at_ms = MAX(record_updated_at_ms, ?)
                WHERE id = ? AND content_revision = ? AND media_kind = 'video'
                  AND locator_kind = 'photos' AND locator_state = 'current' AND availability = 'available'
                  AND source_id IN (SELECT id FROM source WHERE kind = 'photos' AND state = 'active')
                """, arguments: [json, timestampMs, assetID.uuidString.lowercased(), expectedRevision])
            return db.changesCount == 1
        }
    }

    func fetchSourceFolders(sourceID: UUID) throws -> [LibrarySourceFolder] {
        try CatalogQueryErrorMapping.perform {
            try database.pool.read { db in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT source_id, relative_path, parent_relative_path, name
                    FROM source_folder
                    WHERE source_id = ?
                    ORDER BY relative_path COLLATE NOCASE, relative_path
                    """,
                    arguments: [CatalogQuerySQLHelpers.lowercaseUUID(sourceID)]
                )
                return try rows.map(Self.decodeSourceFolder)
            }
        }
    }

    func fetchSourceFolderPage(
        sourceID: UUID,
        parentRelativePath: String?,
        offset: Int,
        limit: Int
    ) throws -> LibrarySourceFolderPage {
        guard (CatalogQuerySQLHelpers.minPageLimit ... CatalogQuerySQLHelpers.maxPageLimit).contains(limit),
              offset >= 0
        else {
            throw CatalogQueryError.invalidPageLimit
        }
        if let parentRelativePath,
           case .failure = RelativePathRules.validate(parentRelativePath)
        {
            throw CatalogQueryError.invalidFolderScope
        }

        return try CatalogQueryErrorMapping.perform {
            try database.pool.read { db in
                let parentPredicate: String
                var baseArguments = StatementArguments()
                baseArguments += [CatalogQuerySQLHelpers.lowercaseUUID(sourceID)]
                if let parentRelativePath {
                    parentPredicate = "parent_relative_path = ?"
                    baseArguments += [parentRelativePath]
                } else {
                    parentPredicate = "parent_relative_path IS NULL"
                }

                let totalCount = try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*)
                    FROM source_folder
                    WHERE source_id = ? AND \(parentPredicate)
                    """,
                    arguments: baseArguments
                ) ?? 0

                var pageArguments = baseArguments
                pageArguments += [limit, offset]
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT source_id, relative_path, parent_relative_path, name
                    FROM source_folder
                    WHERE source_id = ? AND \(parentPredicate)
                    ORDER BY source_ordinal, name COLLATE NOCASE, name, relative_path
                    LIMIT ? OFFSET ?
                    """,
                    arguments: pageArguments
                )
                let folders = try rows.map(Self.decodeSourceFolder)
                let consumedCount = offset + folders.count
                return LibrarySourceFolderPage(
                    folders: folders,
                    totalCount: totalCount,
                    nextOffset: consumedCount < totalCount ? consumedCount : nil
                )
            }
        }
    }

    func sourceFolderExists(_ scope: AssetFolderScope) throws -> Bool {
        guard case .success = RelativePathRules.validate(scope.relativePath) else {
            throw CatalogQueryError.invalidFolderScope
        }
        return try CatalogQueryErrorMapping.perform {
            try database.pool.read { db in
                try Bool.fetchOne(
                    db,
                    sql: """
                    SELECT EXISTS(
                        SELECT 1
                        FROM source_folder
                        WHERE source_id = ? AND relative_path = ?
                    )
                    """,
                    arguments: [
                        CatalogQuerySQLHelpers.lowercaseUUID(scope.sourceID),
                        scope.relativePath,
                    ]
                ) ?? false
            }
        }
    }

    func searchSourceFolders(
        sourceID: UUID,
        text: String,
        limit: Int
    ) throws -> LibrarySourceFolderPage {
        guard (CatalogQuerySQLHelpers.minPageLimit ... CatalogQuerySQLHelpers.maxPageLimit).contains(limit) else {
            throw CatalogQueryError.invalidPageLimit
        }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return LibrarySourceFolderPage(folders: [], totalCount: 0, nextOffset: nil)
        }

        return try CatalogQueryErrorMapping.perform {
            try database.pool.read { db in
                let sourceArgument = CatalogQuerySQLHelpers.lowercaseUUID(sourceID)
                let predicate = """
                source_id = ? AND (
                    instr(lower(name), lower(?)) > 0
                    OR instr(lower(relative_path), lower(?)) > 0
                )
                """
                let arguments: StatementArguments = [sourceArgument, query, query]
                let totalCount = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM source_folder WHERE \(predicate)",
                    arguments: arguments
                ) ?? 0
                var pageArguments = arguments
                pageArguments += [limit]
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT source_id, relative_path, parent_relative_path, name
                    FROM source_folder
                    WHERE \(predicate)
                    ORDER BY relative_path COLLATE NOCASE, relative_path
                    LIMIT ?
                    """,
                    arguments: pageArguments
                )
                return LibrarySourceFolderPage(
                    folders: try rows.map(Self.decodeSourceFolder),
                    totalCount: totalCount,
                    nextOffset: nil
                )
            }
        }
    }

    private static func decodeSourceFolder(_ row: Row) throws -> LibrarySourceFolder {
        guard let rawSourceID: String = row["source_id"],
              let sourceID = UUID(uuidString: rawSourceID),
              let relativePath: String = row["relative_path"],
              let name: String = row["name"],
              case .success = RelativePathRules.validate(relativePath)
        else {
            throw CatalogQueryError.persistenceFailure
        }
        return LibrarySourceFolder(
            sourceID: sourceID,
            relativePath: relativePath,
            parentRelativePath: row["parent_relative_path"],
            name: name
        )
    }

    func fetchAssetPage(_ request: AssetPageRequest) throws -> AssetPageResult {
        guard (CatalogQuerySQLHelpers.minPageLimit ... CatalogQuerySQLHelpers.maxPageLimit).contains(request.limit) else {
            throw CatalogQueryError.invalidPageLimit
        }
        if let cursor = request.cursor, cursor.sort != request.sort {
            throw CatalogQueryError.cursorSortMismatch
        }

        return try CatalogQueryErrorMapping.perform {
            try database.pool.read { db in
                let filter = request.filter
                guard request.cursor == nil, let text = literalSearchText(filter),
                      !text.utf8.contains(where: { $0 == 37 || $0 == 95 || $0 == 92 }),
                      let version = try CatalogReadSnapshotCache<EmptySearch?>.readVersion(on: db)
                else { return try fetchAssetPage(request, in: db) }

                // Escaped LIKE patterns need not remain prefixes across combining marks.
                // Only a complete empty first page can prove a longer literal is empty.
                let previous = try emptySearch.fetch(from: db, version: version, matching: { _ in true }) { _ in nil }
                if let previous, previous.sort == request.sort, previous.mediaKinds == filter.mediaKinds,
                   text.utf8.starts(with: previous.text.utf8) {
                    return AssetPageResult(items: [], nextCursor: nil)
                }
                let page = try fetchAssetPage(request, in: db)
                if page.items.isEmpty, page.nextCursor == nil {
                    _ = try emptySearch.fetch(from: db, version: version, matching: { _ in false }) { _ in
                        EmptySearch(text: text, mediaKinds: filter.mediaKinds, sort: request.sort)
                    }
                }
                return page
            }
        }
    }

    /// Rebuilds the visible native window in bounded batches of whole UI pages.
    func fetchNativeAssetWindow(
        filter: AssetPageFilter,
        sort: AssetPageSort,
        minimumItemCount: Int
    ) throws -> AssetPageResult {
        let minimumItemCount = max(minimumItemCount, 1)
        let pageSize = Self.nativePageSize
        let pagesPerBatch: Int
        switch sort {
        case .fileSizeLargest, .fileSizeSmallest, .durationLongest, .durationShortest:
            // The numeric plans materialize a working set and probe size bounds.
            pagesPerBatch = 1
        default:
            pagesPerBatch = 4
        }
        return try CatalogQueryErrorMapping.perform {
            var items: [AssetGridItemProjection] = []
            var cursor: AssetPageCursor?
            repeat {
                let remainingPages = (minimumItemCount - items.count - 1) / pageSize + 1
                let request = AssetPageRequest(
                    filter: filter, sort: sort, cursor: cursor,
                    limit: min(remainingPages, pagesPerBatch) * pageSize
                )
                // Bound the lifetime of both the SQLite snapshot and the row
                // decoding temporaries before requesting the next batch.
                let page = try database.pool.read { db in
                    try autoreleasepool { try fetchAssetPage(request, in: db) }
                }
                if items.isEmpty {
                    items = page.items
                } else {
                    items.append(contentsOf: page.items)
                }
                cursor = page.nextCursor
            } while cursor != nil && items.count < minimumItemCount
            return AssetPageResult(items: items, nextCursor: cursor)
        }
    }

    static let nativePageSize = 100

    private func fetchAssetPage(_ request: AssetPageRequest, in db: Database) throws -> AssetPageResult {
        var filterArguments = StatementArguments()
        let favoriteCandidates = try boundedFavoriteCandidates(in: db, filter: request.filter)
        var canUseOrderedIndex = request.filter.folderScope == nil && favoriteCandidates == nil
        let ordering = indexedAssetOrdering(for: request.sort)
        var shortSearchOverflow = false
        let whereClause = try buildWhereClause(
            db: db, filter: request.filter, arguments: &filterArguments,
            canUseOrderedIndex: &canUseOrderedIndex,
            probeShortSearch: request.cursor == nil && ordering != nil,
            favoriteCandidates: favoriteCandidates,
            onShortSearchOverflow: { shortSearchOverflow = true }
        )
        if let ordering, shortSearchOverflow || (request.cursor != nil && literalSearchText(request.filter) != nil),
           let page = try orderedSearchPage(
               db, request: request, ordering: ordering, whereClause: whereClause, arguments: filterArguments
           ) {
            return page
        }
        let canSeekLiteralPage = request.cursor != nil && request.filter.mediaKinds.isEmpty
            && literalSearchText(request.filter) != nil
        let orderedIndex = canUseOrderedIndex || canSeekLiteralPage ? ordering : nil
        // A media-kind or source index may still scan the entire scope even
        // with the small rowid list. NOT INDEXED leaves the rowid lookup available.
        let assetTable = favoriteCandidates == nil ? "asset" : "asset NOT INDEXED"
        let fromClause = orderedIndex.map { "FROM asset INDEXED BY \($0.index)" } ?? "FROM \(assetTable)"
        if let page = try fetchNumericPage(
            db: db, request: request, whereClause: whereClause, arguments: filterArguments,
            assetTable: assetTable
        ) {
            return page
        }
        let select = """
        SELECT \(assetPageColumns(numericValue: numericSortValueSQL(for: request.sort)))
        \(fromClause)
        INNER JOIN source ON source.id = asset.source_id
        WHERE asset.locator_state = 'current'
            AND \(whereClause)
        """
        var items: [AssetGridItemProjection] = []
        var nextCursor: AssetPageCursor?

        func appendRows(extraPredicate: String, order: String, arguments: StatementArguments) throws {
            let rows = try Row.fetchCursor(
                db,
                sql: """
                \(select)
                \(extraPredicate)
                ORDER BY \(order)
                LIMIT ?
                """,
                arguments: arguments + [request.limit - items.count]
            )
            // Decode each row while the cursor owns it. A larger refresh page
            // keeps only the projection and the cursor for its last item.
            while let row = try rows.next() {
                let item = makePageItem(from: row)
                items.append(item)
                if items.count == request.limit {
                    nextCursor = makeCursor(from: row, sort: request.sort, assetID: item.assetID)
                }
            }
        }

        if let cursor = request.cursor,
           let orderedIndex,
           let ranges = indexedCursorRanges(cursor, ordering: orderedIndex)
        {
            for range in ranges {
                guard items.count < request.limit else { break }
                try appendRows(
                    extraPredicate: "AND \(range.predicate)", order: range.order,
                    arguments: filterArguments + range.arguments
                )
            }
        } else {
            var arguments = filterArguments
            let predicate = try request.cursor.map {
                try "AND " + buildCursorClause(cursor: $0, arguments: &arguments)
            } ?? ""
            try appendRows(extraPredicate: predicate, order: orderClause(for: request.sort), arguments: arguments)
        }
        return AssetPageResult(items: items, nextCursor: nextCursor)
    }

    func fetchAssetIDs(matching filter: AssetPageFilter) throws -> [UUID] {
        try CatalogQueryErrorMapping.perform {
            try database.pool.read { db in
                var arguments = StatementArguments()
                let favoriteCandidates = try boundedFavoriteCandidates(in: db, filter: filter)
                var canUseOrderedIndex = filter.folderScope == nil && favoriteCandidates == nil
                let whereClause = try buildWhereClause(
                    db: db, filter: filter, arguments: &arguments,
                    canUseOrderedIndex: &canUseOrderedIndex, probeShortSearch: true,
                    favoriteCandidates: favoriteCandidates
                )
                let assetTable = favoriteCandidates == nil ? "asset" : "asset NOT INDEXED"
                let keys = try String.fetchCursor(db, sql: """
                    SELECT asset.id
                    FROM \(assetTable)
                    JOIN source ON source.id = asset.source_id
                    WHERE asset.locator_state = 'current' AND \(whereClause)
                    """, arguments: arguments)
                var assetIDs: [UUID] = []
                while let key = try keys.next() {
                    guard let assetID = UUID(uuidString: key) else { throw CatalogQueryError.persistenceFailure }
                    assetIDs.append(assetID)
                }
                return assetIDs
            }
        }
    }

    private func literalSearchText(_ filter: AssetPageFilter) -> String? {
        guard let text = CatalogQuerySQLHelpers.normalizedSearchText(filter.searchText),
              filter == AssetPageFilter(mediaKinds: filter.mediaKinds, searchText: filter.searchText),
              text.unicodeScalars.count < 3, !text.utf8.contains(0) else { return nil }
        return text
    }

    /// Read a bounded prefix in index order. If it is too sparse, let the original
    /// query finish the page in this same snapshot, without advancing its cursor.
    private func orderedSearchPage(
        _ db: Database, request: AssetPageRequest, ordering: IndexedAssetOrdering,
        whereClause: String, arguments: StatementArguments
    ) throws -> AssetPageResult? {
        let ranges: [AssetCursorRange]
        if let cursor = request.cursor {
            guard let remaining = indexedCursorRanges(cursor, ordering: ordering) else { return nil }
            ranges = remaining
        } else {
            ranges = [.init(predicate: "1", order: ordering.fullOrder, arguments: [])]
        }
        let cap = min(request.limit * 4, CatalogQuerySQLHelpers.sqliteBindChunkSize)
        var ids: [Int64] = []
        for range in ranges {
            let remaining = cap - ids.count
            guard remaining > 0 else { break }
            ids += try Int64.fetchAll(db, sql: """
                SELECT asset.rowid FROM asset INDEXED BY \(ordering.index)
                WHERE asset.locator_state = 'current' AND \(range.predicate)
                ORDER BY \(range.order) LIMIT ?
                """, arguments: range.arguments + [remaining])
        }
        guard !ids.isEmpty else { return AssetPageResult(items: [], nextCursor: nil) }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let rows = try Row.fetchCursor(db, sql: """
            SELECT \(assetPageColumns(numericValue: "NULL"))
            FROM asset NOT INDEXED
            CROSS JOIN source ON source.id = asset.source_id
            WHERE asset.rowid IN (\(placeholders)) AND \(whereClause)
            ORDER BY \(ordering.fullOrder) LIMIT ?
            """, arguments: StatementArguments(ids) + arguments + [request.limit])
        var items: [AssetGridItemProjection] = []
        while let row = try rows.next() {
            let item = makePageItem(from: row)
            items.append(item)
            if items.count == request.limit {
                let cursor = makeCursor(from: row, sort: request.sort, assetID: item.assetID)
                return AssetPageResult(items: items, nextCursor: cursor)
            }
        }
        return ids.count < cap ? AssetPageResult(items: items, nextCursor: nil) : nil
    }

    func fetchGalleryOverview() throws -> GalleryOverviewSnapshot {
        try CatalogQueryErrorMapping.perform {
            try galleryOverviewCache.fetch(from: database.pool, checking: database.galleryOverviewWriterVersion) { db in
                try makeGalleryOverview(rows: Row.fetchAll(db, sql: Self.galleryOverviewSQL))
            }
        }
    }

    private func makeGalleryOverview(rows: [Row]) throws -> GalleryOverviewSnapshot {
        var totalByKind: [MediaKind: Int] = [:]
        var exactByKind: [MediaKind: (fingerprints: Int, redundant: Int)] = [:]
        var sources: [GalleryOverviewSourceSummary] = []
        var positiveTags: [GalleryOverviewTagSummary] = []
        var years: [GalleryOverviewYearSummary] = []
        var availability: [GalleryOverviewAvailabilitySummary] = []
        var favorites: [GalleryOverviewFavoriteSummary] = []
        var undatedCount = 0
        var positiveLabeledAssetCount = 0
        var acceptedDecisionCount = 0

        for row in rows {
            guard let section: String = row["section"] else {
                throw CatalogQueryError.persistenceFailure
            }
            switch section {
            case "media":
                guard let raw: String = row["key1"],
                      let mediaKind = MediaKind(rawValue: raw)
                else { throw CatalogQueryError.persistenceFailure }
                totalByKind[mediaKind] = row.intValue(named: "value1")
            case "exact":
                guard let raw: String = row["key1"],
                      let mediaKind = MediaKind(rawValue: raw)
                else { throw CatalogQueryError.persistenceFailure }
                exactByKind[mediaKind] = (
                    row.intValue(named: "value1"),
                    row.intValue(named: "value2")
                )
            case "source":
                guard let rawID: String = row["key1"],
                      let sourceID = UUID(uuidString: rawID),
                      let displayName: String = row["text1"],
                      let kindRaw: String = row["text2"],
                      let kind = SourceKind(rawValue: kindRaw),
                      let stateRaw: String = row["text3"],
                      let state = SourceState(rawValue: stateRaw)
                else { throw CatalogQueryError.persistenceFailure }
                sources.append(
                    GalleryOverviewSourceSummary(
                        sourceID: sourceID,
                        displayName: displayName,
                        kind: kind,
                        state: state,
                        imageCount: row.intValue(named: "value1"),
                        videoCount: row.intValue(named: "value2")
                    )
                )
            case "tag":
                guard let rawID: String = row["key1"],
                      let tagID = UUID(uuidString: rawID),
                      let displayName: String = row["text1"]
                else { throw CatalogQueryError.persistenceFailure }
                positiveTags.append(
                    GalleryOverviewTagSummary(
                        tagID: tagID,
                        displayName: displayName,
                        imageCount: row.intValue(named: "value1"),
                        videoCount: row.intValue(named: "value2")
                    )
                )
            case "positive":
                positiveLabeledAssetCount = row.intValue(named: "value1")
                acceptedDecisionCount = row.intValue(named: "value2")
            case "year":
                years.append(
                    GalleryOverviewYearSummary(
                        year: row.intValue(named: "value1"),
                        imageCount: row.intValue(named: "value2"),
                        videoCount: row.intValue(named: "value3")
                    )
                )
            case "undated":
                undatedCount = row.intValue(named: "value1")
            case "availability":
                guard let raw: String = row["key1"],
                      let value = AssetAvailability(rawValue: raw)
                else { throw CatalogQueryError.persistenceFailure }
                availability.append(
                    GalleryOverviewAvailabilitySummary(
                        availability: value,
                        imageCount: row.intValue(named: "value1"),
                        videoCount: row.intValue(named: "value2")
                    )
                )
            case "favorite":
                guard let raw: String = row["key1"],
                      let mediaKind = MediaKind(rawValue: raw)
                else { throw CatalogQueryError.persistenceFailure }
                favorites.append(
                    GalleryOverviewFavoriteSummary(
                        mediaKind: mediaKind,
                        count: row.intValue(named: "value1")
                    )
                )
            default:
                throw CatalogQueryError.persistenceFailure
            }
        }

        let media = MediaKind.allCases.map { mediaKind in
            let totalCount = totalByKind[mediaKind, default: 0]
            let exact = exactByKind[mediaKind] ?? (0, 0)
            return GalleryOverviewMediaSummary(
                mediaKind: mediaKind,
                totalCount: totalCount,
                exactUniqueCount: max(0, totalCount - exact.redundant),
                exactRedundantCount: exact.redundant,
                exactFingerprintCount: exact.fingerprints
            )
        }
        return GalleryOverviewSnapshot(
            media: media,
            sources: sources,
            positiveTags: positiveTags,
            years: years,
            availability: availability,
            undatedCount: undatedCount,
            positiveLabeledAssetCount: positiveLabeledAssetCount,
            acceptedDecisionCount: acceptedDecisionCount,
            favorites: favorites
        )
    }

    // The selected asset usually has decisions for only a small fraction of tags.
    // Read both sets in the detail transaction without joining every tag to a decision.
    private func inspectorTags(_ db: Database, assetID: UUID) throws -> [InspectorTagState] {
        let rows = try Row.fetchCursor(db, sql: """
            SELECT tag_id, decision FROM asset_tag_decision WHERE asset_id = ?
            """, arguments: [CatalogQuerySQLHelpers.lowercaseUUID(assetID)])
        var decisions: [String: TagDecisionQueryState] = [:]
        while let row = try rows.next() {
            let id: String = row[0]
            switch row[1] as String {
            case "accepted": decisions[id] = .accepted
            case "rejected": decisions[id] = .rejected
            default: break
            }
        }
        let catalog = try Row.fetchCursor(db, sql: """
            SELECT id, name, state FROM tag ORDER BY normalized_name COLLATE BINARY, id
            """)
        var tags: [InspectorTagState] = []
        while let row = try catalog.next() {
            let id: String = row[0]
            guard let tagID = UUID(uuidString: id) else { throw CatalogQueryError.persistenceFailure }
            tags.append(InspectorTagState(
                tagID: tagID, displayName: row[1], tagState: TagState(rawValue: row[2]) ?? .active,
                decision: decisions[id] ?? .unknown
            ))
        }
        return tags
    }

    private static let inspectorVisibilitySQL = """
        asset.locator_state = 'current'
        AND \(Self.missingPhotosBrowseExclusionSQL)
        AND \(Self.nonBrowseableRecycleEntryExclusionSQL)
        """

    func fetchSlimmingMemberSourceNames(assetIDs: [UUID]) throws -> [UUID: String] {
        guard !assetIDs.isEmpty else { return [:] }
        return try CatalogQueryErrorMapping.perform {
            try database.pool.read { db in
                var names: [UUID: String] = [:]
                let batchSize = min(CatalogQuerySQLHelpers.sqliteBindChunkSize, db.maximumStatementArgumentCount)
                for start in stride(from: 0, to: assetIDs.count, by: batchSize) {
                    let ids = assetIDs[start..<min(start + batchSize, assetIDs.count)]
                    let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                    let rows = try Row.fetchCursor(db, sql: """
                        SELECT asset.id, source.display_name
                        FROM asset JOIN source ON source.id = asset.source_id
                        WHERE asset.id IN (\(placeholders)) AND \(Self.inspectorVisibilitySQL)
                        """, arguments: StatementArguments(ids.map(CatalogQuerySQLHelpers.lowercaseUUID)))
                    while let row = try rows.next() {
                        if let id = UUID(uuidString: row[0]) { names[id] = row[1] }
                    }
                }
                return names
            }
        }
    }

    func fetchInspectorDetail(assetID: UUID) throws -> AssetInspectorDetail {
        try CatalogQueryErrorMapping.perform {
            try database.pool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT
                    asset.id AS asset_id,
                    asset.source_id AS source_id,
                    source.display_name AS source_display_name,
                    source.state AS source_state,
                    asset.relative_path AS relative_path,
                    asset.file_name AS file_name,
                    asset.media_kind AS media_kind,
                    asset.media_type AS media_type,
                    asset.duration_ms AS duration_ms,
                    asset.video_technical_metadata_json,
                    asset.media_created_at_ms AS media_created_at_ms,
                    asset.media_modified_at_ms AS media_modified_at_ms,
                    asset.file_modified_at_ms AS file_modified_at_ms,
                    gps.latitude AS gps_latitude,
                    gps.longitude AS gps_longitude,
                    asset.width AS width,
                    asset.height AS height,
                    asset.availability AS availability,
                    asset.content_revision AS content_revision,
                    file_fingerprint.size_bytes AS fingerprint_size_bytes,
                    file_fingerprint.modified_at_ns AS fingerprint_modified_at_ns,
                    (
                        SELECT COUNT(*)
                        FROM asset_tag_decision d
                        WHERE d.asset_id = asset.id AND d.decision = 'accepted'
                    ) AS accepted_tag_count,
                    (
                        SELECT COUNT(*)
                        FROM asset_tag_decision d
                        WHERE d.asset_id = asset.id AND d.decision = 'rejected'
                    ) AS rejected_tag_count
                FROM asset
                INNER JOIN source ON source.id = asset.source_id
                LEFT JOIN file_fingerprint ON file_fingerprint.asset_id = asset.id
                LEFT JOIN asset_location gps ON gps.asset_id = asset.id
                    AND gps.source_kind IN ('embeddedGPS', 'photosGPS')
                WHERE asset.id = ?
                    AND \(Self.inspectorVisibilitySQL)
                """,
                arguments: [CatalogQuerySQLHelpers.lowercaseUUID(assetID)]
            ) else {
                throw CatalogQueryError.notFound
            }

            let tags = try inspectorTags(db, assetID: assetID)
            let latitude: Double? = row["gps_latitude"]
            let longitude: Double? = row["gps_longitude"]
            let gps = latitude.flatMap { lat in longitude.map { AssetLocationCoordinate(latitude: lat, longitude: $0) } }
            return AssetInspectorDetail(
                assetID: UUID(uuidString: row["asset_id"])!,
                sourceID: UUID(uuidString: row["source_id"])!,
                sourceDisplayName: row["source_display_name"],
                sourceState: SourceState(rawValue: row["source_state"]) ?? .active,
                relativePath: row["relative_path"],
                fileName: row["file_name"],
                mediaKind: MediaKind(rawValue: row["media_kind"]) ?? .image,
                mediaType: row["media_type"],
                durationMs: row["duration_ms"],
                videoTechnicalMetadata: VideoTechnicalMetadata.decode(row["video_technical_metadata_json"]),
                mediaCreatedAtMs: row["media_created_at_ms"],
                mediaModifiedAtMs: row["media_modified_at_ms"],
                fileModifiedAtMs: row["file_modified_at_ms"],
                width: row["width"],
                height: row["height"],
                availability: AssetAvailability(rawValue: row["availability"]) ?? .available,
                contentRevision: row["content_revision"],
                acceptedTagCount: row["accepted_tag_count"],
                rejectedTagCount: row["rejected_tag_count"],
                fingerprintSizeBytes: row["fingerprint_size_bytes"],
                fingerprintModifiedAtNs: row["fingerprint_modified_at_ns"],
                tags: tags,
                gpsCoordinate: gps
            )
            }
        }
    }

    func fetchPhotosCatalogAssetCount(sourceID: UUID) throws -> Int {
        try CatalogQueryErrorMapping.perform {
            try database.pool.read { db in
                try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*)
                    FROM asset
                    WHERE source_id = ?
                        AND locator_kind = 'photos'
                        AND locator_state = 'current'
                        AND availability = 'available'
                    """,
                    arguments: [CatalogQuerySQLHelpers.lowercaseUUID(sourceID)]
                ) ?? 0
            }
        }
    }

    private func assetPageColumns(numericValue: String) -> String {
        """
        asset.id AS asset_id,
        asset.source_id AS source_id,
        source.display_name AS source_display_name,
        source.state AS source_state,
        asset.relative_path AS relative_path,
        asset.file_name AS file_name,
        asset.media_kind AS media_kind,
        asset.media_type AS media_type,
        asset.duration_ms AS duration_ms,
        \(numericValue) AS numeric_sort_value,
        asset.media_created_at_ms AS media_created_at_ms,
        asset.media_modified_at_ms AS media_modified_at_ms,
        asset.file_modified_at_ms AS file_modified_at_ms,
        asset.width AS width,
        asset.height AS height,
        asset.availability AS availability,
        asset.content_revision AS content_revision,
        \(CatalogQuerySQLHelpers.timeEmptyMarkerSQL) AS time_empty_marker,
        \(CatalogQuerySQLHelpers.coalescedMediaTimeSQL) AS coalesced_time_ms,
        \(CatalogQuerySQLHelpers.embeddedTimeEmptyMarkerSQL) AS embedded_time_empty_marker,
        asset.media_created_at_ms AS embedded_time_ms,
        \(CatalogQuerySQLHelpers.fileModifiedTimeEmptyMarkerSQL) AS file_modified_time_empty_marker,
        asset.file_modified_at_ms AS file_modified_time_ms,
        (
            SELECT COUNT(*)
            FROM asset_tag_decision d
            WHERE d.asset_id = asset.id AND d.decision = 'accepted'
        ) AS accepted_tag_count,
        (
            SELECT COUNT(*)
            FROM asset_tag_decision d
            WHERE d.asset_id = asset.id AND d.decision = 'rejected'
        ) AS rejected_tag_count
        """
    }

    private func fetchNumericPage(
        db: Database, request: AssetPageRequest, whereClause: String, arguments: StatementArguments,
        assetTable: String
    ) throws -> AssetPageResult? {
        let ordersBySize: Bool
        switch request.sort {
        case .fileSizeSmallest, .fileSizeLargest: ordersBySize = true
        case .durationShortest, .durationLongest: ordersBySize = false
        default: return nil
        }

        let descending = request.sort == .fileSizeLargest || request.sort == .durationLongest
        let direction = descending ? "DESC" : "ASC"
        let comparison = descending ? "<" : ">"
        let position: (assetID: String, value: Int64?)?
        if let cursor = request.cursor {
            guard case let .numericSort(marker, value, assetID) = cursor.payload,
                  marker == 1 || (marker == 0 && value != nil) else { return nil }
            position = (CatalogQuerySQLHelpers.lowercaseUUID(assetID), marker == 1 ? nil : value)
        } else {
            position = nil
        }

        var items: [AssetGridItemProjection] = []
        var next: AssetPageCursor?
        func append(_ sql: String, arguments: StatementArguments) throws {
            let rows = try Row.fetchCursor(db, sql: sql, arguments: arguments)
            while let row = try rows.next() {
                let item = makePageItem(from: row)
                items.append(item)
                if items.count == request.limit {
                    next = makeCursor(from: row, sort: request.sort, assetID: item.assetID)
                }
            }
        }

        var filter = request.filter
        filter.searchText = CatalogQuerySQLHelpers.normalizedSearchText(filter.searchText)
        let photoPage = ordersBySize && filter == AssetPageFilter(mediaKinds: [.image])
        if position == nil || position?.value != nil {
            let numericValue = ordersBySize ? "page_fingerprint.size_bytes" : "asset.duration_ms"
            var broadSize = ordersBySize && filter == AssetPageFilter()
            if photoPage, position?.value != nil {
                broadSize = try shouldScanFingerprintsForPhotoCursor(db: db)
            }
            let tieBreaker = broadSize ? "page_fingerprint.asset_id" : "asset.id"
            let fromClause: String
            if ordersBySize {
                // With a broad filter, start with the smaller size table. For
                // scoped filters the planner can use either side of the join.
                if broadSize {
                    fromClause = """
                    FROM file_fingerprint AS page_fingerprint
                    CROSS JOIN asset ON asset.id = page_fingerprint.asset_id
                    """
                } else {
                    fromClause = """
                    FROM \(assetTable)
                    JOIN file_fingerprint AS page_fingerprint ON page_fingerprint.asset_id = asset.id
                    """
                }
            } else {
                fromClause = request.filter == AssetPageFilter() ? "FROM asset NOT INDEXED" : "FROM \(assetTable)"
            }

            var knownArguments = arguments
            let cursorPredicate: String
            if let cursor = position, let value = cursor.value {
                // Give SQLite a scalar range in addition to the exact tie-breaking tuple.
                let bound = broadSize ? "AND \(numericValue) \(comparison)= ?" : ""
                if broadSize { knownArguments += [value] }
                cursorPredicate = "\(bound) AND (\(numericValue), \(tieBreaker)) \(comparison) (?, ?)"
                knownArguments += [value, cursor.assetID]
            } else {
                cursorPredicate = ""
            }
            let predicate = """
                asset.locator_state = 'current'
                AND \(numericValue) IS NOT NULL
                AND \(whereClause)
                \(cursorPredicate)
                """
            var sizeBound = ""
            if broadSize, let bound = try sampledFileSizeBound(
                db: db, predicate: predicate, arguments: knownArguments, direction: direction, limit: request.limit
            ) {
                let boundComparison = descending ? ">=" : "<="
                sizeBound = "AND (\(numericValue), \(tieBreaker)) \(boundComparison) (?, ?)"
                knownArguments += [bound.size, bound.assetID]
            }
            try append(
                """
                WITH numeric_page AS MATERIALIZED (
                    SELECT asset.rowid AS asset_rowid, \(numericValue) AS sort_value
                    \(fromClause)
                    JOIN source ON source.id = asset.source_id
                    WHERE \(predicate)
                      \(sizeBound)
                    ORDER BY sort_value \(direction), \(tieBreaker) \(direction)
                    LIMIT ?
                )
                SELECT \(assetPageColumns(numericValue: "numeric_page.sort_value"))
                FROM numeric_page
                JOIN asset ON asset.rowid = numeric_page.asset_rowid
                JOIN source ON source.id = asset.source_id
                ORDER BY numeric_page.sort_value \(direction), asset.id \(direction)
                """,
                arguments: knownArguments + [request.limit]
            )
        }

        let remaining = request.limit - items.count
        guard remaining > 0 else { return AssetPageResult(items: items, nextCursor: next) }
        let missingValue = ordersBySize
            ? "NOT EXISTS (SELECT 1 FROM file_fingerprint WHERE asset_id = asset.id)"
            : "asset.duration_ms IS NULL"
        var unknownArguments = arguments
        let cursorPredicate: String
        if let cursor = position, cursor.value == nil {
            cursorPredicate = "AND asset.id \(comparison) ?"
            unknownArguments += [cursor.assetID]
        } else {
            cursorPredicate = ""
        }
        if photoPage {
            // The existing index orders each availability partition by ID. Merge
            // visible keys first, then project only the page that will be displayed.
            let partition = """
                SELECT asset.rowid AS candidate, asset.id AS id
                FROM asset INDEXED BY asset_current_media_kind_idx
                JOIN source ON source.id = asset.source_id
                WHERE asset.locator_state = 'current' AND asset.availability = ?
                  AND \(missingValue) AND \(whereClause) \(cursorPredicate)
                """
            let states: [AssetAvailability] = [.available, .unreadable, .unsupported]
            var bindings = StatementArguments()
            for state in states {
                bindings += [state.rawValue] + unknownArguments
            }
            let partitions = Array(repeating: partition, count: states.count).joined(separator: "\nUNION ALL\n")
            try append("""
                WITH page AS MATERIALIZED (
                    \(partitions)
                    ORDER BY id \(direction) LIMIT ?
                )
                SELECT \(assetPageColumns(numericValue: "NULL"))
                FROM page
                JOIN asset ON asset.rowid = page.candidate
                JOIN source ON source.id = asset.source_id
                ORDER BY page.id \(direction)
                """, arguments: bindings + [remaining])
        } else {
            try append(
                """
                SELECT \(assetPageColumns(numericValue: "NULL"))
                FROM \(assetTable)
                JOIN source ON source.id = asset.source_id
                WHERE asset.locator_state = 'current'
                  AND \(missingValue)
                  AND \(whereClause)
                  \(cursorPredicate)
                ORDER BY asset.id \(direction)
                LIMIT ?
                """,
                arguments: unknownArguments + [remaining]
            )
        }
        return AssetPageResult(items: items, nextCursor: next)
    }

    // Avoid a fingerprint-first join for a sparse photo scope. The rowid
    // span only guides plan selection and never excludes a result.
    private func shouldScanFingerprintsForPhotoCursor(db: Database) throws -> Bool {
        let extent = try Row.fetchOne(db, sql: """
            SELECT (SELECT MIN(rowid) FROM file_fingerprint) AS first_row,
                   (SELECT MAX(rowid) FROM file_fingerprint) AS last_row
            """)
        guard let first: Int64 = extent?["first_row"], let last: Int64 = extent?["last_row"] else { return false }
        let (span, overflow) = last.subtractingReportingOverflow(first)
        guard !overflow, span >= 0 else { return false }
        return try Int.fetchOne(db, sql: """
            SELECT 1 FROM asset INDEXED BY asset_current_media_kind_idx
            WHERE media_kind = 'image' AND locator_state = 'current'
              AND availability IN ('available', 'unreadable', 'unsupported')
            LIMIT 1 OFFSET ?
            """, arguments: [span / 4]) != nil
    }

    private func sampledFileSizeBound(
        db: Database, predicate: String, arguments: StatementArguments, direction: String, limit: Int
    ) throws -> (size: Int64, assetID: String)? {
        // Sample disjoint rowid ranges so each qualifying key is counted once.
        // Keep the extra joins small relative to the full scan, even with rowid gaps.
        let rangeWidth: Int64 = 128
        let rangeCount: Int64 = 17
        let minimumCount = 32_768
        let extent = try Row.fetchOne(db, sql: """
            SELECT (SELECT MIN(rowid) FROM file_fingerprint) AS first_row,
                   (SELECT MAX(rowid) FROM file_fingerprint) AS last_row
            """)
        guard let first: Int64 = extent?["first_row"], let last: Int64 = extent?["last_row"] else { return nil }
        let (span, overflow) = last.subtractingReportingOverflow(first)
        guard !overflow, span >= Int64(minimumCount - 1),
              try Int64.fetchOne(db, sql: "SELECT rowid FROM file_fingerprint LIMIT 1 OFFSET ?",
                                 arguments: [minimumCount - 1]) != nil
        else { return nil }
        let step = (span - (rangeWidth - 1)) / (rangeCount - 1)
        let starts = (0..<rangeCount - 1).map { first + $0 * step } + [last - (rangeWidth - 1)]
        let values = Array(repeating: "(?)", count: starts.count).joined(separator: ", ")
        // A bound exists only when this page's predicates admit at least a page
        // of sampled keys. The exact scan must include everything at or better
        // than the worst of those keys, including ties on size.
        let row = try Row.fetchOne(
            db,
            sql: """
            WITH sample_starts(first_row) AS (VALUES \(values))
            SELECT page_fingerprint.size_bytes, page_fingerprint.asset_id
            FROM sample_starts
            CROSS JOIN file_fingerprint AS page_fingerprint
                ON page_fingerprint.rowid BETWEEN sample_starts.first_row AND sample_starts.first_row + ?
            CROSS JOIN asset ON asset.id = page_fingerprint.asset_id
            JOIN source ON source.id = asset.source_id
            WHERE \(predicate)
            ORDER BY page_fingerprint.size_bytes \(direction), page_fingerprint.asset_id \(direction)
            LIMIT 1 OFFSET ?
            """,
            arguments: StatementArguments(starts) + [rangeWidth - 1] + arguments + [limit - 1]
        )
        return row.map { ($0["size_bytes"], $0["asset_id"]) }
    }

    private func makePageItem(from row: Row) -> AssetGridItemProjection {
        AssetGridItemProjection(
            assetID: UUID(uuidString: row["asset_id"])!,
            sourceID: UUID(uuidString: row["source_id"])!,
            sourceDisplayName: row["source_display_name"],
            sourceState: SourceState(rawValue: row["source_state"]) ?? .active,
            relativePath: row["relative_path"],
            fileName: row["file_name"],
            mediaKind: MediaKind(rawValue: row["media_kind"]) ?? .image,
            mediaType: row["media_type"],
            durationMs: row["duration_ms"],
            mediaCreatedAtMs: row["media_created_at_ms"],
            mediaModifiedAtMs: row["media_modified_at_ms"],
            fileModifiedAtMs: row["file_modified_at_ms"],
            width: row["width"],
            height: row["height"],
            availability: AssetAvailability(rawValue: row["availability"]) ?? .available,
            contentRevision: row["content_revision"],
            acceptedTagCount: row["accepted_tag_count"],
            rejectedTagCount: row["rejected_tag_count"]
        )
    }

    private func numericSortValueSQL(for sort: AssetPageSort) -> String {
        switch sort {
        case .durationShortest, .durationLongest: "asset.duration_ms"
        case .fileSizeSmallest, .fileSizeLargest:
            "(SELECT size_bytes FROM file_fingerprint WHERE asset_id = asset.id)"
        default: "NULL"
        }
    }

    private func makeCursor(from row: Row, sort: AssetPageSort, assetID: UUID) -> AssetPageCursor {
        switch sort {
        case .durationShortest, .durationLongest, .fileSizeSmallest, .fileSizeLargest:
            let value: Int64? = row["numeric_sort_value"]
            return AssetPageCursor(sort: sort, payload: .numericSort(emptyMarker: value == nil ? 1 : 0,
                                                                    value: value, assetID: assetID))
        case .newest, .oldest:
            let marker = row.intValue(named: "time_empty_marker")
            let coalesced: Int64? = row["coalesced_time_ms"]
            return AssetPageCursor(
                sort: sort,
                payload: .timeSort(timeEmptyMarker: marker, coalescedTimeMs: coalesced, assetID: assetID)
            )
        case .embeddedTimeNewest, .embeddedTimeOldest:
            let marker = row.intValue(named: "embedded_time_empty_marker")
            let embedded: Int64? = row["embedded_time_ms"]
            return AssetPageCursor(
                sort: sort,
                payload: .embeddedTimeSort(
                    timeEmptyMarker: marker,
                    embeddedTimeMs: embedded,
                    assetID: assetID
                )
            )
        case .fileModifiedNewest, .fileModifiedOldest:
            let marker = row.intValue(named: "file_modified_time_empty_marker")
            let modified: Int64? = row["file_modified_time_ms"]
            return AssetPageCursor(
                sort: sort,
                payload: .fileModifiedTimeSort(
                    timeEmptyMarker: marker,
                    fileModifiedTimeMs: modified,
                    assetID: assetID
                )
            )
        case .fileNameAscending:
            let fileName: String? = row["file_name"]
            let hasFileName = fileName == nil ? 1 : 0
            return AssetPageCursor(
                sort: sort,
                payload: .fileNameSort(hasFileName: hasFileName, fileName: fileName, assetID: assetID)
            )
        }
    }

    private struct IndexedAssetOrdering {
        let index: String
        let marker: String
        let value: String
        let descending: Bool

        var direction: String { descending ? "DESC" : "ASC" }
        var comparison: String { descending ? "<" : ">" }
        var tieOrder: String { "asset.id \(direction)" }
        var valueOrder: String { "\(value) \(direction), \(tieOrder)" }
        var fullOrder: String { "\(marker) ASC, \(valueOrder)" }
    }

    private func orderClause(for sort: AssetPageSort) -> String {
        if let indexed = indexedAssetOrdering(for: sort) { return indexed.fullOrder }
        let value = numericSortValueSQL(for: sort)
        let direction = (sort == .durationLongest || sort == .fileSizeLargest) ? "DESC" : "ASC"
        return "(\(value) IS NULL) ASC, \(value) \(direction), asset.id \(direction)"
    }

    private func indexedAssetOrdering(for sort: AssetPageSort) -> IndexedAssetOrdering? {
        switch sort {
        case .durationShortest, .durationLongest, .fileSizeSmallest, .fileSizeLargest:
            return nil
        case .oldest, .newest:
            let descending = sort == .newest
            return IndexedAssetOrdering(
                index: descending ? "asset_current_time_desc_idx" : "asset_current_time_idx",
                marker: CatalogQuerySQLHelpers.timeEmptyMarkerSQL,
                value: CatalogQuerySQLHelpers.coalescedMediaTimeSQL, descending: descending
            )
        case .embeddedTimeOldest, .embeddedTimeNewest:
            let descending = sort == .embeddedTimeNewest
            return IndexedAssetOrdering(
                index: descending ? "asset_current_embedded_time_desc_idx" : "asset_current_embedded_time_idx",
                marker: CatalogQuerySQLHelpers.embeddedTimeEmptyMarkerSQL,
                value: "asset.media_created_at_ms", descending: descending
            )
        case .fileModifiedOldest, .fileModifiedNewest:
            let descending = sort == .fileModifiedNewest
            return IndexedAssetOrdering(
                index: descending ? "asset_current_file_modified_time_desc_idx" : "asset_current_file_modified_time_idx",
                marker: CatalogQuerySQLHelpers.fileModifiedTimeEmptyMarkerSQL,
                value: "asset.file_modified_at_ms", descending: descending
            )
        case .fileNameAscending:
            return IndexedAssetOrdering(
                index: "asset_current_file_name_all_idx", marker: CatalogQuerySQLHelpers.fileNamePresenceSQL,
                value: "asset.file_name COLLATE NOCASE", descending: false
            )
        }
    }

    private struct AssetCursorRange {
        let predicate: String
        let order: String
        let arguments: StatementArguments
    }

    /// The index orders the cursor's remaining rows in three disjoint ranges:
    /// its own value with later IDs, later values, and the final NULL group.
    /// Each range can seek on the index prefix and only fill the unfilled page.
    private func indexedCursorRanges(
        _ cursor: AssetPageCursor, ordering: IndexedAssetOrdering
    ) -> [AssetCursorRange]? {
        let marker: Int
        let value: DatabaseValue?
        let id: UUID
        switch (cursor.sort, cursor.payload) {
        case (.newest, .timeSort(let group, let key, let item)),
             (.oldest, .timeSort(let group, let key, let item)),
             (.embeddedTimeNewest, .embeddedTimeSort(let group, let key, let item)),
             (.embeddedTimeOldest, .embeddedTimeSort(let group, let key, let item)),
             (.fileModifiedNewest, .fileModifiedTimeSort(let group, let key, let item)),
             (.fileModifiedOldest, .fileModifiedTimeSort(let group, let key, let item)):
            (marker, value, id) = (group, key?.databaseValue, item)
        case (.fileNameAscending, .fileNameSort(let group, let key, let item)):
            (marker, value, id) = (group, key?.databaseValue, item)
        default:
            return nil
        }

        let nullGroup = "\(ordering.marker) = 1 AND \(ordering.value) IS NULL"
        let laterID = "asset.id \(ordering.comparison) ?"
        let cursorID = CatalogQuerySQLHelpers.lowercaseUUID(id)
        if marker == 1 {
            return [AssetCursorRange(
                predicate: "\(nullGroup) AND \(laterID)", order: ordering.tieOrder, arguments: [cursorID]
            )]
        }
        guard marker == 0, let value else { return nil }
        let knownGroup = "\(ordering.marker) = 0"
        return [
            AssetCursorRange(
                predicate: "\(knownGroup) AND \(ordering.value) = ? AND \(laterID)",
                order: ordering.tieOrder, arguments: [value, cursorID]
            ),
            AssetCursorRange(
                predicate: "\(knownGroup) AND \(ordering.value) \(ordering.comparison) ?",
                order: ordering.valueOrder, arguments: [value]
            ),
            AssetCursorRange(predicate: nullGroup, order: ordering.tieOrder, arguments: []),
        ]
    }

    private func buildCursorClause(cursor: AssetPageCursor, arguments: inout StatementArguments) throws -> String {
        switch (cursor.sort, cursor.payload) {
        case (.durationShortest, .numericSort(let marker, let value, let id)),
             (.durationLongest, .numericSort(let marker, let value, let id)),
             (.fileSizeSmallest, .numericSort(let marker, let value, let id)),
             (.fileSizeLargest, .numericSort(let marker, let value, let id)):
            let expression = numericSortValueSQL(for: cursor.sort)
            return buildTimeCursorClause(marker: marker, time: value, assetID: id,
                                         markerSQL: "(\(expression) IS NULL)", timeSQL: expression,
                                         descending: cursor.sort == .durationLongest || cursor.sort == .fileSizeLargest,
                                         arguments: &arguments)
        case (.newest, .timeSort(let marker, let time, let assetID)):
            return buildTimeCursorClause(
                marker: marker,
                time: time,
                assetID: assetID,
                markerSQL: CatalogQuerySQLHelpers.timeEmptyMarkerSQL,
                timeSQL: CatalogQuerySQLHelpers.coalescedMediaTimeSQL,
                descending: true,
                arguments: &arguments
            )
        case (.oldest, .timeSort(let marker, let time, let assetID)):
            return buildTimeCursorClause(
                marker: marker,
                time: time,
                assetID: assetID,
                markerSQL: CatalogQuerySQLHelpers.timeEmptyMarkerSQL,
                timeSQL: CatalogQuerySQLHelpers.coalescedMediaTimeSQL,
                descending: false,
                arguments: &arguments
            )
        case (.embeddedTimeNewest, .embeddedTimeSort(let marker, let time, let assetID)):
            return buildTimeCursorClause(
                marker: marker,
                time: time,
                assetID: assetID,
                markerSQL: CatalogQuerySQLHelpers.embeddedTimeEmptyMarkerSQL,
                timeSQL: "asset.media_created_at_ms",
                descending: true,
                arguments: &arguments
            )
        case (.embeddedTimeOldest, .embeddedTimeSort(let marker, let time, let assetID)):
            return buildTimeCursorClause(
                marker: marker,
                time: time,
                assetID: assetID,
                markerSQL: CatalogQuerySQLHelpers.embeddedTimeEmptyMarkerSQL,
                timeSQL: "asset.media_created_at_ms",
                descending: false,
                arguments: &arguments
            )
        case (.fileModifiedNewest, .fileModifiedTimeSort(let marker, let time, let assetID)):
            return buildTimeCursorClause(
                marker: marker,
                time: time,
                assetID: assetID,
                markerSQL: CatalogQuerySQLHelpers.fileModifiedTimeEmptyMarkerSQL,
                timeSQL: "asset.file_modified_at_ms",
                descending: true,
                arguments: &arguments
            )
        case (.fileModifiedOldest, .fileModifiedTimeSort(let marker, let time, let assetID)):
            return buildTimeCursorClause(
                marker: marker,
                time: time,
                assetID: assetID,
                markerSQL: CatalogQuerySQLHelpers.fileModifiedTimeEmptyMarkerSQL,
                timeSQL: "asset.file_modified_at_ms",
                descending: false,
                arguments: &arguments
            )
        case (.fileNameAscending, .fileNameSort(let hasFileName, let fileName, let assetID)):
            if hasFileName == 0, let fileName {
                arguments += [
                    hasFileName,
                    hasFileName,
                    fileName,
                    fileName,
                    CatalogQuerySQLHelpers.lowercaseUUID(assetID),
                ]
                return """
                (
                    \(CatalogQuerySQLHelpers.fileNamePresenceSQL) > ?
                    OR (
                        \(CatalogQuerySQLHelpers.fileNamePresenceSQL) = ?
                        AND (
                            asset.file_name COLLATE NOCASE > ? COLLATE NOCASE
                            OR (
                                asset.file_name COLLATE NOCASE = ? COLLATE NOCASE
                                AND asset.id > ?
                            )
                        )
                    )
                )
                """
            }
            arguments += [hasFileName, hasFileName, CatalogQuerySQLHelpers.lowercaseUUID(assetID)]
            return """
            (
                \(CatalogQuerySQLHelpers.fileNamePresenceSQL) > ?
                OR (
                    \(CatalogQuerySQLHelpers.fileNamePresenceSQL) = ?
                    AND asset.id > ?
                )
            )
            """
        default:
            throw CatalogQueryError.cursorSortMismatch
        }
    }

    private func buildTimeCursorClause(
        marker: Int,
        time: Int64?,
        assetID: UUID,
        markerSQL: String,
        timeSQL: String,
        descending: Bool,
        arguments: inout StatementArguments
    ) -> String {
        let comparison = descending ? "<" : ">"
        if marker == 0, let time {
            arguments += [
                marker,
                marker,
                time,
                time,
                CatalogQuerySQLHelpers.lowercaseUUID(assetID),
            ]
            return """
            (
                \(markerSQL) > ?
                OR (
                    \(markerSQL) = ?
                    AND (
                        \(timeSQL) \(comparison) ?
                        OR (
                            \(timeSQL) = ?
                            AND asset.id \(comparison) ?
                        )
                    )
                )
            )
            """
        }
        arguments += [marker, marker, CatalogQuerySQLHelpers.lowercaseUUID(assetID)]
        return """
        (
            \(markerSQL) > ?
            OR (
                \(markerSQL) = ?
                AND asset.id \(comparison) ?
            )
        )
        """
    }

    private struct AssetCandidateQuery {
        let sql: String
        let arguments: StatementArguments

        /// Stop as soon as the candidate set exceeds a small index-driven page.
        /// The membership query, when selected, runs in this same read snapshot.
        func isSmall(in db: Database) throws -> Bool {
            let probe = "SELECT 1 FROM (\(sql)) LIMIT 1 OFFSET 256"
            return try Int.fetchOne(db, sql: probe, arguments: arguments) == nil
        }

        static func union(_ queries: [Self]) -> Self {
            var arguments = StatementArguments()
            for query in queries { arguments += query.arguments }
            return Self(sql: queries.map(\.sql).joined(separator: " UNION ALL "), arguments: arguments)
        }
    }

    private func boundedTagCandidates(
        in db: Database, filter: AssetPageFilter
    ) throws -> AssetCandidateQuery? {
        // Keep the extra index work bounded even for unusually large filters.
        let tagFilters = filter.tagDecisionFilters
        guard !tagFilters.isEmpty, tagFilters.count <= 8 else { return nil }
        let queries = tagFilters.map { tagFilter in
            AssetCandidateQuery(
                sql: "SELECT asset_id FROM asset_tag_decision INDEXED BY decision_tag_idx WHERE tag_id = ? AND decision = ?",
                arguments: [CatalogQuerySQLHelpers.lowercaseUUID(tagFilter.tagID), tagFilter.decision.rawValue]
            )
        }
        switch filter.tagMatchMode {
        case .all:
            // One selective member bounds an intersection. The full WHERE
            // still checks every selected tag.
            for query in queries where try query.isSmall(in: db) { return query }
            return nil
        case .any:
            let query = AssetCandidateQuery.union(queries)
            return try query.isSmall(in: db) ? query : nil
        }
    }

    private func boundedFavoriteCandidates(in db: Database, filter: AssetPageFilter) throws -> String? {
        guard filter.favorite == .favorited, filter.folderScope == nil else { return nil }
        let favoriteTable = "asset_favorite_state AS favorite INDEXED BY asset_favorite_state_favorite_idx"
        let indexPredicate = "(favorite.desired_value = 1 OR favorite.photos_observed_value = 1)"
        // Include observed-only favorites in the probe to bound how many index
        // entries the desired-state filter can inspect.
        let indexEntries = AssetCandidateQuery(
            sql: "SELECT favorite.asset_id FROM \(favoriteTable) WHERE \(indexPredicate)", arguments: []
        )
        guard try indexEntries.isSmall(in: db) else { return nil }
        return """
            SELECT matching_asset.rowid FROM \(favoriteTable)
            CROSS JOIN asset AS matching_asset ON matching_asset.id = favorite.asset_id
            WHERE \(indexPredicate) AND favorite.desired_value = 1
            """
    }

    private func boundedTextCandidates(
        in db: Database, phrase: String, sourceIDs: [String], tagIDs: [String]
    ) throws -> AssetCandidateQuery? {
        guard !sourceIDs.isEmpty || !tagIDs.isEmpty else { return nil }
        var queries = [AssetCandidateQuery(
            sql: "SELECT rowid FROM asset_search WHERE asset_search MATCH ?", arguments: [phrase]
        )]
        if !sourceIDs.isEmpty {
            let placeholders = Array(repeating: "?", count: sourceIDs.count).joined(separator: ", ")
            queries.append(AssetCandidateQuery(
                sql: "SELECT rowid FROM asset WHERE source_id IN (\(placeholders))",
                arguments: StatementArguments(sourceIDs)
            ))
        }
        if !tagIDs.isEmpty {
            let placeholders = Array(repeating: "?", count: tagIDs.count).joined(separator: ", ")
            queries.append(AssetCandidateQuery(
                sql: """
                SELECT tagged.rowid
                FROM asset_tag_decision AS d INDEXED BY decision_tag_idx
                CROSS JOIN asset AS tagged ON tagged.id = d.asset_id
                WHERE d.tag_id IN (\(placeholders))
                """,
                arguments: StatementArguments(tagIDs)
            ))
        }
        let query = AssetCandidateQuery.union(queries)
        return try query.isSmall(in: db) ? query : nil
    }

    private func buildWhereClause(
        db: Database,
        filter: AssetPageFilter,
        arguments: inout StatementArguments,
        canUseOrderedIndex: inout Bool,
        probeShortSearch: Bool,
        favoriteCandidates: String?,
        onShortSearchOverflow: () -> Void = {}
    ) throws -> String {
        var clauses = ["1 = 1"]

        if !filter.sourceIDs.isEmpty {
            let placeholders = Array(repeating: "?", count: filter.sourceIDs.count).joined(separator: ", ")
            clauses.append("asset.source_id IN (\(placeholders))")
            for sourceID in filter.sourceIDs {
                arguments += [CatalogQuerySQLHelpers.lowercaseUUID(sourceID)]
            }
        }

        if let folderScope = filter.folderScope {
            guard case let .success(relativePath) = RelativePathRules.validate(
                folderScope.relativePath
            ) else {
                throw CatalogQueryError.invalidFolderScope
            }
            let lowerBound = relativePath + "/"
            // Every descendant starts with `<directory>/`. In SQLite's BINARY
            // collation, `0` is the immediate byte successor to `/`, so this
            // half-open range covers every possible following filename.
            let upperBound = relativePath + "0"
            let sourceID = CatalogQuerySQLHelpers.lowercaseUUID(folderScope.sourceID)
            let isPhoneLibrary = try Bool.fetchOne(db, sql:
                "SELECT EXISTS(SELECT 1 FROM phone_library_source WHERE source_id = ?)",
                arguments: [sourceID]) == true
            if isPhoneLibrary {
                clauses.append("""
                    asset.source_id = ? AND asset.id IN (
                        SELECT asset_id FROM phone_library_member WHERE source_id = ?
                          AND (relative_path = ? OR (relative_path >= ? AND relative_path < ?))
                    )
                    """)
                arguments += [sourceID, sourceID, relativePath, lowerBound, upperBound]
            } else {
                clauses.append("""
                    asset.source_id = ? AND asset.locator_kind = 'file'
                      AND asset.relative_path >= ? AND asset.relative_path < ?
                    """)
                arguments += [sourceID, lowerBound, upperBound]
            }
        }

        if !filter.availabilities.isEmpty {
            let placeholders = Array(repeating: "?", count: filter.availabilities.count).joined(separator: ", ")
            clauses.append("asset.availability IN (\(placeholders))")
            for availability in filter.availabilities {
                arguments += [availability.rawValue]
            }
        } else {
            // A completed reconcile keeps missing rows as catalog history, but
            // ordinary browsing should reflect the files that still exist.
            // An explicit `.missing` filter remains the diagnostic path for
            // folder sources; missing Photos rows stay hidden below.
            // Keep these as two scalar comparisons instead of `NOT IN`: the
            // broad keyset and text-search paths may inspect a large ordered
            // index, and SQLite's nullable `NOT IN` machinery is measurably
            // more expensive per candidate.
            clauses.append("asset.availability != ?")
            clauses.append("asset.availability != ?")
            arguments += [
                AssetAvailability.missing.rawValue,
                AssetAvailability.recycled.rawValue,
            ]
        }

        clauses.append(Self.missingPhotosBrowseExclusionSQL)

        if !filter.availabilities.contains(.recycled) {
            clauses.append(Self.nonBrowseableRecycleEntryExclusionSQL)
        }

        if !filter.mediaTypes.isEmpty {
            let placeholders = Array(repeating: "?", count: filter.mediaTypes.count).joined(separator: ", ")
            clauses.append("asset.media_type IN (\(placeholders))")
            for mediaType in filter.mediaTypes {
                arguments += [mediaType]
            }
        }

        if !filter.mediaKinds.isEmpty {
            let placeholders = Array(repeating: "?", count: filter.mediaKinds.count)
                .joined(separator: ", ")
            clauses.append("asset.media_kind IN (\(placeholders))")
            for mediaKind in filter.mediaKinds {
                arguments += [mediaKind.rawValue]
            }
        }

        if filter.videoDuration != .any || filter.videoOrientation != .any {
            clauses.append("asset.media_kind = 'video'")
        }
        switch filter.videoDuration {
        case .any: break
        case .underMinute: clauses.append("asset.duration_ms > 0 AND asset.duration_ms < 60000")
        case .oneToTenMinutes: clauses.append("asset.duration_ms >= 60000 AND asset.duration_ms < 600000")
        case .tenMinutesOrMore: clauses.append("asset.duration_ms >= 600000")
        }
        if filter.videoOrientation != .any {
            clauses.append("asset.width > 0 AND asset.height > 0")
            switch filter.videoOrientation {
            case .any: break
            case .landscape: clauses.append("asset.width > asset.height")
            case .portrait: clauses.append("asset.width < asset.height")
            case .square: clauses.append("asset.width = asset.height")
            }
        }

        if let selection = filter.worldMapSelection {
            clauses.append(
                try buildWorldMapSelectionClause(
                    selection,
                    arguments: &arguments
                )
            )
        }

        switch filter.tagPresence {
        case .any:
            break
        case .tagged:
            clauses.append(
                """
                EXISTS (
                    SELECT 1 FROM asset_tag_decision d
                    WHERE d.asset_id = asset.id AND d.decision = 'accepted'
                )
                """
            )
        case .untagged:
            clauses.append(
                """
                NOT EXISTS (
                    SELECT 1 FROM asset_tag_decision d
                    WHERE d.asset_id = asset.id AND d.decision = 'accepted'
                )
                """
            )
        }

        if let favoriteCandidates {
            clauses.append("asset.rowid IN (\(favoriteCandidates))")
        } else if filter.favorite == .favorited {
            clauses.append(
                """
                EXISTS (
                    SELECT 1
                    FROM asset_favorite_state AS favorite
                    WHERE favorite.asset_id = asset.id
                      AND favorite.desired_value = 1
                )
                """
            )
        }

        if !filter.tagDecisionFilters.isEmpty {
            switch filter.tagMatchMode {
            case .all:
                for tagFilter in filter.tagDecisionFilters {
                    clauses.append(
                        """
                        EXISTS (
                            SELECT 1 FROM asset_tag_decision d
                            WHERE d.asset_id = asset.id
                                AND d.tag_id = ?
                                AND d.decision = ?
                        )
                        """
                    )
                    arguments += [
                        CatalogQuerySQLHelpers.lowercaseUUID(tagFilter.tagID),
                        tagFilter.decision.rawValue,
                    ]
                }
            case .any:
                var anyClauses: [String] = []
                for tagFilter in filter.tagDecisionFilters {
                    anyClauses.append("(d.tag_id = ? AND d.decision = ?)")
                    arguments += [
                        CatalogQuerySQLHelpers.lowercaseUUID(tagFilter.tagID),
                        tagFilter.decision.rawValue,
                    ]
                }
                clauses.append(
                    """
                    EXISTS (
                        SELECT 1 FROM asset_tag_decision d
                        WHERE d.asset_id = asset.id
                            AND (\(anyClauses.joined(separator: " OR ")))
                    )
                    """
                )
            }
            if canUseOrderedIndex, let candidates = try boundedTagCandidates(in: db, filter: filter) {
                clauses.append("asset.id IN (\(candidates.sql))")
                arguments += candidates.arguments
                canUseOrderedIndex = false
            }
        }

        for excludedTagID in filter.excludedTagIDs {
            clauses.append(
                """
                NOT EXISTS (
                    SELECT 1 FROM asset_tag_decision d
                    WHERE d.asset_id = asset.id
                        AND d.tag_id = ?
                        AND d.decision = 'accepted'
                )
                """
            )
            arguments += [CatalogQuerySQLHelpers.lowercaseUUID(excludedTagID)]
        }

        if let searchText = CatalogQuerySQLHelpers.normalizedSearchText(filter.searchText) {
            let pattern = "%\(CatalogQuerySQLHelpers.escapeLikePattern(searchText))%"
            // An embedded NUL is legal in a bound LIKE value but can truncate
            // an FTS phrase. Preserve the existing evaluation for that input.
            let canOptimizeText = !searchText.utf8.contains(0)
            let matchingSourceIDs = try String.fetchAll(
                db,
                sql: "SELECT id FROM source WHERE display_name LIKE ? ESCAPE '\\'",
                arguments: [pattern]
            )
            // The inner source join already guarantees that every remaining
            // asset matches the query when all source names match it.
            if canOptimizeText, !matchingSourceIDs.isEmpty,
               matchingSourceIDs.count == (try Int.fetchOne(db, sql: "SELECT count(*) FROM source")) {
                return clauses.joined(separator: " AND ")
            }
            let mayUseTextCandidates = canUseOrderedIndex && canOptimizeText
            canUseOrderedIndex = false
            let matchingTagIDs = try String.fetchAll(
                db,
                sql: "SELECT id FROM tag WHERE name LIKE ? ESCAPE '\\'",
                arguments: [pattern]
            )

            var searchClauses: [String]
            if let trigramPhrase = CatalogQuerySQLHelpers.trigramLiteralPhrase(searchText) {
                searchClauses = [
                    """
                    (
                        asset.rowid IN (
                            SELECT rowid
                            FROM asset_search
                            WHERE asset_search MATCH ?
                        )
                        AND (
                            asset.file_name LIKE ? ESCAPE '\\'
                            OR asset.relative_path LIKE ? ESCAPE '\\'
                        )
                    )
                    """
                ]
                if mayUseTextCandidates, let candidates = try boundedTextCandidates(
                    in: db, phrase: trigramPhrase, sourceIDs: matchingSourceIDs, tagIDs: matchingTagIDs
                ) {
                    // This covers every possible OR branch. Keep the literal
                    // verification below for trigram false positives.
                    clauses.append("asset.rowid IN (\(candidates.sql))")
                    arguments += candidates.arguments
                }
                arguments += [trigramPhrase, pattern, pattern]
            } else {
                if probeShortSearch, canOptimizeText,
                   filter == AssetPageFilter(mediaKinds: filter.mediaKinds, searchText: filter.searchText),
                   matchingSourceIDs.isEmpty, matchingTagIDs.isEmpty {
                    // A current row can have a path only in the file locator index.
                    // Both indexes can verify the literal LIKE without loading asset rows.
                    let limit = 257
                    let rowIDs = try Int64.fetchAll(db, sql: """
                        SELECT rowid FROM asset INDEXED BY asset_current_file_name_all_idx
                        WHERE locator_state = 'current' AND file_name LIKE ? ESCAPE '\\'
                        UNION ALL
                        SELECT rowid FROM asset INDEXED BY asset_current_file_locator_uq
                        WHERE locator_state = 'current' AND locator_kind = 'file'
                          AND relative_path LIKE ? ESCAPE '\\'
                        LIMIT ?
                        """, arguments: [pattern, pattern, limit])
                    if rowIDs.isEmpty {
                        clauses.append("0")
                        return clauses.joined(separator: " AND ")
                    }
                    if rowIDs.count < limit {
                        let placeholders = Array(repeating: "?", count: rowIDs.count).joined(separator: ", ")
                        clauses.append("asset.rowid IN (\(placeholders))")
                        arguments += StatementArguments(rowIDs)
                        return clauses.joined(separator: " AND ")
                    }
                    onShortSearchOverflow()
                }
                searchClauses = [
                    "asset.file_name LIKE ? ESCAPE '\\'",
                    "asset.relative_path LIKE ? ESCAPE '\\'",
                ]
                arguments += [pattern, pattern]
            }

            if !matchingSourceIDs.isEmpty {
                let placeholders = Array(repeating: "?", count: matchingSourceIDs.count).joined(separator: ", ")
                searchClauses.append("asset.source_id IN (\(placeholders))")
                for sourceID in matchingSourceIDs {
                    arguments += [sourceID]
                }
            }

            if !matchingTagIDs.isEmpty {
                let placeholders = Array(repeating: "?", count: matchingTagIDs.count).joined(separator: ", ")
                searchClauses.append(
                    """
                    EXISTS (
                        SELECT 1
                        FROM asset_tag_decision d
                        WHERE d.asset_id = asset.id
                            AND d.tag_id IN (\(placeholders))
                    )
                    """
                )
                for tagID in matchingTagIDs {
                    arguments += [tagID]
                }
            }

            clauses.append("(\(searchClauses.joined(separator: " OR ")))")
        }

        return clauses.joined(separator: " AND ")
    }

    private func buildWorldMapSelectionClause(
        _ selection: WorldMapCatalogSelectionQuery,
        arguments: inout StatementArguments
    ) throws -> String {
        guard selection.cellDegrees.isFinite,
              (0.002 ... 360).contains(selection.cellDegrees),
              selection.longitudeBucket >= 0,
              Double(selection.longitudeBucket) * selection.cellDegrees <= 360.000_001,
              selection.latitudeBucket >= 0,
              Double(selection.latitudeBucket) * selection.cellDegrees <= 180.000_001
        else {
            throw CatalogQueryError.invalidSpatialFilter
        }

        var locationClauses = [
            "location.latitude IS NOT NULL",
            "location.longitude IS NOT NULL",
            "CAST((location.longitude + 180.0) / ? AS INTEGER) = ?",
            "CAST((location.latitude + 90.0) / ? AS INTEGER) = ?",
        ]
        arguments += [
            selection.cellDegrees,
            selection.longitudeBucket,
            selection.cellDegrees,
            selection.latitudeBucket,
        ]

        if let bounds = selection.bounds {
            guard bounds.west.isFinite,
                  bounds.south.isFinite,
                  bounds.east.isFinite,
                  bounds.north.isFinite,
                  (-90 ... 90).contains(bounds.south),
                  (-90 ... 90).contains(bounds.north),
                  bounds.south < bounds.north
            else {
                throw CatalogQueryError.invalidSpatialFilter
            }
            locationClauses.append("location.latitude BETWEEN ? AND ?")
            arguments += [bounds.south, bounds.north]

            let coversEveryLongitude = abs(bounds.east - bounds.west) >= 359.999
            if !coversEveryLongitude {
                guard (-180 ... 180).contains(bounds.west),
                      (-180 ... 180).contains(bounds.east)
                else {
                    throw CatalogQueryError.invalidSpatialFilter
                }
                if bounds.west > bounds.east {
                    locationClauses.append(
                        "(location.longitude >= ? OR location.longitude <= ?)"
                    )
                } else {
                    locationClauses.append("location.longitude BETWEEN ? AND ?")
                }
                arguments += [bounds.west, bounds.east]
            }
        }

        return """
        asset.availability = 'available'
        AND \(selection.effectiveMediaScope.assetPredicateSQL)
        AND \(Self.nonBrowseableRecycleEntryExclusionSQL)
        AND EXISTS (
            SELECT 1
            FROM asset_location AS location
            WHERE location.asset_id = asset.id
              AND \(locationClauses.joined(separator: "\n              AND "))
        )
        """
    }

    /// Recycle lifecycle state is authoritative for browse visibility.
    ///
    /// Photos reconciliation can legitimately change a recycled asset's
    /// `availability` from `recycled` to `missing` after PhotoKit stops returning
    /// it. Materializing this uncorrelated subquery once per catalog request keeps
    /// those records out of normal pages across relaunches without relying on an
    /// in-memory hidden-ID set or scanning `recycle_entry` once per asset row.
    private static let nonBrowseableRecycleEntryExclusionSQL = """
    asset.id NOT IN (
        SELECT recycle_entry.asset_id
        FROM recycle_entry
        WHERE recycle_entry.asset_id IS NOT NULL
          AND recycle_entry.state IN (
              'pending', 'recycled', 'restoring', 'purging', 'purged'
          )
    )
    """

    /// A completed Photos reconciliation is authoritative for whether an
    /// Apple Photos asset remains browseable. Keep the catalog row so a later
    /// PhotoKit upsert can restore its stable ImageAll identity, tags, and
    /// favorite state, but do not expose an unresolvable item as a broken tile.
    /// Folder-source `missing` rows remain explicitly queryable for path
    /// diagnostics, while the default availability scope hides them.
    private static let missingPhotosBrowseExclusionSQL = """
    NOT (
        source.kind = 'photos'
        AND asset.availability = 'missing'
    )
    """

    private static let galleryOverviewAssetVisibilitySQL = """
    asset.locator_state = 'current'
      AND asset.availability != 'recycled'
      AND \(missingPhotosBrowseExclusionSQL)
      AND \(nonBrowseableRecycleEntryExclusionSQL)
    """

    private static let galleryOverviewCurrentAssetSampleLimit = 4096

    private static func galleryOverviewEvidenceScope(for assetID: String) -> String {
        """
        (
            (SELECT is_large FROM overview_catalog_size)
            OR \(assetID) IN (SELECT id FROM overview_current_sample)
        )
        """
    }

    // Compact the asset dimensions once. The evidence branches start at their own
    // tables so they can skip looking up assets without matching evidence.
    fileprivate static let galleryOverviewSQL = """
    WITH overview_asset AS NOT MATERIALIZED (
        SELECT
            source.rowid AS source_rowid,
            asset.media_kind,
            asset.availability,
            coalesce(asset.media_created_at_ms, asset.media_modified_at_ms) AS media_time_ms
        FROM asset INDEXED BY asset_current_time_idx
        JOIN source ON source.id = asset.source_id
        WHERE \(galleryOverviewAssetVisibilitySQL)
    ),
    dimension_counts AS MATERIALIZED (
        SELECT source_rowid, media_kind, availability,
               media_time_ms IS NULL AS undated,
               CAST(strftime('%Y', media_time_ms / 1000, 'unixepoch') AS INTEGER) AS year,
               COUNT(*) AS item_count
        FROM overview_asset
        GROUP BY source_rowid, media_kind, availability, undated, year
    ),
    overview_current_sample AS MATERIALIZED (
        SELECT id
        FROM asset INDEXED BY asset_current_time_idx
        WHERE locator_state = 'current'
        LIMIT \(galleryOverviewCurrentAssetSampleLimit)
    ),
    overview_catalog_size AS MATERIALIZED (
        -- When the sample reaches the limit, it may omit current assets.
        -- Skip the membership filter in that case.
        SELECT COUNT(*) = \(galleryOverviewCurrentAssetSampleLimit) AS is_large
        FROM overview_current_sample
    ),
    exact_group AS (
        SELECT
            asset.media_kind,
            fingerprint.content_sha256,
            COUNT(*) AS member_count
        FROM asset_similarity_fingerprint AS fingerprint
        CROSS JOIN asset ON asset.id = fingerprint.asset_id AND asset.content_revision = fingerprint.content_revision
        JOIN source ON source.id = asset.source_id
        WHERE \(galleryOverviewAssetVisibilitySQL)
          AND \(galleryOverviewEvidenceScope(for: "fingerprint.asset_id"))
          AND fingerprint.content_digest_origin = 'verifiedOriginalBytes'
          AND fingerprint.content_sha256 IS NOT NULL
        GROUP BY asset.media_kind, fingerprint.content_sha256
    ),
    exact_summary AS (
        SELECT
            media_kind,
            SUM(member_count) AS fingerprint_count,
            SUM(CASE WHEN member_count > 1 THEN member_count - 1 ELSE 0 END)
                AS redundant_count
        FROM exact_group
        GROUP BY media_kind
    ),
    media_summary AS (
        SELECT media_kind, SUM(item_count) AS total_count
        FROM dimension_counts
        GROUP BY media_kind
    ),
    source_counts AS (
        SELECT
            source_rowid,
            SUM(CASE WHEN media_kind = 'image' THEN item_count ELSE 0 END) AS image_count,
            SUM(CASE WHEN media_kind = 'video' THEN item_count ELSE 0 END) AS video_count,
            SUM(item_count) AS total_count
        FROM dimension_counts
        GROUP BY source_rowid
    ),
    source_summary AS (
        SELECT
            source.id AS source_id,
            source.display_name AS source_display_name,
            source.kind AS source_kind,
            source.state AS source_state,
            source_counts.image_count,
            source_counts.video_count,
            source_counts.total_count
        FROM source_counts
        JOIN source ON source.rowid = source_counts.source_rowid
    ),
    source_ranked AS (
        SELECT *, ROW_NUMBER() OVER (
            ORDER BY total_count DESC, source_display_name COLLATE NOCASE, source_id
        ) AS row_position
        FROM source_summary
    ),
    tag_summary AS (
        SELECT
            tag.id AS tag_id,
            tag.name AS tag_name,
            tag.normalized_name,
            SUM(CASE WHEN asset.media_kind = 'image' THEN 1 ELSE 0 END)
                AS image_count,
            SUM(CASE WHEN asset.media_kind = 'video' THEN 1 ELSE 0 END)
                AS video_count,
            COUNT(*) AS total_count
        FROM asset_tag_decision AS decision
        CROSS JOIN asset ON asset.id = decision.asset_id
        JOIN source ON source.id = asset.source_id
        JOIN tag ON tag.id = decision.tag_id
        WHERE \(galleryOverviewAssetVisibilitySQL)
          AND \(galleryOverviewEvidenceScope(for: "decision.asset_id"))
          AND decision.decision = 'accepted'
          AND tag.state = 'active'
        -- The joined tag's name and normalized name are fixed by its primary key.
        GROUP BY tag.id
    ),
    tag_ranked AS (
        SELECT *, ROW_NUMBER() OVER (
            ORDER BY total_count DESC, normalized_name COLLATE BINARY, tag_id
        ) AS row_position
        FROM tag_summary
    ),
    positive_summary AS (
        SELECT
            COUNT(DISTINCT decision.asset_id) AS asset_count,
            COUNT(*) AS decision_count
        FROM asset_tag_decision AS decision
        CROSS JOIN asset ON asset.id = decision.asset_id
        JOIN source ON source.id = asset.source_id
        JOIN tag ON tag.id = decision.tag_id
        WHERE \(galleryOverviewAssetVisibilitySQL)
          AND \(galleryOverviewEvidenceScope(for: "decision.asset_id"))
          AND decision.decision = 'accepted'
          AND tag.state = 'active'
    ),
    year_summary AS (
        SELECT
            year,
            SUM(CASE WHEN media_kind = 'image' THEN item_count ELSE 0 END) AS image_count,
            SUM(CASE WHEN media_kind = 'video' THEN item_count ELSE 0 END) AS video_count
        FROM dimension_counts
        WHERE NOT undated
        GROUP BY year
    ),
    availability_summary AS (
        SELECT
            availability,
            SUM(CASE WHEN media_kind = 'image' THEN item_count ELSE 0 END) AS image_count,
            SUM(CASE WHEN media_kind = 'video' THEN item_count ELSE 0 END) AS video_count
        FROM dimension_counts
        GROUP BY availability
    ),
    favorite_summary AS (
        SELECT asset.media_kind, COUNT(*) AS favorite_count
        FROM asset_favorite_state AS favorite
        CROSS JOIN asset ON asset.id = favorite.asset_id
        JOIN source ON source.id = asset.source_id
        WHERE \(galleryOverviewAssetVisibilitySQL)
          AND \(galleryOverviewEvidenceScope(for: "favorite.asset_id"))
          AND favorite.desired_value = 1
        GROUP BY asset.media_kind
    )
    SELECT
        0 AS section_order,
        CASE media_kind WHEN 'image' THEN 0 ELSE 1 END AS position,
        'media' AS section,
        media_kind AS key1,
        NULL AS text1,
        NULL AS text2,
        NULL AS text3,
        total_count AS value1,
        NULL AS value2,
        NULL AS value3
    FROM media_summary
    UNION ALL
    SELECT
        1,
        CASE media_kind WHEN 'image' THEN 0 ELSE 1 END,
        'exact', media_kind, NULL, NULL, NULL,
        fingerprint_count, redundant_count, NULL
    FROM exact_summary
    UNION ALL
    SELECT
        2, row_position, 'source', source_id,
        source_display_name, source_kind, source_state,
        image_count, video_count, NULL
    FROM source_ranked
    UNION ALL
    SELECT
        3, row_position, 'tag', tag_id,
        tag_name, NULL, NULL,
        image_count, video_count, NULL
    FROM tag_ranked
    WHERE row_position <= 12
    UNION ALL
    SELECT
        4, 0, 'positive', NULL, NULL, NULL, NULL,
        asset_count, decision_count, NULL
    FROM positive_summary
    UNION ALL
    SELECT
        5, year, 'year', NULL, NULL, NULL, NULL,
        year, image_count, video_count
    FROM year_summary
    UNION ALL
    SELECT
        6, 0, 'undated', NULL, NULL, NULL, NULL,
        COALESCE(SUM(item_count), 0), NULL, NULL
    FROM dimension_counts
    WHERE undated
    UNION ALL
    SELECT
        7,
        CASE availability
            WHEN 'available' THEN 0
            WHEN 'missing' THEN 1
            WHEN 'unreadable' THEN 2
            WHEN 'unsupported' THEN 3
            ELSE 4
        END,
        'availability', availability, NULL, NULL, NULL,
        image_count, video_count, NULL
    FROM availability_summary
    UNION ALL
    SELECT
        8,
        CASE media_kind WHEN 'image' THEN 0 ELSE 1 END,
        'favorite', media_kind, NULL, NULL, NULL,
        favorite_count, NULL, NULL
    FROM favorite_summary
    ORDER BY section_order, position
    """
}

/// Keeps one value derived from a single read transaction. SQLite's data
/// version is meaningful only on that reader and within its snapshot.
final class CatalogReadSnapshotCache<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private weak var reader: Database?
    private var cached: (version: Int64, value: Value)?
    private var confirmedWriterVersion: GalleryOverviewWriterVersion.Revision?

    func fetch(
        from pool: DatabasePool,
        matching: (Value) -> Bool = { _ in true },
        load: (Database) throws -> Value
    ) throws -> Value {
        try lock.withLock {
            try pool.read { db in
                try fetchLocked(from: db, matching: matching, load: load)
            }
        }
    }

    func fetch(from db: Database, matching: (Value) -> Bool, load: (Database) throws -> Value) throws -> Value {
        try lock.withLock {
            try fetchLocked(from: db, matching: matching, load: load)
        }
    }

    /// Reuses a version already read on this connection in this transaction.
    func fetch(from db: Database, version: Int64?, matching: (Value) -> Bool, load: (Database) throws -> Value) throws -> Value {
        try lock.withLock {
            try fetchLocked(from: db, version: version, matching: matching, load: load)
        }
    }

    fileprivate func fetch(
        from pool: DatabasePool,
        checking writerVersion: GalleryOverviewWriterVersion,
        load: (Database) throws -> Value
    ) throws -> Value {
        try lock.withLock {
            let observedReader = try cached.map { _ in
                try pool.read { db in (db, try Self.readVersion(on: db)) }
            }
            if let cached, let (db, version) = observedReader, reader === db, version == cached.version {
                return cached.value
            }

            let before = writerVersion.probe(pool)
            if let before, before == confirmedWriterVersion, let previous = cached,
               let (db, version) = observedReader, let version {
                // The snapshot still represents the writer's verified state.
                // This reader's snapshot was established between the original
                // load and this verification, with no relevant commit between.
                reader = db
                cached = (version, previous.value)
                return previous.value
            }

            let value = try pool.read { db in
                try fetchLocked(from: db, matching: { _ in true }, load: load)
            }
            // Attach a writer revision only when it brackets the read snapshot.
            // External writes and relevant local writes both invalidate it.
            if let before, before == writerVersion.probe(pool), cached != nil {
                confirmedWriterVersion = before
            } else {
                confirmedWriterVersion = nil
            }
            return value
        }
    }

    static func readVersion(on db: Database) throws -> Int64? {
        guard db.configuration.readonly, db.isInsideTransaction else { return nil }
        return try Int64.fetchOne(db, sql: "PRAGMA main.data_version")
    }

    private func fetchLocked(from db: Database, matching: (Value) -> Bool, load: (Database) throws -> Value) throws -> Value {
        try fetchLocked(from: db, version: Self.readVersion(on: db), matching: matching, load: load)
    }

    private func fetchLocked(from db: Database, version: Int64?, matching: (Value) -> Bool, load: (Database) throws -> Value) throws -> Value {
        guard let version else {
            reader = nil
            cached = nil
            confirmedWriterVersion = nil
            return try load(db)
        }
        if let cached, reader === db, version == cached.version, matching(cached.value) {
            return cached.value
        }

        let value = try load(db)
        reader = db
        cached = (version, value)
        confirmedWriterVersion = nil
        return value
    }
}

/// Combines this writer's own changes with SQLite's version for other connections.
final class GalleryOverviewWriterVersion: @unchecked Sendable {
    struct Revision: Equatable {
        let connection: UInt64
        let localChanges: Int64
        let externalChanges: Int64
        let schema: Int64
    }

    // Writer-only state.
    private weak var writer: Database?
    private var connection: UInt64 = 0
    private var bookkeepingChanges: Int64 = 0
    private var checkedSchema: Int64?
    private var canIgnoreBookkeeping = false

    private let probeLock = NSLock()
    private var probePending = false

    /// Call on the writer immediately after a single statement whose direct
    /// row changes are outside the overview query. Trigger and foreign-key
    /// writes are included in total_changes, so they still invalidate it.
    func recordBookkeepingChanges(on db: Database) {
        identifyWriter(db)
        bookkeepingChanges += Int64(db.changesCount)
    }

    func probe(_ pool: DatabasePool) -> Revision? {
        // A lengthy write must not block a read that can use the normal snapshot.
        // Keep at most one probe queued per overview, including after a timeout.
        guard probeLock.withLock({
            guard !probePending else { return false }
            probePending = true
            return true
        }) else { return nil }

        let response = ProbeResponse()
        pool.asyncWriteWithoutTransaction { [self] db in
            let result = try? readRevision(on: db)
            probeLock.withLock { probePending = false }
            response.finish(result)
        }
        return response.wait()
    }

    private func readRevision(on db: Database) throws -> Revision? {
        guard db.sqliteConnection != nil, !db.configuration.readonly, !db.isInsideTransaction,
              let externalChanges = try Int64.fetchOne(db, sql: "PRAGMA main.data_version"),
              let schema = try Int64.fetchOne(db, sql: "PRAGMA main.schema_version")
        else { return nil }

        identifyWriter(db)
        if checkedSchema != schema {
            let region = try db.makeStatement(sql: GRDBAssetCatalogQueryRepository.galleryOverviewSQL).databaseRegion
            canIgnoreBookkeeping = !region.isModified(byEventsOfKind: .insert(tableName: "derived_image_cache_entry"))
                && !region.isModified(byEventsOfKind: .insert(tableName: "job"))
            checkedSchema = schema
        }
        guard canIgnoreBookkeeping,
              let totalChanges = try Int64.fetchOne(db, sql: "SELECT total_changes()"),
              totalChanges >= bookkeepingChanges
        else { return nil }
        return Revision(connection: connection, localChanges: totalChanges - bookkeepingChanges,
                        externalChanges: externalChanges, schema: schema)
    }

    private func identifyWriter(_ db: Database) {
        guard writer !== db else { return }
        writer = db
        connection &+= 1
        bookkeepingChanges = 0
        checkedSchema = nil
    }

    private final class ProbeResponse: @unchecked Sendable {
        private let ready = DispatchSemaphore(value: 0)
        private var revision: Revision?

        func finish(_ revision: Revision?) {
            self.revision = revision
            ready.signal()
        }

        func wait() -> Revision? {
            // The semaphore publishes the result. A timed-out caller never
            // accesses it, even if the writer finishes the probe afterwards.
            guard ready.wait(timeout: .now() + .milliseconds(1)) == .success else { return nil }
            return revision
        }
    }
}

private extension Row {
    func intValue(named name: String) -> Int {
        if let value = self[name] as Int? {
            return value
        }
        if let value = self[name] as Int64? {
            return Int(value)
        }
        return 0
    }
}
