import CryptoKit
import GRDB
import XCTest
@testable import ImageAll

final class AssetCatalogQueryTests: XCTestCase {
    func testFavoritesPageUsesDesiredStateAcrossSparseAndDenseIndex() throws {
        let fixture = try CatalogQueryTestSupport.openScaleDatabase(at: makeTempDatabaseURL(), assetCount: 512)
        let id = CatalogQueryTestSupport.scaleAssetID
        try fixture.database.pool.write { db in
            for index in [0, 1, 2, 4, 8] {
                try db.execute(sql: """
                    INSERT INTO asset_favorite_state (
                        asset_id, desired_value, photos_observed_value, sync_status, requested_at_ms, updated_at_ms
                    ) VALUES (?, ?, 1, 'pending', 1, 1)
                    """, arguments: [id(index).uuidString.lowercased(), index != 1])
            }
            try db.execute(sql: "UPDATE asset SET availability = 'missing' WHERE id = ?",
                           arguments: [id(4).uuidString.lowercased()])
            try db.execute(sql: """
                INSERT INTO file_fingerprint (asset_id, size_bytes, modified_at_ns) VALUES (?, 20, 1), (?, 500, 1)
                """, arguments: [id(0).uuidString.lowercased(), id(8).uuidString.lowercased()])
        }

        func checkPages(sort: AssetPageSort, expected: [Int]) throws -> [AssetPageResult] {
            let filter = AssetPageFilter(mediaKinds: [.image], favorite: .favorited)
            let first = try fixture.query.fetchAssetPage(.init(filter: filter, sort: sort, cursor: nil, limit: 2))
            XCTAssertEqual(first.items.map(\.assetID), expected.prefix(2).map(id))
            let cursor = try XCTUnwrap(first.nextCursor)
            let second = try fixture.query.fetchAssetPage(.init(filter: filter, sort: sort, cursor: cursor, limit: 2))
            XCTAssertEqual(second.items.map(\.assetID), expected.dropFirst(2).map(id))
            XCTAssertNil(second.nextCursor)
            return [first, second]
        }
        let sparseByDate = try checkPages(sort: .newest, expected: [8, 2, 0])
        let sparseBySize = try checkPages(sort: .fileSizeLargest, expected: [8, 0, 2])

        // Observed favorites can remain ahead of a pending deselection. Keep those
        // entries outside the results when they fill the bounded index probe.
        try fixture.database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO asset_favorite_state (
                    asset_id, desired_value, photos_observed_value, sync_status, requested_at_ms, updated_at_ms
                )
                SELECT id, 0, 1, 'pending', 1, 1 FROM asset WHERE id > ?
                """, arguments: [id(8).uuidString.lowercased()])
        }
        XCTAssertEqual(try checkPages(sort: .newest, expected: [8, 2, 0]), sparseByDate)
        XCTAssertEqual(try checkPages(sort: .fileSizeLargest, expected: [8, 0, 2]), sparseBySize)
    }

    func testVideoDurationOrientationAndNumericSortsHaveStableNullLastPages() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let ids = [fixture.ids.assetNewest, fixture.ids.assetMiddle, fixture.ids.assetOldest, fixture.ids.assetNoTime]
        let durations: [Int64?] = [59_999, 60_000, 600_000, nil]
        let sizes: [Int64?] = [100, 100, 200, nil]
        let widths: [Int?] = [640, 480, 640, nil]
        let heights: [Int?] = [480, 640, 640, nil]
        try fixture.database.pool.write { db in
            for (index, id) in ids.enumerated() {
                try db.execute(sql: "UPDATE asset SET media_kind = 'video', media_type = 'public.mpeg-4', duration_ms = ?, width = ?, height = ?, availability = 'available' WHERE id = ?",
                               arguments: [durations[index], widths[index], heights[index], id.uuidString.lowercased()])
                try db.execute(sql: "DELETE FROM file_fingerprint WHERE asset_id = ?", arguments: [id.uuidString.lowercased()])
                if let size = sizes[index] {
                    try db.execute(sql: "INSERT INTO file_fingerprint(asset_id, size_bytes, modified_at_ns) VALUES (?, ?, 1)", arguments: [id.uuidString.lowercased(), size])
                }
            }
        }
        func page(_ filter: AssetPageFilter, sort: AssetPageSort = .durationShortest, cursor: AssetPageCursor? = nil, limit: Int = 100) throws -> AssetPageResult {
            try fixture.query.fetchAssetPage(AssetPageRequest(filter: filter, sort: sort, cursor: cursor, limit: limit))
        }
        let base = AssetPageFilter(mediaKinds: [.video])
        XCTAssertEqual(try Set(fixture.query.fetchAssetIDs(matching: base)), Set(ids))
        XCTAssertEqual(try page(AssetPageFilter(mediaKinds: [.video], videoDuration: .underMinute)).items.map(\.assetID), [ids[0]])
        XCTAssertEqual(try page(AssetPageFilter(mediaKinds: [.video], videoDuration: .oneToTenMinutes)).items.map(\.assetID), [ids[1]])
        XCTAssertEqual(try page(AssetPageFilter(mediaKinds: [.video], videoDuration: .tenMinutesOrMore)).items.map(\.assetID), [ids[2]])
        XCTAssertEqual(try page(AssetPageFilter(mediaKinds: [.video], videoOrientation: .square)).items.map(\.assetID), [ids[2]])
        XCTAssertEqual(try page(AssetPageFilter(mediaKinds: [.video], videoOrientation: .portrait)).items.map(\.assetID), [ids[1]])
        XCTAssertEqual(try page(AssetPageFilter(mediaKinds: [.video], videoOrientation: .landscape)).items.map(\.assetID), [ids[0]])
        XCTAssertTrue(try page(AssetPageFilter(mediaKinds: [.image], videoDuration: .underMinute)).items.isEmpty)
        let ascendingTie = [ids[0], ids[1]].sorted { $0.uuidString < $1.uuidString }
        let expected: [(AssetPageSort, [UUID])] = [
            (.durationShortest, ids), (.durationLongest, [ids[2], ids[1], ids[0], ids[3]]),
            (.fileSizeSmallest, ascendingTie + [ids[2], ids[3]]),
            (.fileSizeLargest, [ids[2]] + ascendingTie.reversed() + [ids[3]])
        ]
        for (sort, expectedIDs) in expected {
            XCTAssertEqual(try page(base, sort: sort).items.map(\.assetID), expectedIDs)
            var collected: [UUID] = []
            var cursor: AssetPageCursor?
            repeat {
                let next = try page(base, sort: sort, cursor: cursor, limit: 1)
                collected += next.items.map(\.assetID)
                cursor = next.nextCursor
                XCTAssertLessThanOrEqual(collected.count, ids.count)
            } while cursor != nil && collected.count <= ids.count
            XCTAssertEqual(collected, expectedIDs)
        }
        let first = try page(base, sort: .durationShortest, limit: 1)
        XCTAssertThrowsError(try page(base, sort: .fileSizeSmallest, cursor: first.nextCursor))
        XCTAssertTrue(try page(AssetPageFilter(mediaKinds: [.image])).items.allSatisfy { $0.mediaKind == .image })
    }

    func testLargeSizePagesUseVisibleKeysAndPreserveTiesAndUnknowns() throws {
        let fixture = try CatalogQueryTestSupport.openScaleDatabase(at: makeTempDatabaseURL(), assetCount: 66_000)
        defer { try? CatalogDatabase.closePool(fixture.database.pool) }
        try fixture.database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO file_fingerprint (asset_id, size_bytes, modified_at_ns)
                SELECT id, (rowid - 1) / 4, 1 FROM asset
                WHERE locator_kind = 'file' ORDER BY rowid
                """)
            try db.execute(sql: "UPDATE asset SET availability = 'missing' WHERE rowid > 65000")
        }
        let bounded = CatalogSQLStatementCounter()
        try fixture.database.pool.read { db in
            db.trace { event in
                if case let .statement(statement) = event,
                   statement.sql.contains("AND (page_fingerprint.size_bytes, page_fingerprint.asset_id) >=") {
                    bounded.increment()
                }
            }
        }
        let id = CatalogQueryTestSupport.scaleAssetID
        let first = try fixture.query.fetchAssetPage(.init(filter: .init(), sort: .fileSizeLargest, cursor: nil, limit: 101))
        XCTAssertEqual(first.items.map(\.assetID), stride(from: 64_998, through: 64_798, by: -2).map(id))
        let cursor = try XCTUnwrap(first.nextCursor)
        XCTAssertEqual(cursor.payload, .numericSort(emptyMarker: 0, value: 16_199, assetID: id(64_798)))
        let next = try fixture.query.fetchAssetPage(.init(filter: .init(), sort: .fileSizeLargest, cursor: cursor, limit: 10))
        XCTAssertEqual(next.items.map(\.assetID), stride(from: 64_796, through: 64_778, by: -2).map(id))
        XCTAssertEqual(bounded.value, 2)

        // One known-size asset remains after this cursor. An underfilled sample
        // must leave that asset in the result before the unknown-size segment.
        let nearEnd = AssetPageCursor(sort: .fileSizeSmallest, payload: .numericSort(
            emptyMarker: 0, value: 16_249, assetID: id(64_996)
        ))
        let tail = try fixture.query.fetchAssetPage(.init(filter: .init(), sort: .fileSizeSmallest, cursor: nearEnd, limit: 5))
        XCTAssertEqual(tail.items.map(\.assetID), [64_998, 1, 3, 5, 7].map(id))
        XCTAssertEqual(tail.nextCursor?.payload, .numericSort(emptyMarker: 1, value: nil, assetID: id(7)))

        // Native photo browsing sends an empty string. Check both sides of
        // the known/unknown boundary against the same all-image fixture.
        for text in ["", " \u{3000}"] {
            let filter = AssetPageFilter(mediaKinds: [.image], searchText: text)
            let crossing = try fixture.query.fetchAssetPage(.init(
                filter: filter, sort: .fileSizeSmallest, cursor: nearEnd, limit: 5
            ))
            XCTAssertEqual(crossing, tail)
            let unknown = try fixture.query.fetchAssetPage(.init(
                filter: filter, sort: .fileSizeSmallest, cursor: crossing.nextCursor, limit: 5
            ))
            XCTAssertEqual(unknown.items.map(\.assetID), [9, 11, 13, 15, 17].map(id))
        }
    }

    func testSourceFolderPagesLoadOnlyDirectChildrenWithinLimit() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let sourceID = fixture.ids.sourceA
        try fixture.database.pool.write { db in
            for index in 0 ..< 150 {
                let name = String(format: "folder-%03d", index)
                try db.execute(
                    sql: """
                    INSERT INTO source_folder (
                        source_id, relative_path, parent_relative_path, name
                    ) VALUES (?, ?, NULL, ?)
                    """,
                    arguments: [sourceID.uuidString.lowercased(), name, name]
                )
            }
            try db.execute(
                sql: """
                INSERT INTO source_folder (
                    source_id, relative_path, parent_relative_path, name
                ) VALUES (?, 'folder-000/nested', 'folder-000', 'nested')
                """,
                arguments: [sourceID.uuidString.lowercased()]
            )
        }

        let firstPage = try fixture.query.fetchSourceFolderPage(
            sourceID: sourceID,
            parentRelativePath: nil,
            offset: 0,
            limit: 100
        )
        XCTAssertEqual(firstPage.folders.count, 100)
        XCTAssertEqual(firstPage.folders.first?.relativePath, "folder-000")
        XCTAssertEqual(firstPage.folders.last?.relativePath, "folder-099")
        XCTAssertEqual(firstPage.totalCount, 150)
        XCTAssertEqual(firstPage.nextOffset, 100)

        let secondPage = try fixture.query.fetchSourceFolderPage(
            sourceID: sourceID,
            parentRelativePath: nil,
            offset: try XCTUnwrap(firstPage.nextOffset),
            limit: 100
        )
        XCTAssertEqual(secondPage.folders.count, 50)
        XCTAssertEqual(secondPage.folders.first?.relativePath, "folder-100")
        XCTAssertNil(secondPage.nextOffset)

        let nestedPage = try fixture.query.fetchSourceFolderPage(
            sourceID: sourceID,
            parentRelativePath: "folder-000",
            offset: 0,
            limit: 100
        )
        XCTAssertEqual(nestedPage.folders.map(\.relativePath), ["folder-000/nested"])
        XCTAssertEqual(nestedPage.totalCount, 1)
        XCTAssertTrue(
            try fixture.query.sourceFolderExists(
                AssetFolderScope(sourceID: sourceID, relativePath: "folder-000/nested")
            )
        )
        XCTAssertFalse(
            try fixture.query.sourceFolderExists(
                AssetFolderScope(sourceID: sourceID, relativePath: "folder-000/missing")
            )
        )
    }

    func testSourceFolderSearchFindsUnloadedDescendantsWithoutWildcardExpansion() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let sourceID = fixture.ids.sourceA
        try fixture.database.pool.write { db in
            for index in 0 ..< 1_000 {
                let parent = String(format: "bucket-%04d", index)
                let child = "\(parent)/nested"
                try db.execute(
                    sql: """
                    INSERT INTO source_folder (
                        source_id, relative_path, parent_relative_path, name
                    ) VALUES
                        (?, ?, NULL, ?),
                        (?, ?, ?, 'nested')
                    """,
                    arguments: [
                        sourceID.uuidString.lowercased(), parent, parent,
                        sourceID.uuidString.lowercased(), child, parent,
                    ]
                )
            }
            try db.execute(
                sql: """
                INSERT INTO source_folder (
                    source_id, relative_path, parent_relative_path, name
                ) VALUES (?, 'literal%_folder', NULL, 'literal%_folder')
                """,
                arguments: [sourceID.uuidString.lowercased()]
            )
        }

        let exact = try fixture.query.searchSourceFolders(
            sourceID: sourceID,
            text: "bucket-0731",
            limit: 50
        )
        XCTAssertEqual(
            exact.folders.map(\.relativePath),
            ["bucket-0731", "bucket-0731/nested"]
        )
        XCTAssertEqual(exact.totalCount, 2)

        let literal = try fixture.query.searchSourceFolders(
            sourceID: sourceID,
            text: "%_",
            limit: 50
        )
        XCTAssertEqual(literal.folders.map(\.relativePath), ["literal%_folder"])
    }

    func testTenThousandSiblingFoldersStillReturnOnlyOneBoundedPage() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let sourceID = fixture.ids.sourceA
        try fixture.database.pool.write { db in
            for index in 0 ..< 10_000 {
                let name = String(format: "wide-%05d", index)
                try db.execute(
                    sql: """
                    INSERT INTO source_folder (
                        source_id, relative_path, parent_relative_path, name
                    ) VALUES (?, ?, NULL, ?)
                    """,
                    arguments: [sourceID.uuidString.lowercased(), name, name]
                )
            }
        }

        let startedAt = ContinuousClock.now
        let page = try fixture.query.fetchSourceFolderPage(
            sourceID: sourceID,
            parentRelativePath: nil,
            offset: 0,
            limit: 100
        )
        let elapsed = ContinuousClock.now - startedAt

        XCTAssertEqual(page.folders.count, 100)
        XCTAssertEqual(page.totalCount, 10_000)
        XCTAssertEqual(page.nextOffset, 100)
        XCTAssertLessThan(elapsed, .seconds(1))
    }

    func testBroadAssetPagesFollowTheRequestedSortIndex() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        var statements: [String] = []
        try fixture.database.pool.read { db in
            db.trace { event in
                guard case let .statement(statement) = event else { return }
                let sql = statement.sql
                if sql.contains("FROM asset") && sql.contains("ORDER BY") {
                    statements.append(sql)
                }
            }
        }
        defer {
            try? fixture.database.pool.read { db in
                db.trace(options: [])
            }
        }

        for sort in [
            AssetPageSort.newest,
            .oldest,
            .embeddedTimeNewest,
            .embeddedTimeOldest,
            .fileModifiedNewest,
            .fileModifiedOldest,
            .fileNameAscending,
        ] {
            _ = try fixture.query.fetchAssetPage(
                AssetPageRequest(
                    filter: AssetPageFilter(),
                    sort: sort,
                    cursor: nil,
                    limit: 100
                )
            )
        }

        XCTAssertEqual(statements.count, 7)
        XCTAssertTrue(statements[0].contains("INDEXED BY asset_current_time_desc_idx"))
        XCTAssertTrue(statements[1].contains("INDEXED BY asset_current_time_idx"))
        XCTAssertTrue(statements[2].contains("INDEXED BY asset_current_embedded_time_desc_idx"))
        XCTAssertTrue(statements[3].contains("INDEXED BY asset_current_embedded_time_idx"))
        XCTAssertTrue(statements[4].contains("INDEXED BY asset_current_file_modified_time_desc_idx"))
        XCTAssertTrue(statements[5].contains("INDEXED BY asset_current_file_modified_time_idx"))
        XCTAssertTrue(statements[6].contains("INDEXED BY asset_current_file_name_all_idx"))
    }

    func testGalleryOverviewExecutesAsOneAggregateStatement() throws {
        let fixture = try CatalogQueryTestSupport.openGalleryOverviewDatabase()
        let counter = CatalogSQLStatementCounter()
        try fixture.database.pool.read { db in
            db.trace { event in
                guard case let .statement(statement) = event else { return }
                let sql = statement.sql.uppercased()
                if sql.hasPrefix("SELECT") || sql.hasPrefix("WITH") {
                    counter.increment()
                }
            }
        }
        defer {
            try? fixture.database.pool.read { db in
                db.trace(options: [])
            }
        }

        let original = try fixture.query.fetchGalleryOverview()
        XCTAssertEqual(counter.value, 1)
        XCTAssertEqual(try fixture.query.fetchGalleryOverview(), original)
        XCTAssertEqual(counter.value, 1)

        enum TestFailure: Error { case rollback }
        XCTAssertThrowsError(try fixture.database.pool.write { db in
            try db.execute(sql: "UPDATE source SET display_name = 'Rolled back' WHERE kind = 'folder'")
            throw TestFailure.rollback
        })
        XCTAssertEqual(try fixture.query.fetchGalleryOverview(), original)

        // A commit from another pool must invalidate the same reader's result.
        let writer = try DatabaseQueue(path: fixture.database.pool.path)
        try writer.write { db in
            try db.execute(sql: "UPDATE source SET display_name = 'Renamed' WHERE kind = 'folder'")
        }
        let updated = try fixture.query.fetchGalleryOverview()
        XCTAssertNotEqual(updated, original)
        XCTAssertTrue(updated.sources.contains { $0.displayName == "Renamed" })
        XCTAssertEqual(counter.value, 2)
        XCTAssertEqual(try fixture.query.fetchGalleryOverview(), updated)
        XCTAssertEqual(counter.value, 2)

        try writer.write { db in
            try db.execute(sql: "UPDATE source SET display_name = 'Pinned' WHERE kind = 'folder'")
        }
        let racingReads = CatalogSQLStatementCounter()
        try fixture.database.pool.read { db in
            db.trace { event in
                guard case let .statement(statement) = event,
                      statement.sql.uppercased().hasPrefix("WITH OVERVIEW_ASSET")
                else { return }
                racingReads.increment()
                if racingReads.value == 1 {
                    do {
                        try writer.write { writerDB in
                            try writerDB.execute(sql: "UPDATE source SET display_name = 'Committed during read' WHERE kind = 'folder'")
                        }
                    } catch {
                        XCTFail("Concurrent commit failed: \(error)")
                    }
                }
            }
        }
        let pinned = try fixture.query.fetchGalleryOverview()
        XCTAssertTrue(pinned.sources.contains { $0.displayName == "Pinned" })
        DispatchQueue.concurrentPerform(iterations: 6) { _ in
            do {
                let latest = try fixture.query.fetchGalleryOverview()
                XCTAssertTrue(latest.sources.contains { $0.displayName == "Committed during read" })
            } catch {
                XCTFail("Concurrent read failed: \(error)")
            }
        }
        XCTAssertEqual(racingReads.value, 2)

        try writer.write { db in
            try db.execute(sql: "UPDATE source SET display_name = 'Reopened' WHERE kind = 'folder'")
        }
        fixture.database.pool.invalidateReadOnlyConnections()
        let reopened = try fixture.query.fetchGalleryOverview()
        XCTAssertTrue(reopened.sources.contains { $0.displayName == "Reopened" })
        try fixture.database.pool.close()
        XCTAssertThrowsError(try fixture.query.fetchGalleryOverview())
    }

    func testGalleryOverviewTracksChangesDuringThumbnailBookkeeping() throws {
        let fixture = try CatalogQueryTestSupport.openGalleryOverviewDatabase()
        let cacheID = UUID()
        let derived = GRDBDerivedImageCacheRepository(database: fixture.database)
        try fixture.database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO derived_image_cache_entry (
                    id, asset_id, content_revision, representation_version, variant,
                    storage_format, pixel_width, pixel_height, byte_size, encoded_sha256,
                    created_at_ms, last_accessed_at_ms
                ) VALUES (?, '42000000-0000-4000-8000-000000000001',
                    1, 1, 'gridSmall', 'jpeg', 256, 256, 8192, zeroblob(32), 1, 1)
                """, arguments: [cacheID.uuidString.lowercased()])
        }
        let original = try fixture.query.fetchGalleryOverview()
        try derived.touchEntry(id: cacheID, accessedAtMs: 2)
        XCTAssertEqual(try fixture.query.fetchGalleryOverview(), original)

        try fixture.database.pool.write { db in
            try db.execute(sql: "UPDATE source SET display_name = 'Local rename' WHERE kind = 'folder'")
        }
        let updated = try fixture.query.fetchGalleryOverview()
        XCTAssertTrue(updated.sources.contains { $0.displayName == "Local rename" })
        XCTAssertEqual(updated, try GRDBAssetCatalogQueryRepository(database: fixture.database).fetchGalleryOverview())

        try fixture.database.pool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER test_thumbnail_touch_source_change
                AFTER UPDATE OF last_accessed_at_ms ON derived_image_cache_entry
                BEGIN
                    UPDATE source SET display_name = 'Changed by trigger' WHERE kind = 'folder';
                END
                """)
        }
        XCTAssertEqual(try fixture.query.fetchGalleryOverview(), updated)
        try derived.touchEntry(id: cacheID, accessedAtMs: 3)
        let changed = try fixture.query.fetchGalleryOverview()
        XCTAssertTrue(changed.sources.contains { $0.displayName == "Changed by trigger" })
        XCTAssertEqual(changed, try GRDBAssetCatalogQueryRepository(database: fixture.database).fetchGalleryOverview())
    }

    func testGalleryOverviewAggregatesExactUniqueSourcesPositiveTagsAndYears() throws {
        let fixture = try CatalogQueryTestSupport.openGalleryOverviewDatabase()

        let overview = try fixture.query.fetchGalleryOverview()

        XCTAssertEqual(overview.totalCount, 6)
        XCTAssertEqual(
            overview.summary(for: .image),
            GalleryOverviewMediaSummary(
                mediaKind: .image,
                totalCount: 4,
                exactUniqueCount: 3,
                exactRedundantCount: 1,
                exactFingerprintCount: 3
            )
        )
        XCTAssertEqual(
            overview.summary(for: .video),
            GalleryOverviewMediaSummary(
                mediaKind: .video,
                totalCount: 2,
                exactUniqueCount: 2,
                exactRedundantCount: 0,
                exactFingerprintCount: 0
            )
        )
        XCTAssertEqual(overview.exactUniqueCount, 5)
        XCTAssertEqual(overview.exactRedundantCount, 1)
        XCTAssertEqual(overview.exactFingerprintCount, 3)

        XCTAssertEqual(overview.sources.map(\.displayName), ["相机归档", "Apple Photos"])
        XCTAssertEqual(overview.sources.map(\.imageCount), [3, 1])
        XCTAssertEqual(overview.sources.map(\.videoCount), [1, 1])

        XCTAssertEqual(overview.positiveTags.map(\.displayName), ["家人", "旅行"])
        XCTAssertEqual(overview.positiveTags.map(\.imageCount), [2, 1])
        XCTAssertEqual(overview.positiveTags.map(\.videoCount), [1, 1])
        XCTAssertEqual(overview.positiveLabeledAssetCount, 5)
        XCTAssertEqual(overview.acceptedDecisionCount, 5)

        XCTAssertEqual(
            overview.years,
            [
                GalleryOverviewYearSummary(year: 2023, imageCount: 1, videoCount: 0),
                GalleryOverviewYearSummary(year: 2024, imageCount: 2, videoCount: 2),
            ]
        )
        XCTAssertEqual(overview.undatedCount, 1)
        XCTAssertEqual(
            overview.availability,
            [
                GalleryOverviewAvailabilitySummary(
                    availability: .available,
                    imageCount: 3,
                    videoCount: 2
                ),
                GalleryOverviewAvailabilitySummary(
                    availability: .missing,
                    imageCount: 1,
                    videoCount: 0
                ),
            ]
        )
    }

    func testGalleryOverviewKeepsHundredThousandAssetTotalsAndEvidenceCoverageExact() throws {
        let databaseURL = try makeTempDatabaseURL()
        let fixture = try CatalogQueryTestSupport.openScaleDatabase(
            at: databaseURL,
            assetCount: 100_000
        )

        let overview = try fixture.query.fetchGalleryOverview()

        XCTAssertEqual(overview.totalCount, 100_000)
        XCTAssertEqual(overview.summary(for: .image).totalCount, 100_000)
        XCTAssertEqual(overview.summary(for: .image).exactUniqueCount, 100_000)
        XCTAssertEqual(overview.exactFingerprintCount, 0)
        XCTAssertEqual(overview.exactRedundantCount, 0)
        XCTAssertEqual(overview.sources.count, 2)
        XCTAssertEqual(overview.sources.map(\.totalCount).sorted(), [50_000, 50_000])
        XCTAssertEqual(
            overview.positiveLabeledAssetCount,
            CatalogQueryTestSupport.scaleDecisionCount(assetCount: 100_000)
        )
        XCTAssertEqual(overview.positiveTags.map(\.totalCount), [10_000])

        if ProcessInfo.processInfo.environment["IMAGEALL_MEASURE_GALLERY_OVERVIEW"] == "1" {
            var firstReads: [Duration] = []
            var repeatedReads: [Duration] = []
            for _ in 0..<30 {
                let query = GRDBAssetCatalogQueryRepository(database: fixture.database)
                let start = ContinuousClock.now
                let computed = try query.fetchGalleryOverview()
                firstReads.append(ContinuousClock.now - start)
                let repeatStart = ContinuousClock.now
                let repeated = try query.fetchGalleryOverview()
                repeatedReads.append(ContinuousClock.now - repeatStart)
                XCTAssertEqual(computed, overview)
                XCTAssertEqual(repeated, overview)
            }
            print("gallery_overview rows=100000 first_reads=\(firstReads) repeated_reads=\(repeatedReads)")
        }
    }

    func testNativeWindowMatchesPublicPaginationThroughBatchAndFilterBoundaries() throws {
        let fixture = try CatalogQueryTestSupport.openScaleDatabase(at: makeTempDatabaseURL(), assetCount: 1_024)
        let first = try fixture.query.fetchAssetPage(
            .init(filter: AssetPageFilter(), sort: .fileNameAscending, cursor: nil, limit: 1)
        )
        let prefix = String(try XCTUnwrap(first.items.first?.fileName).prefix(2))
        let scenarios: [(AssetPageSort, AssetPageFilter, Int)] = [
            (.newest, .init(), 803),
            (.fileNameAscending, .init(searchText: prefix), 810),
            (.fileSizeLargest, .init(), 1_200),
            (.oldest, .init(searchText: "missing-content-name"), 200),
        ]
        for (sort, filter, depth) in scenarios {
            var items: [AssetGridItemProjection] = []
            var cursor: AssetPageCursor?
            repeat {
                let page = try fixture.query.fetchAssetPage(.init(
                    filter: filter, sort: sort, cursor: cursor,
                    limit: GRDBAssetCatalogQueryRepository.nativePageSize
                ))
                items.append(contentsOf: page.items)
                cursor = page.nextCursor
            } while cursor != nil && items.count < depth
            let window = try fixture.query.fetchNativeAssetWindow(filter: filter, sort: sort, minimumItemCount: depth)
            XCTAssertEqual(window, AssetPageResult(items: items, nextCursor: cursor), "\(sort), depth \(depth)")
            if let cursor = window.nextCursor {
                let following = try fixture.query.fetchAssetPage(.init(filter: filter, sort: sort, cursor: cursor, limit: 1))
                XCTAssertTrue(following.items.allSatisfy { next in !window.items.contains { $0.assetID == next.assetID } })
            }
        }
    }

    func testInvalidPageLimitIsRejected() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        for invalid in [0, 201] {
            XCTAssertThrowsError(
                try fixture.query.fetchAssetPage(
                    AssetPageRequest(
                        filter: AssetPageFilter(),
                        sort: .newest,
                        cursor: nil,
                        limit: invalid
                    )
                )
            ) { error in
                XCTAssertEqual(error as? CatalogQueryError, .invalidPageLimit)
            }
        }
    }

    func testHistoricalAssetsAreExcludedFromGrid() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let page = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 50)
        )
        XCTAssertFalse(page.items.contains { $0.assetID == fixture.ids.assetHistorical })
    }

    func testRecycledAssetsAreHiddenByDefaultButRemainExplicitlyQueryable() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        try fixture.database.pool.write { db in
            try db.execute(
                sql: "UPDATE asset SET availability = 'recycled' WHERE id = ?",
                arguments: [fixture.ids.assetNewest.uuidString.lowercased()]
            )
        }

        let defaultPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertFalse(defaultPage.items.contains { $0.assetID == fixture.ids.assetNewest })

        let recyclePage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(availabilities: [.recycled]),
                sort: .newest,
                cursor: nil,
                limit: 200
            )
        )
        XCTAssertEqual(recyclePage.items.map(\.assetID), [fixture.ids.assetNewest])
    }

    func testMissingAssetsAreSoftRemovedFromDefaultBrowseWhileMissingFolderFilesRemainDiagnosable() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        try fixture.database.pool.write { db in
            try db.execute(
                sql: "UPDATE asset SET availability = 'missing' WHERE id = ?",
                arguments: [fixture.ids.assetAuthRequired.uuidString.lowercased()]
            )
        }

        let defaultPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertFalse(defaultPage.items.contains { $0.assetID == fixture.ids.assetAuthRequired })
        XCTAssertFalse(defaultPage.items.contains { $0.assetID == fixture.ids.assetOldest })

        let missingPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(availabilities: [.missing]),
                sort: .newest,
                cursor: nil,
                limit: 200
            )
        )
        XCTAssertFalse(missingPage.items.contains { $0.assetID == fixture.ids.assetAuthRequired })
        XCTAssertTrue(missingPage.items.contains { $0.assetID == fixture.ids.assetOldest })
        XCTAssertThrowsError(
            try fixture.query.fetchInspectorDetail(assetID: fixture.ids.assetAuthRequired)
        ) { error in
            XCTAssertEqual(error as? CatalogQueryError, .notFound)
        }
        XCTAssertNoThrow(try fixture.query.fetchInspectorDetail(assetID: fixture.ids.assetOldest))

        let retainedMissingPhotosCount = try fixture.database.pool.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM asset WHERE id = ? AND availability = 'missing'",
                arguments: [fixture.ids.assetAuthRequired.uuidString.lowercased()]
            ) ?? 0
        }
        XCTAssertEqual(retainedMissingPhotosCount, 1)

        try fixture.database.pool.write { db in
            try db.execute(
                sql: "UPDATE asset SET availability = 'available' WHERE id = ?",
                arguments: [fixture.ids.assetAuthRequired.uuidString.lowercased()]
            )
        }
        let restoredPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertTrue(restoredPage.items.contains { $0.assetID == fixture.ids.assetAuthRequired })
        XCTAssertNoThrow(try fixture.query.fetchInspectorDetail(assetID: fixture.ids.assetAuthRequired))
    }

    func testGalleryOverviewExcludesMissingPhotosAssetsButKeepsMissingFolderAssets() throws {
        let fixture = try CatalogQueryTestSupport.openGalleryOverviewDatabase()
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                UPDATE asset
                SET availability = 'missing'
                WHERE locator_kind = 'photos' AND media_kind = 'image'
                """
            )
        }

        let overview = try fixture.query.fetchGalleryOverview()

        XCTAssertEqual(overview.totalCount, 5)
        XCTAssertEqual(overview.summary(for: .image).totalCount, 3)
        XCTAssertEqual(
            overview.sources.first { $0.kind == .photos },
            GalleryOverviewSourceSummary(
                sourceID: UUID(uuidString: "41000000-0000-4000-8000-000000000002")!,
                displayName: "Apple Photos",
                kind: .photos,
                state: .active,
                imageCount: 0,
                videoCount: 1
            )
        )
        XCTAssertEqual(
            overview.availability.first { $0.availability == .missing },
            GalleryOverviewAvailabilitySummary(
                availability: .missing,
                imageCount: 1,
                videoCount: 0
            )
        )
    }

    func testPhotosRecycleEntryRemainsHiddenAfterReconcileMarksAssetMissingAndRepositoryReloads() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let recycleEntryID = UUID(uuidString: "70000000-0000-4000-8000-000000000001")!
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                UPDATE asset
                SET availability = 'missing', content_revision = content_revision + 1
                WHERE id = ?
                """,
                arguments: [fixture.ids.assetAuthRequired.uuidString.lowercased()]
            )
            try db.execute(
                sql: """
                INSERT INTO recycle_entry (
                    id, asset_id, source_kind, trashed_at_ms, purge_after_ms, state,
                    quarantine_relative_path, original_relative_path, photos_local_identifier,
                    error_code, created_at_ms, updated_at_ms
                ) VALUES (?, ?, 'photos', 1, 2, 'recycled', NULL, ?, ?, NULL, 1, 1)
                """,
                arguments: [
                    recycleEntryID.uuidString.lowercased(),
                    fixture.ids.assetAuthRequired.uuidString.lowercased(),
                    "AUTH-LOCAL-ID",
                    "AUTH-LOCAL-ID",
                ]
            )
        }

        // A fresh repository models reopening ImageAll after Photos reconciliation.
        let reloadedQuery = GRDBAssetCatalogQueryRepository(database: fixture.database)
        let defaultPage = try reloadedQuery.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertFalse(defaultPage.items.contains { $0.assetID == fixture.ids.assetAuthRequired })

        let missingPage = try reloadedQuery.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(availabilities: [.missing]),
                sort: .newest,
                cursor: nil,
                limit: 200
            )
        )
        XCTAssertFalse(missingPage.items.contains { $0.assetID == fixture.ids.assetAuthRequired })
        XCTAssertThrowsError(
            try reloadedQuery.fetchInspectorDetail(assetID: fixture.ids.assetAuthRequired)
        ) { error in
            XCTAssertEqual(error as? CatalogQueryError, .notFound)
        }

        try fixture.database.pool.write { db in
            try db.execute(
                sql: "UPDATE recycle_entry SET state = 'restored' WHERE id = ?",
                arguments: [recycleEntryID.uuidString.lowercased()]
            )
            try db.execute(
                sql: "UPDATE asset SET availability = 'available' WHERE id = ?",
                arguments: [fixture.ids.assetAuthRequired.uuidString.lowercased()]
            )
        }

        let restoredPage = try reloadedQuery.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertTrue(restoredPage.items.contains { $0.assetID == fixture.ids.assetAuthRequired })
        XCTAssertNoThrow(
            try reloadedQuery.fetchInspectorDetail(assetID: fixture.ids.assetAuthRequired)
        )
    }

    func testAllSourceStatesReturnCurrentAssets() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let page = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertTrue(page.items.contains { $0.sourceID == fixture.ids.sourceA && $0.sourceState == .disabled })
        XCTAssertTrue(page.items.contains { $0.sourceID == fixture.ids.sourceB && $0.sourceState == .unavailable })
        XCTAssertTrue(page.items.contains { $0.sourceID == fixture.ids.sourceC && $0.sourceState == .active })
        XCTAssertTrue(page.items.contains { $0.sourceID == fixture.ids.sourceD && $0.sourceState == .authorizationRequired })
    }

    func testDisabledAndUnavailableSourcesStillReturnCurrentAssets() throws {
        try testAllSourceStatesReturnCurrentAssets()
    }

    func testSourceFilterUsesORSemanticsAndExcludesUnselectedSources() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let both = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(sourceIDs: [fixture.ids.sourceA, fixture.ids.sourceB]),
                sort: .newest,
                cursor: nil,
                limit: 200
            )
        )
        XCTAssertTrue(both.items.allSatisfy { $0.sourceID == fixture.ids.sourceA || $0.sourceID == fixture.ids.sourceB })
        XCTAssertTrue(both.items.contains { $0.sourceID == fixture.ids.sourceA })
        XCTAssertTrue(both.items.contains { $0.sourceID == fixture.ids.sourceB })

        let onlyA = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(sourceIDs: [fixture.ids.sourceA]),
                sort: .newest,
                cursor: nil,
                limit: 200
            )
        )
        XCTAssertTrue(onlyA.items.allSatisfy { $0.sourceID == fixture.ids.sourceA })
        XCTAssertFalse(onlyA.items.contains { $0.sourceID == fixture.ids.sourceB })
    }

    func testSourceFilterUsesORSemantics() throws {
        try testSourceFilterUsesORSemanticsAndExcludesUnselectedSources()
    }

    func testFolderScopeReturnsEveryAssetBelowTheSelectedDirectory() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()

        let page = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(
                    folderScope: AssetFolderScope(
                        sourceID: fixture.ids.sourceA,
                        relativePath: "2024"
                    )
                ),
                sort: .fileNameAscending,
                cursor: nil,
                limit: 200
            )
        )

        XCTAssertFalse(page.items.isEmpty)
        XCTAssertTrue(page.items.allSatisfy { item in
            item.sourceID == fixture.ids.sourceA
                && item.relativePath?.hasPrefix("2024/") == true
        })
    }

    func testFolderScopeTreatsPercentUnderscoreAndBackslashAsLiteralPathCharacters() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        try fixture.database.pool.write { db in
            try db.execute(
                sql: "UPDATE asset SET relative_path = ? WHERE id = ?",
                arguments: [
                    "100%_complete/hit.jpg",
                    fixture.ids.assetLiteralWildcard.uuidString.lowercased(),
                ]
            )
            try db.execute(
                sql: "UPDATE asset SET relative_path = ? WHERE id = ?",
                arguments: [
                    "100%_Complete/miss.jpg",
                    fixture.ids.assetDecoyWildcard.uuidString.lowercased(),
                ]
            )
            try db.execute(
                sql: "UPDATE asset SET relative_path = ? WHERE id = ?",
                arguments: [
                    "weird\\segment/hit.jpg",
                    fixture.ids.assetLiteralBackslash.uuidString.lowercased(),
                ]
            )
            try db.execute(
                sql: "UPDATE asset SET relative_path = ? WHERE id = ?",
                arguments: [
                    "weirdsegment/miss.jpg",
                    fixture.ids.assetDecoyBackslash.uuidString.lowercased(),
                ]
            )
        }

        let wildcardPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(
                    folderScope: AssetFolderScope(
                        sourceID: fixture.ids.sourceA,
                        relativePath: "100%_complete"
                    )
                ),
                sort: .newest,
                cursor: nil,
                limit: 200
            )
        )
        XCTAssertEqual(wildcardPage.items.map(\.assetID), [fixture.ids.assetLiteralWildcard])

        let backslashPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(
                    folderScope: AssetFolderScope(
                        sourceID: fixture.ids.sourceA,
                        relativePath: "weird\\segment"
                    )
                ),
                sort: .newest,
                cursor: nil,
                limit: 200
            )
        )
        XCTAssertEqual(backslashPage.items.map(\.assetID), [fixture.ids.assetLiteralBackslash])
    }

    func testFolderScopeRejectsTraversalAndAbsolutePaths() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        for relativePath in ["../outside", "/absolute", "本科//2018级"] {
            XCTAssertThrowsError(
                try fixture.query.fetchAssetPage(
                    AssetPageRequest(
                        filter: AssetPageFilter(
                            folderScope: AssetFolderScope(
                                sourceID: fixture.ids.sourceA,
                                relativePath: relativePath
                            )
                        ),
                        sort: .newest,
                        cursor: nil,
                        limit: 50
                    )
                )
            ) { error in
                XCTAssertEqual(error as? CatalogQueryError, .invalidFolderScope)
            }
        }
    }

    func testAvailabilityAndMediaTypeFilters() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let availabilityPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(availabilities: [.missing]),
                sort: .newest,
                cursor: nil,
                limit: 50
            )
        )
        XCTAssertEqual(availabilityPage.items.count, 1)
        XCTAssertEqual(availabilityPage.items[0].assetID, fixture.ids.assetOldest)

        let utiPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(mediaTypes: ["public.tiff"]),
                sort: .newest,
                cursor: nil,
                limit: 50
            )
        )
        XCTAssertEqual(utiPage.items.count, 1)
        XCTAssertEqual(utiPage.items[0].assetID, fixture.ids.assetNoTime)
    }

    func testMediaKindFilterKeepsPhotoAndVideoPagesDisjoint() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                UPDATE asset
                SET media_kind = 'video',
                    media_type = 'com.apple.quicktime-movie',
                    duration_ms = 12_345
                WHERE id = ?
                """,
                arguments: [fixture.ids.assetNewest.uuidString.lowercased()]
            )
        }

        let photos = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(mediaKinds: [.image]),
                sort: .newest,
                cursor: nil,
                limit: 200
            )
        )
        let videos = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(mediaKinds: [.video]),
                sort: .newest,
                cursor: nil,
                limit: 200
            )
        )

        XCTAssertFalse(photos.items.contains { $0.assetID == fixture.ids.assetNewest })
        XCTAssertEqual(videos.items.map(\.assetID), [fixture.ids.assetNewest])
        XCTAssertEqual(videos.items.first?.mediaKind, .video)
        XCTAssertEqual(videos.items.first?.durationMs, 12_345)
    }

    func testTagDecisionAllAndAnyFilters() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let allPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(
                    tagDecisionFilters: [
                        TagDecisionFilter(tagID: fixture.ids.tagFamily, decision: .accepted),
                        TagDecisionFilter(tagID: fixture.ids.tagWork, decision: .rejected),
                    ],
                    tagMatchMode: .all
                ),
                sort: .newest,
                cursor: nil,
                limit: 50
            )
        )
        XCTAssertEqual(allPage.items.map(\.assetID), [fixture.ids.assetNewest])

        let anyPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(
                    tagDecisionFilters: [
                        TagDecisionFilter(tagID: fixture.ids.tagFamily, decision: .accepted),
                        TagDecisionFilter(tagID: fixture.ids.tagWork, decision: .accepted),
                    ],
                    tagMatchMode: .any
                ),
                sort: .newest,
                cursor: nil,
                limit: 50
            )
        )
        let anyIDs = Set(anyPage.items.map(\.assetID))
        XCTAssertTrue(anyIDs.contains(fixture.ids.assetNewest))
        XCTAssertTrue(anyIDs.contains(fixture.ids.assetMiddle))
        XCTAssertFalse(anyIDs.contains(fixture.ids.assetOldest))
    }

    func testExcludedTagFilters() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()

        let excludeFamilyPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(excludedTagIDs: [fixture.ids.tagFamily]),
                sort: .newest,
                cursor: nil,
                limit: 50
            )
        )
        let excludeFamilyIDs = Set(excludeFamilyPage.items.map(\.assetID))
        XCTAssertFalse(excludeFamilyIDs.contains(fixture.ids.assetNewest))
        XCTAssertFalse(excludeFamilyIDs.contains(fixture.ids.assetMiddle))
        XCTAssertFalse(excludeFamilyIDs.contains(fixture.ids.assetOldest))

        let taggedExcludeFamilyPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(
                    excludedTagIDs: [fixture.ids.tagFamily],
                    tagPresence: .tagged
                ),
                sort: .newest,
                cursor: nil,
                limit: 50
            )
        )
        XCTAssertTrue(taggedExcludeFamilyPage.items.isEmpty)
    }

    func testIncludeAndExcludeSameTagYieldsEmptyPage() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let page = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(
                    tagDecisionFilters: [
                        TagDecisionFilter(tagID: fixture.ids.tagFamily, decision: .accepted),
                    ],
                    excludedTagIDs: [fixture.ids.tagFamily]
                ),
                sort: .newest,
                cursor: nil,
                limit: 50
            )
        )
        XCTAssertTrue(page.items.isEmpty)
    }

    func testTaggedAndUntaggedPresenceFilters() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let tagged = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(tagPresence: .tagged),
                sort: .newest,
                cursor: nil,
                limit: 50
            )
        )
        XCTAssertTrue(tagged.items.allSatisfy { $0.acceptedTagCount > 0 })

        let untagged = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(tagPresence: .untagged),
                sort: .newest,
                cursor: nil,
                limit: 50
            )
        )
        XCTAssertTrue(untagged.items.allSatisfy { $0.acceptedTagCount == 0 })
        XCTAssertFalse(untagged.items.contains { $0.assetID == fixture.ids.assetOldest })
    }

    func testSearchMatchesFourFieldsAndEscapesWildcards() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let ids = fixture.ids

        let byFileName = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(searchText: "img_002"), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertEqual(byFileName.items.map(\.assetID), [ids.assetMiddle])

        let byPath = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(searchText: "2024/beach"), sort: .fileNameAscending, cursor: nil, limit: 200)
        )
        XCTAssertEqual(
            Set(byPath.items.map(\.assetID)),
            Set([
                ids.assetNewest, ids.assetMiddle, ids.assetNoTime,
                ids.assetDuplicateTimeA, ids.assetDuplicateTimeB, ids.assetNocaseLower, ids.assetNocaseUpper,
                ids.assetLiteralWildcard, ids.assetLiteralBackslash, ids.assetDecoyWildcard,
                ids.assetDecoyUnderscore, ids.assetDecoyBackslash,
            ])
        )

        let bySource = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(searchText: "vacation"), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertEqual(
            Set(bySource.items.map(\.assetID)),
            Set([
                ids.assetNewest, ids.assetMiddle, ids.assetNoTime,
                ids.assetDuplicateTimeA, ids.assetDuplicateTimeB, ids.assetNocaseLower, ids.assetNocaseUpper,
                ids.assetLiteralWildcard, ids.assetLiteralBackslash, ids.assetDecoyWildcard,
                ids.assetDecoyUnderscore, ids.assetDecoyBackslash,
            ])
        )

        let byTag = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(searchText: "Family"), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertEqual(byTag.items.map(\.assetID), [ids.assetNewest, ids.assetMiddle])

        let literalPercentUnderscore = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(searchText: "100%_complete"), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertEqual(literalPercentUnderscore.items.map(\.assetID), [ids.assetLiteralWildcard])

        let literalUnderscore = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(searchText: "img_002"), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertEqual(literalUnderscore.items.map(\.assetID), [ids.assetMiddle])

        let literalBackslash = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(searchText: "weird\\segment"), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertEqual(literalBackslash.items.map(\.assetID), [ids.assetLiteralBackslash])
    }

    func testMultiFamilyFilterCombinationHasUniquePositiveAndNegativeHits() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let filter = AssetPageFilter(
            sourceIDs: [fixture.ids.sourceA],
            tagDecisionFilters: [TagDecisionFilter(tagID: fixture.ids.tagFamily, decision: .accepted)],
            tagMatchMode: .all,
            availabilities: [.available],
            mediaTypes: ["public.png"],
            searchText: "img_002"
        )
        let positive = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: filter,
                sort: .newest,
                cursor: nil,
                limit: 50
            )
        )
        XCTAssertEqual(positive.items.map(\.assetID), [fixture.ids.assetMiddle])
        XCTAssertEqual(try fixture.query.fetchAssetIDs(matching: filter), [fixture.ids.assetMiddle])

        let negative = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(
                    sourceIDs: [fixture.ids.sourceA],
                    tagDecisionFilters: [
                        TagDecisionFilter(tagID: fixture.ids.tagFamily, decision: .accepted),
                    ],
                    tagMatchMode: .all,
                    availabilities: [.available],
                    mediaTypes: ["public.jpeg"],
                    searchText: "img_002"
                ),
                sort: .newest,
                cursor: nil,
                limit: 50
            )
        )
        XCTAssertTrue(negative.items.isEmpty)
    }

    func testSearchInjectionDoesNotExpandResults() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let baseline = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(searchText: "no-such-term"), sort: .newest, cursor: nil, limit: 200)
        )
        let injection = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(searchText: "' OR '1'='1"), sort: .newest, cursor: nil, limit: 200)
        )
        let quotedPhrase = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(searchText: "abc\"def"), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertTrue(baseline.items.isEmpty)
        XCTAssertTrue(injection.items.isEmpty)
        XCTAssertTrue(quotedPhrase.items.isEmpty)
        XCTAssertThrowsError(try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: .init(searchText: "\0abc"), sort: .newest, cursor: nil, limit: 200)
        )) { error in
            XCTAssertEqual(error as? CatalogQueryError, .persistenceFailure)
        }
    }

    func testTwoCharacterAssetSearchKeepsLiteralLikeFallback() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        try fixture.database.pool.write { db in
            try db.execute(
                sql: "UPDATE asset SET file_name = 'QZ.jpg' WHERE id = ?",
                arguments: [fixture.ids.assetMiddle.uuidString.lowercased()]
            )
            try db.execute(
                sql: "UPDATE asset SET relative_path = 'literal_%/photo.jpg' WHERE id = ?",
                arguments: [fixture.ids.assetNoTime.uuidString.lowercased()]
            )
        }

        let page = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(searchText: "QZ"), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertEqual(page.items.map(\.assetID), [fixture.ids.assetMiddle])
        let pathOnly = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: .init(searchText: "_%"), sort: .newest, cursor: nil, limit: 200)
        )
        XCTAssertEqual(pathOnly.items.map(\.assetID), [fixture.ids.assetNoTime])
    }

    func testPhotoShortSearchPagesAndEmptyPrefixAfterRename() throws {
        let fixture = try CatalogQueryTestSupport.openScaleDatabase(at: makeTempDatabaseURL(), assetCount: 800)
        defer { try? CatalogDatabase.closePool(fixture.database.pool) }
        func page(_ text: String, cursor: AssetPageCursor? = nil) throws -> AssetPageResult {
            try fixture.query.fetchAssetPage(.init(
                filter: .init(mediaKinds: [.image], searchText: text), sort: .newest, cursor: cursor, limit: 100
            ))
        }
        var cursor: AssetPageCursor?
        for start in [798, 598, 398] {
            let result = try page("as", cursor: cursor)
            let expected = stride(from: start, through: start - 198, by: -2).map(CatalogQueryTestSupport.scaleAssetID)
            XCTAssertEqual(result.items.map(\.assetID), expected)
            cursor = try XCTUnwrap(result.nextCursor)
        }
        XCTAssertTrue(try page("龘").items.isEmpty)
        XCTAssertTrue(try page("龘鱻").items.isEmpty)
        try fixture.database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET file_name = '龘鱻.jpg' WHERE rowid = 1")
        }
        XCTAssertEqual(try page("龘鱻").items.map(\.assetID), [CatalogQueryTestSupport.scaleAssetID(0)])
    }

    func testWhitespaceOnlySearchMatchesUnfiltered() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let unfiltered = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 200)
        )
        let whitespace = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(searchText: "\u{2003}\u{3000}\u{00A0}"),
                sort: .newest,
                cursor: nil,
                limit: 200
            )
        )
        XCTAssertEqual(whitespace.items.map(\.assetID), unfiltered.items.map(\.assetID))
    }

    func testNewestOldestAndFileNameSortOrdersMatchIndependentExpectations() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()

        for sort in [AssetPageSort.newest, .oldest, .fileNameAscending] {
            let page = try fixture.query.fetchAssetPage(
                AssetPageRequest(filter: AssetPageFilter(), sort: sort, cursor: nil, limit: 200)
            )
            XCTAssertEqual(
                page.items.map(\.assetID),
                CatalogQuerySortExpectations.expectedOrder(for: sort),
                "Full fetch mismatch for \(sort)"
            )
        }
    }

    func testAllSortModesPaginateIdenticallyToIndependentExpectations() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        for sort in [AssetPageSort.newest, .oldest, .fileNameAscending] {
            var seen: [UUID] = []
            var cursor: AssetPageCursor?
            repeat {
                let page = try fixture.query.fetchAssetPage(
                    AssetPageRequest(filter: AssetPageFilter(), sort: sort, cursor: cursor, limit: 2)
                )
                for item in page.items {
                    XCTAssertFalse(seen.contains(item.assetID), "Duplicate at sort \(sort)")
                    seen.append(item.assetID)
                }
                cursor = page.nextCursor
            } while cursor != nil

            XCTAssertEqual(
                seen,
                CatalogQuerySortExpectations.expectedOrder(for: sort),
                "Pagination mismatch for \(sort)"
            )
        }
    }

    func testEmbeddedAndFileModifiedTimeSortsKeepKnownValuesAheadOfUnknownsAndPaginate() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let newestID = fixture.ids.assetNewest.uuidString.lowercased()
        let middleID = fixture.ids.assetMiddle.uuidString.lowercased()
        let oldestID = fixture.ids.assetOldest.uuidString.lowercased()
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                UPDATE asset
                SET media_created_at_ms = NULL, file_modified_at_ms = NULL
                WHERE locator_state = 'current'
                """
            )
            try db.execute(
                sql: """
                UPDATE asset
                SET media_created_at_ms = CASE id
                        WHEN ? THEN 300
                        WHEN ? THEN 100
                        WHEN ? THEN 200
                    END,
                    file_modified_at_ms = CASE id
                        WHEN ? THEN 100
                        WHEN ? THEN 300
                        WHEN ? THEN 200
                    END
                WHERE id IN (?, ?, ?)
                """,
                arguments: [
                    newestID, middleID, oldestID,
                    newestID, middleID, oldestID,
                    newestID, middleID, oldestID,
                ]
            )
        }

        let allIDs = CatalogQuerySortExpectations.currentAssetIDsNewestFirst
        let knownIDs = Set([fixture.ids.assetNewest, fixture.ids.assetMiddle])
        let unknownAscending = allIDs
            .filter { !knownIDs.contains($0) }
            .sorted { $0.uuidString < $1.uuidString }
        let unknownDescending = Array(unknownAscending.reversed())
        let expectations: [(AssetPageSort, [UUID])] = [
            (.embeddedTimeNewest, [fixture.ids.assetNewest, fixture.ids.assetMiddle] + unknownDescending),
            (.embeddedTimeOldest, [fixture.ids.assetMiddle, fixture.ids.assetNewest] + unknownAscending),
            (.fileModifiedNewest, [fixture.ids.assetMiddle, fixture.ids.assetNewest] + unknownDescending),
            (.fileModifiedOldest, [fixture.ids.assetNewest, fixture.ids.assetMiddle] + unknownAscending),
        ]

        for (sort, expected) in expectations {
            var actual: [UUID] = []
            var cursor: AssetPageCursor?
            repeat {
                let page = try fixture.query.fetchAssetPage(
                    AssetPageRequest(filter: AssetPageFilter(), sort: sort, cursor: cursor, limit: 2)
                )
                actual.append(contentsOf: page.items.map(\.assetID))
                cursor = page.nextCursor
            } while cursor != nil
            XCTAssertEqual(actual, expected, "Pagination mismatch for \(sort)")
        }

        let detail = try fixture.query.fetchInspectorDetail(assetID: fixture.ids.assetMiddle)
        XCTAssertEqual(detail.mediaCreatedAtMs, 100)
        XCTAssertEqual(detail.fileModifiedAtMs, 300)
    }

    func testNewestOldestAndFileNameSortOrdersAreStable() throws {
        try testNewestOldestAndFileNameSortOrdersMatchIndependentExpectations()
    }

    func testKeysetPaginationTraversesFullSetWithoutDuplicatesOrGaps() throws {
        try testAllSortModesPaginateIdenticallyToIndependentExpectations()
    }

    func testPaginationSurvivesInsertBeforeCursor() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let firstPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 2)
        )
        guard let cursor = firstPage.nextCursor else {
            return XCTFail("Expected cursor")
        }

        let inserted = UUID()
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    locator_state, media_type, media_created_at_ms, media_modified_at_ms,
                    file_name, content_revision, availability, record_created_at_ms, record_updated_at_ms
                ) VALUES (?, ?, 'file', ?, NULL, 'current', 'public.jpeg', ?, ?, 'inserted.jpg', 1, 'available', ?, ?)
                """,
                arguments: [
                    inserted.uuidString.lowercased(),
                    fixture.ids.sourceA.uuidString.lowercased(),
                    "2024/beach/inserted.jpg",
                    1_800_000_000_000,
                    1_800_000_000_000,
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
        }

        var seen = firstPage.items.map(\.assetID)
        var nextCursor: AssetPageCursor? = cursor
        while let current = nextCursor {
            let page = try fixture.query.fetchAssetPage(
                AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: current, limit: 2)
            )
            for item in page.items {
                XCTAssertFalse(seen.contains(item.assetID))
                seen.append(item.assetID)
            }
            nextCursor = page.nextCursor
        }
        XCTAssertFalse(seen.contains(inserted))
    }

    func testCursorSortMismatchIsRejected() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let first = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 1)
        )
        guard let cursor = first.nextCursor else {
            return XCTFail("Expected cursor")
        }
        XCTAssertThrowsError(
            try fixture.query.fetchAssetPage(
                AssetPageRequest(filter: AssetPageFilter(), sort: .oldest, cursor: cursor, limit: 1)
            )
        ) { error in
            XCTAssertEqual(error as? CatalogQueryError, .cursorSortMismatch)
        }
    }

    func testGridProjectionIncludesDecisionCounts() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let page = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 50)
        )
        let newest = page.items.first { $0.assetID == fixture.ids.assetNewest }
        XCTAssertEqual(newest?.acceptedTagCount, 1)
        XCTAssertEqual(newest?.rejectedTagCount, 1)
    }

    func testInspectorNotFoundDoesNotLeakDetails() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        XCTAssertThrowsError(try fixture.query.fetchInspectorDetail(assetID: UUID())) { error in
            XCTAssertEqual(error as? CatalogQueryError, .notFound)
            XCTAssertFalse(String(describing: error).contains("SELECT"))
        }
    }

    func testInspectorDetailIncludesFingerprintAndTagStates() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let detail = try fixture.query.fetchInspectorDetail(assetID: fixture.ids.assetNewest)
        XCTAssertEqual(detail.fingerprintSizeBytes, 12_345)
        XCTAssertEqual(detail.fingerprintModifiedAtNs, 9_876_543_210)
        let family = detail.tags.first { $0.tagID == fixture.ids.tagFamily }
        XCTAssertEqual(family?.decision, .accepted)
        let work = detail.tags.first { $0.tagID == fixture.ids.tagWork }
        XCTAssertEqual(work?.decision, .rejected)
        let names = try fixture.query.fetchSlimmingMemberSourceNames(assetIDs: [
            fixture.ids.assetNewest, UUID(), fixture.ids.assetNewest
        ])
        XCTAssertEqual(names, [fixture.ids.assetNewest: detail.sourceDisplayName])
    }

    func testHundredThousandSyntheticAssetsKeepNewestKeysetPagesStable() throws {
        let fixture = try CatalogQueryTestSupport.openScaleDatabase(
            at: makeTempDatabaseURL(),
            assetCount: 100_000
        )
        let startedAt = ContinuousClock.now
        let firstPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 100)
        )
        let firstExpected = (99_900 ... 99_999).reversed().map(CatalogQueryTestSupport.scaleAssetID)
        XCTAssertEqual(firstPage.items.map(\.assetID), firstExpected)

        let cursor = try XCTUnwrap(firstPage.nextCursor)
        let secondPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: cursor, limit: 100)
        )
        let secondExpected = (99_800 ... 99_899).reversed().map(CatalogQueryTestSupport.scaleAssetID)
        XCTAssertEqual(secondPage.items.map(\.assetID), secondExpected)
        XCTAssertTrue(Set(firstPage.items.map(\.assetID)).isDisjoint(with: secondPage.items.map(\.assetID)))
        XCTAssertLessThan(ContinuousClock.now - startedAt, .seconds(1))
    }

    func testHundredThousandSyntheticAssetsKeepFiltersSortAndSearchCorrect() throws {
        let fixture = try CatalogQueryTestSupport.openScaleDatabase(
            at: makeTempDatabaseURL(),
            assetCount: 100_000
        )
        let startedAt = ContinuousClock.now

        let sourceAndTypePage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(
                    sourceIDs: [fixture.folderSourceID],
                    mediaTypes: ["public.jpeg"]
                ),
                sort: .newest,
                cursor: nil,
                limit: 5
            )
        )
        XCTAssertEqual(
            sourceAndTypePage.items.map(\.assetID),
            [99_996, 99_990, 99_984, 99_978, 99_972].map(CatalogQueryTestSupport.scaleAssetID)
        )

        let taggedPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(
                    tagDecisionFilters: [
                        TagDecisionFilter(tagID: fixture.acceptedTagID, decision: .accepted),
                    ]
                ),
                sort: .newest,
                cursor: nil,
                limit: 5
            )
        )
        XCTAssertEqual(
            taggedPage.items.map(\.assetID),
            [99_990, 99_980, 99_970, 99_960, 99_950].map(CatalogQueryTestSupport.scaleAssetID)
        )

        let fileNamePage = try fixture.query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .fileNameAscending, cursor: nil, limit: 5)
        )
        XCTAssertEqual(
            fileNamePage.items.map(\.assetID),
            [0, 2, 4, 6, 8].map(CatalogQueryTestSupport.scaleAssetID)
        )

        let searchPage = try fixture.query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(searchText: "asset-099998"),
                sort: .newest,
                cursor: nil,
                limit: 5
            )
        )
        XCTAssertEqual(searchPage.items.map(\.assetID), [CatalogQueryTestSupport.scaleAssetID(99_998)])
        XCTAssertLessThan(ContinuousClock.now - startedAt, .seconds(2))
    }

    func testTenThousandAndMillionSyntheticAssetsKeepQueryEnvelopeStable() throws {
        if let directory = ProcessInfo.processInfo.environment["IMAGEALL_MEASURE_CATALOG_NUMERIC_PAGES"] {
            try measureShortAndNumericPages(in: URL(fileURLWithPath: directory, isDirectory: true))
            return
        }
        if let fixtureDirectory = ProcessInfo.processInfo.environment["IMAGEALL_MEASURE_CATALOG_SEEKS"] {
            try measureIndexedPages(in: URL(fileURLWithPath: fixtureDirectory, isDirectory: true))
            return
        }
        for assetCount in [10_000, 1_000_000] {
            let databaseURL = try makeTempDatabaseURL()
            let fixture = try CatalogQueryTestSupport.openScaleDatabase(
                at: databaseURL,
                assetCount: assetCount
            )
            let lastIndex = assetCount - 1
            let startedAt = ContinuousClock.now
            var queryTimings: [String] = []

            var queryStartedAt = ContinuousClock.now
            let firstPage = try fixture.query.fetchAssetPage(
                AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 100)
            )
            queryTimings.append("newest_first=\(ContinuousClock.now - queryStartedAt)")
            XCTAssertEqual(firstPage.items.count, 100)
            XCTAssertEqual(
                firstPage.items.map(\.assetID),
                ((lastIndex - 99) ... lastIndex).reversed().map(CatalogQueryTestSupport.scaleAssetID)
            )

            queryStartedAt = ContinuousClock.now
            let secondPage = try fixture.query.fetchAssetPage(
                AssetPageRequest(
                    filter: AssetPageFilter(),
                    sort: .newest,
                    cursor: try XCTUnwrap(firstPage.nextCursor),
                    limit: 100
                )
            )
            queryTimings.append("newest_second=\(ContinuousClock.now - queryStartedAt)")
            XCTAssertEqual(secondPage.items.count, 100)
            XCTAssertEqual(
                secondPage.items.map(\.assetID),
                ((lastIndex - 199) ... (lastIndex - 100)).reversed().map(CatalogQueryTestSupport.scaleAssetID)
            )

            let topFolderJPEG = lastIndex - (lastIndex % 6)
            queryStartedAt = ContinuousClock.now
            let sourceAndTypePage = try fixture.query.fetchAssetPage(
                AssetPageRequest(
                    filter: AssetPageFilter(
                        sourceIDs: [fixture.folderSourceID],
                        mediaTypes: ["public.jpeg"]
                    ),
                    sort: .newest,
                    cursor: nil,
                    limit: 5
                )
            )
            queryTimings.append("source_media=\(ContinuousClock.now - queryStartedAt)")
            XCTAssertEqual(
                sourceAndTypePage.items.map(\.assetID),
                stride(from: topFolderJPEG, through: topFolderJPEG - 24, by: -6)
                    .map(CatalogQueryTestSupport.scaleAssetID)
            )

            queryStartedAt = ContinuousClock.now
            let folderPage = try fixture.query.fetchAssetPage(
                AssetPageRequest(
                    filter: AssetPageFilter(
                        folderScope: AssetFolderScope(
                            sourceID: fixture.folderSourceID,
                            relativePath: "synthetic/000000"
                        )
                    ),
                    sort: .newest,
                    cursor: nil,
                    limit: 5
                )
            )
            queryTimings.append("folder=\(ContinuousClock.now - queryStartedAt)")
            XCTAssertEqual(
                folderPage.items.map(\.assetID),
                [998, 996, 994, 992, 990].map(CatalogQueryTestSupport.scaleAssetID)
            )

            let topAccepted = lastIndex - (lastIndex % 10)
            queryStartedAt = ContinuousClock.now
            let taggedPage = try fixture.query.fetchAssetPage(
                AssetPageRequest(
                    filter: AssetPageFilter(
                        tagDecisionFilters: [
                            TagDecisionFilter(tagID: fixture.acceptedTagID, decision: .accepted),
                        ]
                    ),
                    sort: .newest,
                    cursor: nil,
                    limit: 5
                )
            )
            queryTimings.append("tag=\(ContinuousClock.now - queryStartedAt)")
            XCTAssertEqual(
                taggedPage.items.map(\.assetID),
                stride(from: topAccepted, through: topAccepted - 40, by: -10)
                    .map(CatalogQueryTestSupport.scaleAssetID)
            )

            queryStartedAt = ContinuousClock.now
            let fileNamePage = try fixture.query.fetchAssetPage(
                AssetPageRequest(filter: AssetPageFilter(), sort: .fileNameAscending, cursor: nil, limit: 5)
            )
            queryTimings.append("file_name=\(ContinuousClock.now - queryStartedAt)")
            XCTAssertEqual(
                fileNamePage.items.map(\.assetID),
                [0, 2, 4, 6, 8].map(CatalogQueryTestSupport.scaleAssetID)
            )

            let searchIndex = assetCount - 2
            queryStartedAt = ContinuousClock.now
            let searchPage = try fixture.query.fetchAssetPage(
                AssetPageRequest(
                    filter: AssetPageFilter(
                        searchText: CatalogQueryTestSupport.scaleSearchText(index: searchIndex)
                    ),
                    sort: .newest,
                    cursor: nil,
                    limit: 5
                )
            )
            let searchElapsed = ContinuousClock.now - queryStartedAt
            queryTimings.append("search=\(searchElapsed)")
            XCTAssertEqual(searchPage.items.map(\.assetID), [CatalogQueryTestSupport.scaleAssetID(searchIndex)])
            if assetCount == 1_000_000 {
                XCTAssertLessThan(searchElapsed, .seconds(2))
            }

            let elapsed = ContinuousClock.now - startedAt
            let threshold: Duration = assetCount == 10_000 ? .seconds(1) : .seconds(5)
            let databaseBytes = try CatalogQueryTestSupport.scaleDatabaseFootprintBytes(at: databaseURL)
            let metrics = [
                "assets=\(assetCount)",
                "query_seconds=\(elapsed)",
                "database_bytes=\(databaseBytes)",
                queryTimings.joined(separator: " "),
            ].joined(separator: " ")

            print(metrics)
            let attachment = XCTAttachment(string: metrics)
            attachment.name = "ImageAll \(assetCount) synthetic query baseline"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertLessThan(elapsed, threshold)
            try CatalogDatabase.closePool(fixture.database.pool)
        }
    }

    private func measureShortAndNumericPages(in directory: URL) throws {
        let path = directory.appendingPathComponent("synthetic-numeric-catalog.sqlite")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        let database = try CatalogDatabase.open(at: path)
        defer { try? CatalogDatabase.closePool(database.pool) }
        let query = GRDBAssetCatalogQueryRepository(database: database)
        try database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM asset"), 1_000_000)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM file_fingerprint"), 500_000)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM asset WHERE duration_ms IS NOT NULL"), 10_000)
        }
        let assetID = CatalogQueryTestSupport.scaleAssetID
        let shortFilter = AssetPageFilter(searchText: "as")
        let deepTimeID = 100_000
        let timeCursor = AssetPageCursor(sort: .newest, payload: .timeSort(
            timeEmptyMarker: 0, coalescedTimeMs: 1_700_000_100_000, assetID: assetID(deepTimeID)
        ))
        func numericCursor(_ sort: AssetPageSort, _ value: Int64?, _ index: Int) -> AssetPageCursor {
            AssetPageCursor(sort: sort, payload: .numericSort(
                emptyMarker: value == nil ? 1 : 0, value: value, assetID: assetID(index)
            ))
        }
        func descendingSizes(startingAt residue: Int) -> [Int] {
            stride(from: residue, through: residue - 10, by: -2).flatMap {
                groups in stride(from: 19, through: 0, by: -1).map { $0 * 50_000 + groups }
            }
        }
        let cases: [(String, AssetPageRequest, [Int])] = [
            ("short_first_common", .init(filter: shortFilter, sort: .newest, cursor: nil, limit: 100),
             Array(stride(from: 999_998, through: 999_800, by: -2))),
            ("short_deep_common", .init(filter: shortFilter, sort: .newest, cursor: timeCursor, limit: 100),
             Array(stride(from: deepTimeID - 2, through: deepTimeID - 200, by: -2))),
            ("short_first_miss", .init(filter: .init(searchText: "qz"), sort: .newest, cursor: nil, limit: 100), []),
            ("size_known_first", .init(filter: .init(), sort: .fileSizeLargest, cursor: nil, limit: 100),
             Array(descendingSizes(startingAt: 49_998).prefix(100))),
            ("size_known_deep", .init(filter: .init(), sort: .fileSizeLargest,
                                     cursor: numericCursor(.fileSizeLargest, 4_096 + 40_000 * 512, 940_000), limit: 100),
             Array(descendingSizes(startingAt: 40_000).dropFirst(2).prefix(100))),
            ("size_missing_deep", .init(filter: .init(), sort: .fileSizeLargest,
                                       cursor: numericCursor(.fileSizeLargest, nil, 100_001), limit: 100),
             Array(stride(from: 99_999, through: 99_801, by: -2))),
            ("duration_known_first", .init(filter: .init(), sort: .durationShortest, cursor: nil, limit: 100),
             Array(stride(from: 0, through: 49_500, by: 500))),
            ("duration_missing_deep", .init(filter: .init(), sort: .durationShortest,
                                           cursor: numericCursor(.durationShortest, nil, 900_001), limit: 100),
             Array((900_002...900_103).filter { !$0.isMultiple(of: 100) }.prefix(100))),
        ]
        for (name, request, indexes) in cases {
            let expected = try query.fetchAssetPage(request)
            XCTAssertEqual(expected.items.map(\.assetID), indexes.map(assetID), name)
            let hash = SHA256.hash(data: Data(String(reflecting: expected).utf8))
            let digest = hash.map { String(format: "%02x", $0) }.joined()
            for sample in 1...10 {
                let start = DispatchTime.now().uptimeNanoseconds
                let result = try query.fetchAssetPage(request)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                XCTAssertEqual(result, expected, name)
                try FileHandle.standardOutput.write(contentsOf: Data(
                    "CATALOG_NUMERIC name=\(name) round=\(sample) ns=\(elapsed) sha256=\(digest)\n".utf8
                ))
            }
        }
    }

    private func measureIndexedPages(in directory: URL) throws {
        let assetCount = 1_000_000
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("synthetic-cursor-catalog.sqlite")
        let fileExists = FileManager.default.fileExists(atPath: path.path)
        let database = try CatalogDatabase.open(at: path)
        defer { try? CatalogDatabase.closePool(database.pool) }
        let query = GRDBAssetCatalogQueryRepository(database: database)
        let sparseTag = UUID(uuidString: "30000000-0000-4000-8000-ffffffffffff")!
        let denseTag = UUID(uuidString: "30000000-0000-4000-8000-200000000001")!
        let deepIndex = 100_000
        let sparseIDs = [20, 10, 0].map(CatalogQueryTestSupport.scaleAssetID)
        if !fileExists {
            _ = try CatalogQueryTestSupport.seedScaleCatalog(database: database, assetCount: assetCount)
            try database.pool.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO tag (id, name, normalized_name, state, created_at_ms, updated_at_ms)
                    VALUES (?, 'Probe Scarlet', 'probe scarlet', 'active', 1, 1)
                    """,
                    arguments: [sparseTag.uuidString.lowercased()]
                )
                for id in sparseIDs {
                    try db.execute(
                        sql: "INSERT INTO asset_tag_decision (asset_id, tag_id, decision, updated_at_ms) VALUES (?, ?, 'accepted', 1)",
                        arguments: [id.uuidString.lowercased(), sparseTag.uuidString.lowercased()]
                    )
                }
            }
        }
        try database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM asset"), assetCount)
        }
        let timeCursor = AssetPageCursor(
            sort: .newest,
            payload: .timeSort(
                timeEmptyMarker: 0, coalescedTimeMs: 1_700_000_000_000 + Int64(deepIndex),
                assetID: CatalogQueryTestSupport.scaleAssetID(deepIndex)
            )
        )
        let deepNameIndex = 900_000
        func fileCursor(index: Int, name: String?) -> AssetPageCursor {
            AssetPageCursor(sort: .fileNameAscending, payload: .fileNameSort(
                hasFileName: name == nil ? 1 : 0, fileName: name,
                assetID: CatalogQueryTestSupport.scaleAssetID(index)
            ))
        }
        let denseFilter = AssetPageFilter(tagDecisionFilters: [.init(tagID: denseTag, decision: .accepted)])
        let sparseFilter = AssetPageFilter(tagDecisionFilters: [.init(tagID: sparseTag, decision: .accepted)])
        let cases: [(String, AssetPageRequest, [UUID])] = [
            ("deep_time", .init(filter: .init(), sort: .newest, cursor: timeCursor, limit: 100),
             stride(from: deepIndex - 1, through: deepIndex - 100, by: -1).map(CatalogQueryTestSupport.scaleAssetID)),
            ("deep_tag", .init(filter: denseFilter, sort: .newest, cursor: timeCursor, limit: 100),
             stride(from: deepIndex - 10, through: deepIndex - 1_000, by: -10).map(CatalogQueryTestSupport.scaleAssetID)),
            ("deep_name", .init(filter: .init(), sort: .fileNameAscending, cursor: fileCursor(
                index: deepNameIndex, name: "asset-900000.jpg"), limit: 100),
             stride(from: deepNameIndex + 2, through: deepNameIndex + 200, by: 2).map(CatalogQueryTestSupport.scaleAssetID)),
            ("deep_unnamed", .init(filter: .init(), sort: .fileNameAscending, cursor: fileCursor(
                index: deepNameIndex + 1, name: nil), limit: 100),
             stride(from: deepNameIndex + 3, through: deepNameIndex + 201, by: 2).map(CatalogQueryTestSupport.scaleAssetID)),
            ("rare_tag", .init(filter: sparseFilter, sort: .newest, cursor: nil, limit: 100), sparseIDs),
            ("rare_tag_search", .init(filter: .init(searchText: "Probe Scarlet"), sort: .newest, cursor: nil, limit: 100), sparseIDs),
            ("dense_search", .init(filter: .init(searchText: "Synthetic"), sort: .newest, cursor: nil, limit: 100),
             (assetCount - 100 ..< assetCount).reversed().map(CatalogQueryTestSupport.scaleAssetID)),
            ("plain_first", .init(filter: .init(), sort: .newest, cursor: nil, limit: 100),
             (assetCount - 100 ..< assetCount).reversed().map(CatalogQueryTestSupport.scaleAssetID)),
        ]
        for (name, request, ids) in cases {
            let expected = try query.fetchAssetPage(request)
            XCTAssertEqual(expected.items.map(\.assetID), ids)
            let hash = SHA256.hash(data: Data(String(reflecting: expected).utf8))
            let digest = hash.map { String(format: "%02x", $0) }.joined()
            for sample in 1...15 {
                let start = DispatchTime.now().uptimeNanoseconds
                let result = try query.fetchAssetPage(request)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                XCTAssertEqual(result, expected)
                print("CATALOG_SEEK name=\(name) round=\(sample) ns=\(elapsed) sha256=\(digest)")
            }
        }
    }

    func testClosedPoolQuerySurfacesPersistenceFailure() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        _ = try CatalogQueryTestSupport.seedCatalogFixture(database: database, repository: CatalogRepository(database: database))
        let query = GRDBAssetCatalogQueryRepository(database: database)
        try CatalogDatabase.closePool(database.pool)

        XCTAssertThrowsError(
            try query.fetchAssetPage(
                AssetPageRequest(filter: AssetPageFilter(searchText: "secret-path"), sort: .newest, cursor: nil, limit: 10)
            )
        ) { error in
            XCTAssertEqual(error as? CatalogQueryError, .persistenceFailure)
            let description = String(describing: error)
            XCTAssertFalse(description.contains("SELECT"))
            XCTAssertFalse(description.contains("secret-path"))
        }
    }
}

final class CatalogSQLStatementCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = 0

    var value: Int {
        lock.withLock { storedValue }
    }

    func increment() {
        lock.withLock { storedValue += 1 }
    }
}
