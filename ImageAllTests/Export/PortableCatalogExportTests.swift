import Foundation
import GRDB
import XCTest
@testable import ImageAll

final class PortableCatalogExportTests: XCTestCase {
    func testSourceIsolationRejectsOverlappingExportDestinationsAndAllowsDisjointDirectory() throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAll-PortableExportIsolation-\(UUID().uuidString)", isDirectory: true)
        let sourceRoot = container.appendingPathComponent("Source", isDirectory: true)
        let sourceChild = sourceRoot.appendingPathComponent("Nested", isDirectory: true)
        let disjointExport = container.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceChild, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: disjointExport, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: container) }
        let sentinel = sourceRoot.appendingPathComponent("original.jpg")
        let sentinelBytes = Data("original-source".utf8)
        try sentinelBytes.write(to: sentinel)

        let database = try CatalogDatabase.open(at: container.appendingPathComponent("catalog.sqlite"))
        let sourceID = UUID()
        let bookmark = Data("read-only-source-bookmark".utf8)
        try FolderReconcileTestSupport.seedActiveFolderSource(
            database: database,
            sourceID: sourceID,
            bookmark: bookmark
        )
        let bookmarkPort = FolderReconcileTestSupport.TestBookmarkPort(
            rootByBookmark: [bookmark: sourceRoot]
        )
        let validator = PortableExportSourceIsolationValidator(
            sourceRepository: GRDBFolderSourceAuthorizationRepository(database: database),
            bookmarkPort: bookmarkPort,
            relationshipChecker: FoundationFolderRootRelationshipChecker()
        )

        for overlappingDestination in [sourceRoot, sourceChild, container] {
            XCTAssertThrowsError(
                try validator.validate(parentDirectoryURL: overlappingDestination)
            ) { error in
                XCTAssertEqual(
                    error as? PortableCatalogExportError,
                    .destinationOverlapsSource
                )
            }
        }
        XCTAssertNoThrow(try validator.validate(parentDirectoryURL: disjointExport))
        XCTAssertEqual(try Data(contentsOf: sentinel), sentinelBytes)
        XCTAssertEqual(bookmarkPort.scopeStartCount, bookmarkPort.scopeStopCount)
    }

    func testSourceIsolationChecksDisabledSourcesAndFailsClosedWhenIsolationIsIndeterminate() throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAll-PortableExportIsolationFailures-\(UUID().uuidString)", isDirectory: true)
        let firstSource = container.appendingPathComponent("FirstSource", isDirectory: true)
        let disabledSource = container.appendingPathComponent("DisabledSource", isDirectory: true)
        let disabledSourceChild = disabledSource.appendingPathComponent("Nested", isDirectory: true)
        let disjointExport = container.appendingPathComponent("Exports", isDirectory: true)
        for directory in [firstSource, disabledSourceChild, disjointExport] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: container) }

        let database = try CatalogDatabase.open(at: container.appendingPathComponent("catalog.sqlite"))
        let firstBookmark = Data("first-source-bookmark".utf8)
        let disabledBookmark = Data("disabled-source-bookmark".utf8)
        try FolderReconcileTestSupport.seedActiveFolderSource(
            database: database,
            sourceID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            bookmark: firstBookmark,
            displayName: "First"
        )
        let disabledSourceID = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!
        try FolderReconcileTestSupport.seedActiveFolderSource(
            database: database,
            sourceID: disabledSourceID,
            bookmark: disabledBookmark,
            displayName: "Disabled"
        )
        try database.pool.write { db in
            try db.execute(
                sql: "UPDATE source SET state = 'disabled' WHERE id = ?",
                arguments: [disabledSourceID.uuidString.lowercased()]
            )
        }

        let bookmarkPort = FolderAuthorizationTestSupport.MappingBookmarkPort()
        bookmarkPort.urlByBookmark = [
            firstBookmark: firstSource,
            disabledBookmark: disabledSource,
        ]
        let repository = GRDBFolderSourceAuthorizationRepository(database: database)
        let productionRelationshipChecker = FoundationFolderRootRelationshipChecker()
        let validator = PortableExportSourceIsolationValidator(
            sourceRepository: repository,
            bookmarkPort: bookmarkPort,
            relationshipChecker: productionRelationshipChecker
        )

        XCTAssertThrowsError(try validator.validate(parentDirectoryURL: disabledSourceChild)) { error in
            XCTAssertEqual(error as? PortableCatalogExportError, .destinationOverlapsSource)
        }

        bookmarkPort.resolveFailure = true
        XCTAssertThrowsError(try validator.validate(parentDirectoryURL: disjointExport)) { error in
            XCTAssertEqual(error as? PortableCatalogExportError, .destinationIsolationIndeterminate)
        }
        bookmarkPort.resolveFailure = false

        bookmarkPort.forceStartResult = false
        XCTAssertThrowsError(try validator.validate(parentDirectoryURL: disjointExport)) { error in
            XCTAssertEqual(error as? PortableCatalogExportError, .destinationIsolationIndeterminate)
        }
        bookmarkPort.forceStartResult = true

        let indeterminateChecker = FolderAuthorizationTestSupport.IndeterminateParentRelationshipChecker()
        indeterminateChecker.indeterminatePairs = ["\(disjointExport.path)|\(firstSource.path)"]
        let indeterminateValidator = PortableExportSourceIsolationValidator(
            sourceRepository: repository,
            bookmarkPort: bookmarkPort,
            relationshipChecker: indeterminateChecker
        )
        XCTAssertThrowsError(
            try indeterminateValidator.validate(parentDirectoryURL: disjointExport)
        ) { error in
            XCTAssertEqual(error as? PortableCatalogExportError, .destinationIsolationIndeterminate)
        }

        try FolderAuthorizationTestSupport.insertUndecodableFolderSource(
            database: database,
            sourceID: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        )
        XCTAssertThrowsError(try validator.validate(parentDirectoryURL: disjointExport)) { error in
            XCTAssertEqual(error as? PortableCatalogExportError, .destinationIsolationIndeterminate)
        }
    }

    func testExportsStableFolderAndPhotosFactsWithVerifiedManifest() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAll-PortableExportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let databaseURL = root.appendingPathComponent("catalog.sqlite")
        let exportParent = root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportParent, withIntermediateDirectories: true)
        let database = try CatalogDatabase.open(at: databaseURL)
        try insertPortableFacts(into: database)
        let longSourceName = String(repeating: "相机\n", count: 20_000)
        try database.pool.write { db in
            try db.execute(sql: "UPDATE source SET display_name = ? WHERE kind = 'photos'", arguments: [longSourceName])
        }

        let result = try PortableCatalogExporter(database: database).export(
            PortableCatalogExportRequest(
                parentDirectoryURL: exportParent,
                bundleName: "ImageAll-Export-20260717-010203Z",
                createdAtMs: 1_752_695_723_000,
                appVersion: "1.0-test"
            )
        )

        XCTAssertEqual(result.bundleURL.lastPathComponent, "ImageAll-Export-20260717-010203Z")

        let manifestData = try Data(contentsOf: result.bundleURL.appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder().decode(PortableExportManifest.self, from: manifestData)
        XCTAssertEqual(manifest.format, "imageall-portable-export")
        XCTAssertEqual(manifest.formatVersion, 3)
        XCTAssertEqual(manifest.createdAtMs, 1_752_695_723_000)
        XCTAssertEqual(manifest.appVersion, "1.0-test")
        XCTAssertEqual(manifest.appliedMigrations, CatalogMigrationID.knownOrdered)

        let expectedCounts = [
            "assets.jsonl": 2,
            "decisions.jsonl": 2,
            "favorites.jsonl": 0,
            "file_fingerprints.jsonl": 1,
            "model_revisions.jsonl": 1,
            "model_samples.jsonl": 2,
            "personal_models.jsonl": 0,
            "sources.jsonl": 2,
            "standard_tag_bindings.jsonl": 0,
            "suggestion_threshold_defaults.jsonl": TrainingRunMethod.allCases.count,
            "suggestion_threshold_overrides.jsonl": 0,
            "tag_groups.jsonl": TagGroupSeed.allCases.count,
            "tag_models.jsonl": 1,
            "tags.jsonl": 1,
            "training_run_samples.jsonl": 0,
            "training_runs.jsonl": 0,
        ]
        XCTAssertEqual(result.totalRecordCount, expectedCounts.values.reduce(0, +))
        XCTAssertEqual(manifest.files.map(\.filename), expectedCounts.keys.sorted())
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: manifest.files.map { ($0.filename, $0.recordCount) }), expectedCounts)

        for file in manifest.files {
            let fileURL = result.bundleURL.appendingPathComponent(file.filename)
            let data = try Data(contentsOf: fileURL)
            XCTAssertEqual(file.byteCount, Int64(data.count), file.filename)
            XCTAssertEqual(file.sha256, PortableExportHashing.sha256Hex(data), file.filename)
            if file.recordCount > 0 {
                XCTAssertTrue(data.last == 0x0a, file.filename)
            } else {
                XCTAssertTrue(data.isEmpty, file.filename)
            }
        }

        let sources = try jsonLines(at: result.bundleURL.appendingPathComponent("sources.jsonl"))
        XCTAssertEqual(sources.map { $0["id"] as? String }, [
            "00000000-0000-0000-0000-000000000001",
            "00000000-0000-0000-0000-000000000002",
        ])
        XCTAssertEqual(sources[1]["display_name"] as? String, longSourceName)
        let assets = try jsonLines(at: result.bundleURL.appendingPathComponent("assets.jsonl"))
        XCTAssertTrue(assets[0]["photos_local_identifier"] is NSNull)
        XCTAssertTrue(assets[1]["relative_path"] is NSNull)
        XCTAssertEqual(assets[0]["media_kind"] as? String, "image")
        XCTAssertTrue(assets[0]["duration_ms"] is NSNull)
        XCTAssertEqual(assets[0]["file_modified_at_ms"] as? Int, 24)
        XCTAssertTrue(assets[1]["file_modified_at_ms"] is NSNull)

        let tags = try jsonLines(at: result.bundleURL.appendingPathComponent("tags.jsonl"))
        XCTAssertEqual(tags[0]["kind"] as? String, "personal")
        XCTAssertNotNil(tags[0]["group_id"] as? String)

        let modelRevisions = try jsonLines(
            at: result.bundleURL.appendingPathComponent("model_revisions.jsonl")
        )
        XCTAssertEqual(modelRevisions[0]["media_kind"] as? String, "image")

        let exportedText = try (["manifest.json"] + manifest.files.map(\.filename))
            .map { try String(contentsOf: result.bundleURL.appendingPathComponent($0), encoding: .utf8) }
            .joined(separator: "\n")
        for excludedSecret in [
            "bookmark-secret", "sync-secret", "resource-secret",
            "positive.fprint", "negative.fprint",
        ] {
            XCTAssertFalse(exportedText.contains(excludedSecret), excludedSecret)
        }
    }

    func testExportsLegacyScalarValuesWithTheOriginalConversions() throws {
        let databaseURL = try makeTempDatabaseURL()
        let exportParent = databaseURL.deletingLastPathComponent().appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportParent, withIntermediateDirectories: true)
        let database = try CatalogDatabase.open(at: databaseURL)
        try insertPortableFacts(into: database)
        try database.pool.write { db in
            try db.execute(sql: """
                UPDATE source SET display_name = CAST(X'616C62756D0068696464656E' AS TEXT) WHERE kind = 'folder';
                UPDATE asset SET file_modified_at_ms = 9223372036854775807 WHERE locator_kind = 'file';
                UPDATE asset SET photos_local_identifier = CAST(X'61FF62' AS TEXT) WHERE locator_kind = 'photos';
                """)
        }

        let result = try PortableCatalogExporter(database: database).export(
            .init(parentDirectoryURL: exportParent, bundleName: "ImageAll-Export-Legacy-Scalars",
                createdAtMs: 1, appVersion: "test")
        )

        let sources = try jsonLines(at: result.bundleURL.appendingPathComponent("sources.jsonl"))
        XCTAssertEqual(sources[0]["display_name"] as? String, "album")
        let assets = try jsonLines(at: result.bundleURL.appendingPathComponent("assets.jsonl"))
        XCTAssertEqual(assets[0]["file_modified_at_ms"] as? Int64, Int64.max)
        XCTAssertEqual(assets[1]["photos_local_identifier"] as? String, "a\u{fffd}b")
    }

    func testScaleExportConfigurationAcceptsOnlySupportedCounts() throws {
        XCTAssertEqual(try CatalogQueryTestSupport.scaleExportAssetCount(environmentValue: nil), 100_000)
        XCTAssertEqual(try CatalogQueryTestSupport.scaleExportAssetCount(environmentValue: "100000"), 100_000)
        XCTAssertEqual(try CatalogQueryTestSupport.scaleExportAssetCount(environmentValue: "1000000"), 1_000_000)
        XCTAssertThrowsError(
            try CatalogQueryTestSupport.scaleExportAssetCount(environmentValue: "10000")
        ) { error in
            XCTAssertEqual(
                error as? CatalogQueryTestSupport.ScaleFixtureError,
                .unsupportedExportAssetCount("10000")
            )
        }
    }

    func testV2TrainingMetadataExportsManifestWithoutAbsolutePaths() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAll-PortableTrainingExport-\(UUID().uuidString)", isDirectory: true)
        let exportParent = root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportParent, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let database = try CatalogDatabase.open(at: root.appendingPathComponent("catalog.sqlite"))
        let runID = UUID(uuidString: "10000000-0000-4000-8000-000000000001")!
        let tagID = UUID(uuidString: "10000000-0000-4000-8000-000000000002")!
        let samples = [
            TrainingRunSampleRecord(
                trainingRunID: runID,
                tagID: tagID,
                assetID: UUID(uuidString: "10000000-0000-4000-8000-000000000003")!,
                contentRevision: 2,
                role: .positive,
                rank: 0
            ),
        ]
        let manifestSHA256 = try TrainingRunSampleManifest.sha256(samples)
        let run = TrainingRunRecord(
            id: runID,
            method: .personalCentroid,
            state: .succeeded,
            createdAtMs: 100,
            startedAtMs: 101,
            finishedAtMs: 102,
            catalogScopeID: try database.catalogScopeID(),
            jobID: nil,
            tagID: nil,
            sampleSummaryJSON: #"{"sampleCount":1,"sourcePath":"/private/source.jpg"}"#,
            sampleManifestSHA256: manifestSHA256,
            configJSON: #"{"algorithmRevision":"v1","artifactPath":"/private/model.bin"}"#,
            metricsJSON: #"{"loss":0.25}"#,
            artifactKind: "personalCentroidHead",
            artifactRef: "/private/model.bin",
            artifactSHA256: String(repeating: "a", count: 64),
            resultSummaryJSON: #"{"published":true}"#,
            errorCode: nil
        )
        try database.pool.write { db in
            try GRDBTrainingRunRepository(database: database).insert(run, samples: samples, on: db)
        }

        let result = try PortableCatalogExporter(database: database).export(
            PortableCatalogExportRequest(
                parentDirectoryURL: exportParent,
                bundleName: "ImageAll-Export-Training-V2",
                createdAtMs: 200,
                appVersion: "2.0-test"
            )
        )

        let exportedSamples = try Data(
            contentsOf: result.bundleURL.appendingPathComponent("training_run_samples.jsonl")
        )
        XCTAssertEqual(PortableExportHashing.sha256Hex(exportedSamples), manifestSHA256)
        let exportedRunText = try String(
            contentsOf: result.bundleURL.appendingPathComponent("training_runs.jsonl"),
            encoding: .utf8
        )
        XCTAssertTrue(exportedRunText.contains(manifestSHA256))
        XCTAssertFalse(exportedRunText.contains("/private/"))
    }

    func testExportsConfiguredSyntheticAssetsWithVerifiedManifest() throws {
        let assetCount = try CatalogQueryTestSupport.scaleExportAssetCount(
            environmentValue: ProcessInfo.processInfo.environment["IMAGEALL_SYNTHETIC_EXPORT_ASSET_COUNT"]
        )
        let databaseURL = try makeTempDatabaseURL()
        let exportParent = databaseURL.deletingLastPathComponent().appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportParent, withIntermediateDirectories: true)
        let fixture = try CatalogQueryTestSupport.openScaleDatabase(at: databaseURL, assetCount: assetCount)

        let startedAt = ContinuousClock.now
        let result = try PortableCatalogExporter(database: fixture.database).export(
            PortableCatalogExportRequest(
                parentDirectoryURL: exportParent,
                bundleName: "ImageAll-Export-Scale-\(assetCount)",
                createdAtMs: 1_752_700_000_000,
                appVersion: "scale-test"
            )
        )
        let elapsed = ContinuousClock.now - startedAt

        let manifestData = try Data(contentsOf: result.bundleURL.appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder().decode(PortableExportManifest.self, from: manifestData)
        let counts = Dictionary(uniqueKeysWithValues: manifest.files.map { ($0.filename, $0.recordCount) })
        XCTAssertEqual(counts["assets.jsonl"], assetCount)
        XCTAssertEqual(counts["decisions.jsonl"], CatalogQueryTestSupport.scaleDecisionCount(assetCount: assetCount))
        XCTAssertEqual(result.totalRecordCount, CatalogQueryTestSupport.scalePortableRecordCount(assetCount: assetCount))
        XCTAssertTrue(manifest.files.allSatisfy { $0.byteCount >= 0 && $0.sha256.count == 64 })
        let threshold: Duration = assetCount == 100_000 ? .seconds(10) : .seconds(90)
        XCTAssertLessThan(elapsed, threshold)

        let byteCount = manifest.files.reduce(Int64(0)) { $0 + $1.byteCount }
        if ProcessInfo.processInfo.environment["IMAGEALL_MEASURE_PORTABLE_EXPORT"] == "1" {
            let digests = manifest.files.map { "\($0.filename)=\($0.sha256)" }.joined(separator: " ")
            print("portable_export assets=\(assetCount) elapsed=\(elapsed) bytes=\(byteCount) \(digests)")
        }
        let attachment = XCTAttachment(
            string: "assets=\(assetCount) export_seconds=\(elapsed) export_bytes=\(byteCount)"
        )
        attachment.name = "ImageAll \(assetCount) synthetic export baseline"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testPublicationFailureRemovesTemporaryBundleAndPublishesNothing() throws {
        struct PublicationFailure: PortableExportFaultInjecting {
            func beforePublication() throws {
                throw PortableCatalogExportError.publicationFailed
            }
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAll-PortableExportFault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let database = try CatalogDatabase.open(at: root.appendingPathComponent("catalog.sqlite"))
        let exportParent = root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportParent, withIntermediateDirectories: true)

        XCTAssertThrowsError(
            try PortableCatalogExporter(database: database).export(
                PortableCatalogExportRequest(
                    parentDirectoryURL: exportParent,
                    bundleName: "ImageAll-Export-20260717-010203Z",
                    createdAtMs: 1_752_695_723_000,
                    appVersion: "1.0-test"
                ),
                faultInjector: PublicationFailure()
            )
        ) { error in
            XCTAssertEqual(error as? PortableCatalogExportError, .publicationFailed)
        }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: exportParent.path), [])
    }

    func testDataFileWriteFailureRemovesTemporaryBundleAndPublishesNothing() throws {
        struct DataFileWriteFailure: PortableExportFaultInjecting {
            func beforeWritingFile(filename: String) throws {
                if filename == "assets.jsonl" {
                    throw PortableCatalogExportError.writeFailed
                }
            }

            func beforePublication() throws {}
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAll-PortableExportWriteFault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let database = try CatalogDatabase.open(at: root.appendingPathComponent("catalog.sqlite"))
        let exportParent = root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportParent, withIntermediateDirectories: true)

        XCTAssertThrowsError(
            try PortableCatalogExporter(database: database).export(
                PortableCatalogExportRequest(
                    parentDirectoryURL: exportParent,
                    bundleName: "ImageAll-Export-20260717-010204Z",
                    createdAtMs: 1_752_695_724_000,
                    appVersion: "1.0-test"
                ),
                faultInjector: DataFileWriteFailure()
            )
        ) { error in
            XCTAssertEqual(error as? PortableCatalogExportError, .writeFailed)
        }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: exportParent.path), [])
    }

    func testRejectsAValidJSONLineChangedAfterWriting() throws {
        struct ChangeWrittenFile: PortableExportFaultInjecting {
            let exportParent: URL

            func beforeWritingFile(filename: String) throws {
                guard filename == "decisions.jsonl" else { return }
                let directories = try FileManager.default.contentsOfDirectory(at: exportParent, includingPropertiesForKeys: nil)
                let directory = try XCTUnwrap(directories.first)
                let file = directory.appendingPathComponent("assets.jsonl")
                var bytes = try Data(contentsOf: file)
                let range = try XCTUnwrap(bytes.range(of: Data("photo.jpg".utf8)))
                bytes.replaceSubrange(range, with: "other.jpg".utf8)
                try bytes.write(to: file)
            }

            func beforePublication() throws {}
        }

        let databaseURL = try makeTempDatabaseURL()
        let exportParent = databaseURL.deletingLastPathComponent().appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportParent, withIntermediateDirectories: true)
        let database = try CatalogDatabase.open(at: databaseURL)
        try insertPortableFacts(into: database)

        XCTAssertThrowsError(try PortableCatalogExporter(database: database).export(
            .init(parentDirectoryURL: exportParent, bundleName: "ImageAll-Export-Changed", createdAtMs: 1, appVersion: "test"),
            faultInjector: ChangeWrittenFile(exportParent: exportParent)
        )) { error in
            XCTAssertEqual(error as? PortableCatalogExportError, .validationFailed)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: exportParent.path), [])
    }

    private func jsonLines(at url: URL) throws -> [[String: Any]] {
        let data = try Data(contentsOf: url)
        return try data.split(separator: 0x0a).map { line in
            let object = try JSONSerialization.jsonObject(with: Data(line))
            return try XCTUnwrap(object as? [String: Any])
        }
    }

    private func insertPortableFacts(into database: CatalogDatabase) throws {
        let folderSource = "00000000-0000-0000-0000-000000000001"
        let photosSource = "00000000-0000-0000-0000-000000000002"
        let folderAsset = "00000000-0000-0000-0000-000000000011"
        let photosAsset = "00000000-0000-0000-0000-000000000012"
        let tagID = "00000000-0000-0000-0000-000000000021"
        let bookmark = Data("bookmark-secret".utf8)
        let syncCursor = Data("sync-secret".utf8)

        try database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (
                    id, kind, display_name, bookmark, sync_cursor, state, created_at_ms, updated_at_ms
                ) VALUES
                    (?, 'folder', 'Folder Source', ?, ?, 'active', 10, 11),
                    (?, 'photos', 'Apple Photos', NULL, ?, 'active', 12, 13)
                """,
                arguments: [folderSource, bookmark, syncCursor, photosSource, syncCursor]
            )
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    locator_state, file_name, media_type, width, height,
                    media_created_at_ms, media_modified_at_ms, file_modified_at_ms, content_revision,
                    last_seen_generation, availability, record_created_at_ms, record_updated_at_ms
                ) VALUES
                    (?, ?, 'file', 'album/photo.jpg', NULL, 'current', 'photo.jpg',
                     'public.jpeg', 100, 80, 20, 21, 24, 1, 0, 'available', 30, 31),
                    (?, ?, 'photos', NULL, 'photos-local-identifier', 'current', NULL,
                     'public.heic', 200, 160, 22, 23, NULL, 2, 0, 'available', 32, 33)
                """,
                arguments: [folderAsset, folderSource, photosAsset, photosSource]
            )
            try db.execute(
                sql: """
                INSERT INTO file_fingerprint (asset_id, size_bytes, modified_at_ns, resource_id, sha256)
                VALUES (?, 1234, 5678, ?, ?)
                """,
                arguments: [folderAsset, Data("resource-secret".utf8), Data(repeating: 0xab, count: 32)]
            )
            try db.execute(
                sql: """
                INSERT INTO tag (
                    id, name, normalized_name, group_id, state, created_at_ms, updated_at_ms
                )
                VALUES (?, 'Favorite', 'favorite', ?, 'active', 40, 41)
                """,
                arguments: [tagID, TagGroupSeed.other.id.uuidString.lowercased()]
            )
            try db.execute(
                sql: """
                INSERT INTO asset_tag_decision (asset_id, tag_id, decision, updated_at_ms)
                VALUES (?, ?, 'accepted', 50), (?, ?, 'rejected', 51)
                """,
                arguments: [folderAsset, tagID, photosAsset, tagID]
            )
            for (assetID, cacheKey, hashByte) in [
                (folderAsset, "objects/aa/positive.fprint", UInt8(0x44)),
                (photosAsset, "objects/bb/negative.fprint", UInt8(0x55)),
            ] {
                try db.execute(
                    sql: """
                    INSERT INTO feature (
                        asset_id, provider, request_revision, preprocessing_revision,
                        content_revision, element_type, element_count, byte_count,
                        vector_sha256, cache_key, created_at_ms
                    ) VALUES (?, 'vision-feature-print', 2, 1,
                        ?, 'float32', 2, 8, ?, ?, 60)
                    """,
                    arguments: [assetID, assetID == folderAsset ? 1 : 2, Data(repeating: hashByte, count: 32), cacheKey]
                )
            }
            try db.execute(
                sql: """
                INSERT INTO tag_model_revision (
                    tag_id, revision, provider, request_revision, preprocessing_revision,
                    threshold, positive_count, negative_count, neighbor_count,
                    sample_budget_per_role, created_at_ms
                ) VALUES (?, 1, 'vision-feature-print', 2, 1, 0.25, 1, 1, 1, 1, 70)
                """,
                arguments: [tagID]
            )
            try db.execute(
                sql: """
                INSERT INTO tag_model_sample (
                    tag_id, model_revision, asset_id, content_revision, role, rank,
                    provider, request_revision, preprocessing_revision
                ) VALUES
                    (?, 1, ?, 1, 'positive', 0, 'vision-feature-print', 2, 1),
                    (?, 1, ?, 2, 'negative', 0, 'vision-feature-print', 2, 1)
                """,
                arguments: [tagID, folderAsset, tagID, photosAsset]
            )
            try db.execute(
                sql: "INSERT INTO tag_model (tag_id, current_revision, updated_at_ms) VALUES (?, 1, 80)",
                arguments: [tagID]
            )
        }
    }
}
