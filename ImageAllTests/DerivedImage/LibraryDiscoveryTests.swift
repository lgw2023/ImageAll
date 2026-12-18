import AppKit
@preconcurrency import AVFoundation
import SwiftUI
import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ImageAll

final class LibraryDiscoveryTests: XCTestCase {
    // Keep the real settings form and serialization, with no access to user defaults or credentials.
    static func isolatedModels(story: SemanticProvider? = nil) -> SemanticProviderStore {
        var data: Data?
        var usesStory = false
        return SemanticProviderStore(read: { data }, write: { data = $0 },
            usesStory: { usesStory }, switchStory: { usesStory = $0 }, story: {
                guard let story else { throw CancellationError() }
                return story
            })
    }

    // Direct XCTest loads the application code without launching its Photos host.
    static func productGeography() throws -> DiscoveryGeography {
        let app = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return DiscoveryGeography(bundle: try XCTUnwrap(Bundle(url: app)))
    }

    func testNearbyCityIsTentativeAndRejectionCoversAliases() throws {
        let env = try DerivedImageTestSupport.TempEnvironment(label: "cities")
        defer { env.cleanup() }
        try env.seedAvailableAsset()
        let geo = try Self.productGeography()
        XCTAssertNil(geo.nearest(latitude: 0, longitude: -30, rejected: []))
        let catalog = LibraryDiscovery(database: env.database, geography: { geo })
        let tags = GRDBTagCatalogRepository(database: env.database)
        let intro = try tags.createTag(rawName: "片头", timestampMs: 1)
        _ = try tags.batchAccept(tagID: intro.id, assetIDs: [env.assetID], timestampMs: 2)
        try env.database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET media_created_at_ms = 1770000000000")
            try db.execute(sql: """
                INSERT OR REPLACE INTO asset_location(asset_id,latitude,longitude,source_kind,updated_at_ms)
                SELECT id,13.75,100.50,'photosGPS',2 FROM asset
                """)
        }
        func search(_ json: String) throws -> DiscoveryResult {
            try catalog.search(SemanticFilters.parse(Data(json.utf8)), source: env.sourceID)
        }
        let both = try search(#"{"year":2026,"country":"泰国","place":"曼谷","tag":"片头"}"#)
        let item = try XCTUnwrap(both.matches.first)
        XCTAssertEqual(item.facts.pending.count, 2)
        XCTAssertNil(item.facts.place)
        XCTAssertEqual(item.facts.nearbyCity, "曼谷（TH）")
        XCTAssertTrue(try search(#"{"year":2026,"place":"清迈"}"#).matches.isEmpty)
        let city = try tags.createTag(rawName: "曼谷", timestampMs: 3)
        _ = try tags.batchReject(tagID: city.id, assetIDs: [env.assetID], timestampMs: 4)
        XCTAssertTrue(try search(#"{"year":2026,"place":"Bangkok"}"#).matches.isEmpty)
        let broad = try search(#"{"year":2026,"tag":"片头"}"#)
        XCTAssertEqual(broad.matches.count, 1)
        XCTAssertNil(broad.matches.first?.facts.nearbyCity)
        _ = try tags.batchAccept(tagID: city.id, assetIDs: [env.assetID], timestampMs: 5)
        let accepted = try search(#"{"year":2026,"place":"曼谷","tag":"片头"}"#)
        XCTAssertEqual(accepted.matches.first?.facts.place, "曼谷")
        XCTAssertEqual(accepted.pendingCount, 0)
    }

    func testCatalogDecisionChangesDiscoveryWithoutReimport() throws {
        let env = try DerivedImageTestSupport.TempEnvironment(label: "discovery")
        defer { env.cleanup() }
        let url = try env.seedAvailableAsset()
        let original = try Data(contentsOf: url)
        let tags = GRDBTagCatalogRepository(database: env.database)
        let query = LibraryDiscovery(database: env.database)
        let filters = try SemanticFilters.parse(Data(#"{"year":2026,"month":1,"country":"泰国","tag":"海边","format":"jpg"}"#.utf8))
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 7 * 3600))
        func result() throws -> DiscoveryResult { try query.search(filters, source: env.sourceID, zone: zone) }
        let beach = try tags.createTag(rawName: "海边", timestampMs: 100)
        let country = try tags.createTag(rawName: "泰国", timestampMs: 101)
        for tag in [country, beach] {
            _ = try tags.batchAccept(tagID: tag.id, assetIDs: [env.assetID], timestampMs: 200)
        }
        XCTAssertEqual(try result().missing["拍摄时间"], 1)
        // Midnight in Bangkok on January 1. The record creation date must not affect search.
        try env.database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET media_created_at_ms = 1767200400000")
        }
        let item = try XCTUnwrap(result().matches.first)
        XCTAssertEqual(item.id, env.assetID)
        XCTAssertEqual(item.facts.pending, [])
        XCTAssertTrue(try query.search(filters, source: UUID(), zone: zone).matches.isEmpty)
        XCTAssertTrue(try query.search(filters, source: env.sourceID, zone: TimeZone.gmt).matches.isEmpty)
        _ = try tags.batchReject(tagID: beach.id, assetIDs: [env.assetID], timestampMs: 300)
        XCTAssertTrue(try result().matches.isEmpty)
        let title = try tags.createTag(rawName: "片头", timestampMs: 400)
        _ = try tags.batchAccept(tagID: title.id, assetIDs: [env.assetID], timestampMs: 500)
        let other = try SemanticFilters.parse(Data(#"{"year":2025,"month":12,"place":"泰国","tag":"片头"}"#.utf8))
        XCTAssertEqual(try query.search(other, source: env.sourceID, zone: .gmt).matches.map(\.id), [env.assetID])
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
}

extension LibraryDiscoveryTests {
    static func runAgent(grant token: String, args: [String], valid: Bool = true) async throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = root.appendingPathComponent("scripts/imageall_agent.py")
        let (code, text) = try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.environment = ["IMAGEALL_GRANT": token, "PATH": "/usr/bin:/bin"]
            process.arguments = [script.path] + args
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: bytes, as: UTF8.self))
        }.value
        XCTAssertEqual(code == 0, valid, text)
        return text
    }

    static func agentTags(grant: String, dates: [String]) async throws -> [LibraryDiscovery.TagUsage] {
        let text = try await runAgent(grant: grant, args: ["tags"] + dates)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(Set(result.keys), ["period", "tags"])
        let rows = try XCTUnwrap(result["tags"] as? [[String: Any]])
        for row in rows {
            let keys: Set<String> = ["name", "photo", "video"]
            XCTAssertEqual(Set(row.keys), row["scene"] == nil ? keys : keys.union(["scene"]))
        }
        return try JSONDecoder().decode([LibraryDiscovery.TagUsage].self, from: JSONSerialization.data(withJSONObject: rows))
    }

    @MainActor
    func testLocalAgentAndViewerShareCatalogAndRevoke() async throws {
        for video in [false, true] { try await exerciseDelivery(video: video) }
    }

    @MainActor
    private func exerciseDelivery(video: Bool) async throws {
        let env = try DerivedImageTestSupport.TempEnvironment(label: "agent")
        defer { env.cleanup() }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let original = video
            ? try Data(contentsOf: root.appendingPathComponent("docs/evidence/time-story-phase-1-20260918/synthetic-silent.mp4"))
            : try DerivedImageTestSupport.DerivedImageRenderingTestFixtures.metadataSentinelJPEGData()
        let file = video
            ? try env.seedAvailableAsset(relativePath: "clip.mp4", fileName: "clip.mp4", mediaKind: .video,
                                         mediaType: "public.mpeg-4", durationMs: 1000, contents: original)
            : try env.seedAvailableAsset(contents: original)
        try await env.database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET media_created_at_ms = 1770000000000")
        }
        let (service, bookmark) = env.makeService()
        let images = DerivedImageTestSupport.makeLibraryAssetImageLoader(
            database: env.database, fileImages: service, maximumConcurrentLoads: 2)
        let access = FolderReconcileSourceAccessService(repository: .init(database: env.database),
            bookmarkPort: bookmark, rootValidator: FolderRootValidator(), clock: SystemJobClock())
        let media = TimeStoryProductionMedia(images: images, videos: FolderVideoAnalysisService(
            database: env.database, sourceAccess: access, clock: SystemJobClock()))
        let session = DiscoverySession(catalog: .init(database: env.database), media: media)
        session.choose(env.sourceID)
        try session.start()
        defer { session.revoke() }
        for _ in 0..<100 where session.grant == nil { try await Task.sleep(for: .milliseconds(50)) }
        let token = try XCTUnwrap(session.grant)
        func run(_ args: [String], valid: Bool = true) async throws -> String {
            try await Self.runAgent(grant: token, args: args, valid: valid)
        }
        let tags = GRDBTagCatalogRepository(database: env.database)
        let beach = try tags.createTag(rawName: "海边", timestampMs: 100)
        let thailand = try tags.createTag(rawName: "泰国", timestampMs: 101)
        for tag in [beach, thailand] {
            _ = try tags.batchAccept(tagID: tag.id, assetIDs: [env.assetID], timestampMs: 200)
        }
        if !video {
            let other = UUID()
            let otherAsset = UUID()
            try FolderReconcileTestSupport.seedActiveFolderSource(database: env.database, sourceID: other,
                                                                  bookmark: Data([1, 2]), displayName: "其他来源")
            try await env.database.pool.write { db in
                try db.execute(sql: """
                    INSERT INTO asset (id, source_id, locator_kind, relative_path, locator_state, media_type,
                        media_kind, media_created_at_ms, content_revision, availability, record_created_at_ms, record_updated_at_ms)
                    SELECT ?, ?, locator_kind, relative_path, locator_state, media_type, media_kind, media_created_at_ms,
                        content_revision, availability, record_created_at_ms, record_updated_at_ms FROM asset WHERE id = ?
                    """, arguments: [otherAsset.uuidString.lowercased(), other.uuidString.lowercased(), env.assetID.uuidString.lowercased()])
            }
            let privateTag = try tags.createTag(rawName: "未授权标签", timestampMs: 201)
            _ = try tags.batchAccept(tagID: privateTag.id, assetIDs: [otherAsset], timestampMs: 202)
            _ = try tags.batchAccept(tagID: beach.id, assetIDs: [otherAsset], timestampMs: 203)
        }
        let dates = ["--year", "2026"]
        let accepted = try await Self.agentTags(grant: token, dates: dates)
        XCTAssertEqual(accepted.map(\.name).sorted(), ["海边", "泰国"].sorted())
        XCTAssertTrue(accepted.allSatisfy { $0.photo == (video ? 0 : 1) && $0.video == (video ? 1 : 0) })
        let earlier = try await Self.agentTags(grant: token, dates: ["--year", "2025"])
        XCTAssertTrue(earlier.isEmpty)
        XCTAssertNil(session.filters)
        XCTAssertThrowsError(try SemanticFilters.tagPeriod(["tag": "海边"]))
        let query = ["query", "--year", "2026", "--country", "泰国", "--tag", "海边", "--kind", video ? "video" : "photo"]
            + (video ? ["--format", "mp4", "--minSeconds", "1", "--maxSeconds", "2"] : [])
        let response = try await run(query)
        XCTAssertTrue(response.contains("inferredDays"))
        XCTAssertTrue(response.contains("海边"))
        XCTAssertFalse(response.contains(env.assetID.uuidString))
        XCTAssertFalse(response.contains(file.lastPathComponent))
        XCTAssertEqual(session.result.matches.map(\.id), [env.assetID])
        _ = try await run(["selection"], valid: false)
        session.selected = [env.assetID]
        session.allow(.preview)
        let same = try await Self.agentTags(grant: token, dates: dates)
        XCTAssertEqual(same, accepted)
        XCTAssertEqual(session.selected, [env.assetID])
        XCTAssertEqual(session.permission, .preview)
        _ = try await run(["delivery", env.root.path], valid: false)
        let preview = try await run(["preview", env.root.path])
        XCTAssertTrue(preview.contains(".jpg"))
        session.allow(.delivery)
        let delivered = try await run(["delivery", env.root.path])
        let entries = try JSONDecoder().decode([[String: String]].self, from: Data(delivered.utf8))
        let copy = URL(fileURLWithPath: try XCTUnwrap(entries.first?["path"]))
        if video { XCTAssertEqual(try Data(contentsOf: copy), original) }
        else { XCTAssertNotNil(NSImage(contentsOf: copy)) }
        try Self.checkDecodeIfConfigured(copy)
        _ = try tags.batchReject(tagID: beach.id, assetIDs: [env.assetID], timestampMs: 300)
        let corrected = try await Self.agentTags(grant: token, dates: dates)
        XCTAssertEqual(corrected.map(\.name), ["泰国"])
        _ = try await run(["delivery", env.root.path], valid: false)
        _ = try await run(query)
        XCTAssertTrue(session.result.matches.isEmpty)
        XCTAssertNil(session.permission)
        _ = try tags.batchAccept(tagID: beach.id, assetIDs: [env.assetID], timestampMs: 400)
        _ = try await run(query)
        XCTAssertEqual(session.result.matches.map(\.id), [env.assetID])
        session.selected = [env.assetID]
        session.allow(.delivery)
        try await env.database.pool.write { db in try db.execute(sql: "UPDATE asset SET content_revision = 2") }
        _ = try await run(["delivery", env.root.path], valid: false)
        session.revoke()
        _ = try await run(["tags"] + dates, valid: false)
        _ = try await run(query, valid: false)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    @MainActor
    func testFolderExportRefusesSourceAndDiscardsChangedSelection() async throws {
        let env = try DerivedImageTestSupport.TempEnvironment(label: "folder-delivery")
        defer { env.cleanup() }
        let jpeg = try XCTUnwrap(FolderReconcileTestSupport.minimalExifJPEGData(
            dateTimeOriginal: "2025:12:15 12:00:00", offsetTimeOriginal: "+09:00"))
        let original = try await env.seedViaProductionReconcile(contents: jpeg)
        let tags = GRDBTagCatalogRepository(database: env.database)
        let tag = try tags.createTag(rawName: "片头", timestampMs: 1)
        _ = try tags.batchAccept(tagID: tag.id, assetIDs: [env.assetID], timestampMs: 2)
        let filters = try SemanticFilters.parse(Data(#"{"year":2025,"tag":"片头"}"#.utf8))
        let catalog = LibraryDiscovery(database: env.database)
        let items = try catalog.search(filters, source: env.sourceID).matches
        XCTAssertEqual(items.map(\.id), [env.assetID])
        let (files, bookmarks) = env.makeService()
        let exporter = DiscoveryFolderExporter(isolation: .init(sourceRepository: .init(database: env.database),
            bookmarkPort: bookmarks, relationshipChecker: FoundationFolderRootRelationshipChecker()))
        let media = DerivedImageTestSupport.makeLibraryAssetImageLoader(database: env.database,
                                                                        fileImages: files, maximumConcurrentLoads: 1)
        do {
            _ = try await exporter.export(items, to: env.sourceRoot, media: media, catalog: catalog,
                                          source: env.sourceID, filters: filters) { _ in XCTFail("started in source") }
            XCTFail("Published inside source")
        } catch PortableCatalogExportError.destinationOverlapsSource {}
        let output = env.root.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let sentinel = output.appendingPathComponent("existing")
        try Data([1]).write(to: sentinel)
        let cancelled = Task {
            try await exporter.export(items, to: output, media: media, catalog: catalog,
                                      source: env.sourceID, filters: filters) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await cancelled.value
            XCTFail("Published after cancellation")
        } catch is CancellationError {}
        do {
            _ = try await exporter.export(items, to: output, media: media, catalog: catalog,
                                          source: env.sourceID, filters: filters) { _ in
                do { _ = try tags.batchReject(tagID: tag.id, assetIDs: [env.assetID], timestampMs: 3) }
                catch { XCTFail("Could not correct tag") }
            }
            XCTFail("Published after correction")
        } catch PortableCatalogExportError.validationFailed {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), ["existing"])
        XCTAssertEqual(try Data(contentsOf: sentinel), Data([1]))
        XCTAssertEqual(try Data(contentsOf: original), jpeg)
    }

    static func checkDecodeIfConfigured(_ copy: URL) throws {
        guard let executable = ProcessInfo.processInfo.environment["IMAGEALL_TEST_FFMPEG"] else { return }
        let decoder = Process()
        decoder.executableURL = URL(fileURLWithPath: executable)
        decoder.environment = ["PATH": "/usr/bin:/bin"]
        decoder.arguments = ["-v", "error", "-xerror", "-nostdin", "-i", copy.path, "-f", "null", "-"]
        try decoder.run()
        decoder.waitUntilExit()
        XCTAssertEqual(decoder.terminationStatus, 0)
    }
}

extension LibraryDiscoveryTests {
    func testFeedbackComparisonReservesSameUnseenExamples() throws {
        // Each role's first ID is withheld. The last rejection is close to the ambiguous test example.
        let values: [Float] = [0, 0, 0, 0, 4, 10, 10, 4]
        let samples = values.enumerated().map { index, value in
            FeedbackEvaluation.Sample(
                id: UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-00000000000\(index)")!,
                updated: Int64(index % 4), accepted: index < 4, values: [value])
        }
        let report = try FeedbackEvaluation.compare(samples, threshold: 0)
        XCTAssertEqual(report.heldOut, 2)
        XCTAssertEqual(report.initialTraining, 4)
        XCTAssertEqual(report.finalTraining, 6)
        XCTAssertEqual(report.before, .init(hits: 1, evaluated: 2, suggestions: 2, falsePositives: 1, falseNegatives: 0))
        XCTAssertEqual(report.after, .init(hits: 1, evaluated: 1, suggestions: 1, falsePositives: 0, falseNegatives: 0))
        XCTAssertEqual(report.corrected, 1)
        XCTAssertEqual(report.regressed, 0)
        // The same shift now also misses the positive holdout. Total correct stays flat.
        var tied = samples
        tied[0] = .init(id: samples[0].id, updated: 0, accepted: true, values: [4])
        let exchange = try FeedbackEvaluation.compare(tied, threshold: 0)
        XCTAssertEqual(exchange.before.errors, exchange.after.errors)
        XCTAssertEqual(exchange.corrected, 1)
        XCTAssertEqual(exchange.regressed, 1)
        XCTAssertThrowsError(try FeedbackEvaluation.compare(Array(samples.dropLast()), threshold: 0))
    }
}

extension LibraryDiscoveryTests {
    func testCaptureDaysRespectCalendarAndRejectAmbiguousRanges() throws {
        let now = Date(timeIntervalSince1970: 1_770_000_000)
        let zone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let leap = try XCTUnwrap(CaptureDays.extract("找2024年1月至2月在京都的照片", now: now))
        XCTAssertEqual(leap.days.start, "2024-01-01")
        XCTAssertEqual(leap.days.end, "2024-02-29")
        XCTAssertEqual(leap.question, "找2024年1月在京都的照片")
        XCTAssertEqual(try CaptureDays.extract("去年12月15号到17号的照片", now: now)?.days.end, "2025-12-17")
        let single = try XCTUnwrap(CaptureDays.extract("找2025-03-09的素材", now: now))
        XCTAssertEqual(try single.days.interval(in: zone).duration, 23 * 3600)
        XCTAssertThrowsError(try CaptureDays.extract("2025年2月29日的照片", now: now))
        XCTAssertThrowsError(try CaptureDays.extract("2025年12月31日到1月2日的照片", now: now))
        XCTAssertThrowsError(try CaptureDays.extract("2025年1月2日和5日的照片", now: now))
        XCTAssertThrowsError(try CaptureDays.extract("2026年1月1日到月底的照片", now: now))
        for raw in [#"{"startDate":"2025-01-01"}"#, #"{"startDate":"2025-02-29","endDate":"2025-03-01"}"#,
                    #"{"startDate":"2025-01-02","endDate":"2025-01-01"}"#,
                    #"{"year":2025,"startDate":"2025-01-01","endDate":"2025-01-01"}"#] {
            XCTAssertThrowsError(try SemanticFilters.parse(Data(raw.utf8)))
        }
        let only = try SemanticFilters.parse(Data(#"{"startDate":"2025-01-01","endDate":"2025-01-01"}"#.utf8))
        XCTAssertThrowsError(try only.resolving(nil))
    }

    func testModelMustPreserveExplicitSceneAndPersonalTag() throws {
        let scene = try SemanticFilters.parse(Data(#"{"scene":"scene.water"}"#.utf8))
        let personal = try SemanticFilters.parse(Data(#"{"tag":"水域"}"#.utf8))
        let dropped = try SemanticFilters.parse(Data(#"{"year":2025,"kind":"photo"}"#.utf8))
        let question = "找2025年标准场景为水域的照片"
        XCTAssertNoThrow(try scene.validateScene(in: question))
        XCTAssertThrowsError(try personal.validateScene(in: question))
        XCTAssertThrowsError(try dropped.validateScene(in: question))
        XCTAssertThrowsError(try scene.validateScene(in: "找标签为「水域」的照片"))
        XCTAssertNoThrow(try personal.validateScene(in: "找标签为「水域」的照片"))
    }

    func testModelCannotDropAnExplicitMonthOrInventOneForASeason() throws {
        let now = Date(timeIntervalSince1970: 1_770_000_000)
        let plan = try SemanticFilters.parse(Data(#"{"year":2025,"tag":"夏天"}"#.utf8))
        XCTAssertNoThrow(try plan.validateCaptureDate(in: "找去年标签为「夏天」的素材", now: now))
        XCTAssertThrowsError(try plan.validateCaptureDate(in: "找2025年12月的素材", now: now))
        XCTAssertThrowsError(try plan.validateCaptureDate(in: "今年的照片", now: now))
        let guessed = try SemanticFilters.parse(Data(#"{"year":2025,"month":7}"#.utf8))
        XCTAssertThrowsError(try guessed.validateCaptureDate(in: "去年夏天的照片", now: now))
        XCTAssertThrowsError(try guessed.validateCaptureDate(in: "2025年7月至8月的照片", now: now))
    }

    @MainActor
    func testChosenLocalModelToScopedSearch() async throws {
        let env = try DerivedImageTestSupport.TempEnvironment(label: "local-interpret")
        defer { env.cleanup() }
        try env.seedAvailableAsset()
        let tagStore = GRDBTagCatalogRepository(database: env.database)
        for name in ["泰国", "海边", "不会随请求发送的标注"] {
            let tag = try tagStore.createTag(rawName: name, timestampMs: 1)
            _ = try tagStore.batchAccept(tagID: tag.id, assetIDs: [env.assetID], timestampMs: 2)
        }
        try await env.database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET media_created_at_ms = 1770000000000")
        }
        // One request, loopback only. No user preferences or Keychain configuration.
        let model = Process()
        model.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        model.environment = ["PATH": "/usr/bin:/bin", "PYTHONUTF8": "1"]
        model.arguments = ["-I", "-B", "-c", """
            import json, http.server
            class Handler(http.server.BaseHTTPRequestHandler):
                def log_message(self, *args): pass
                def do_POST(self):
                    body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                    assert self.path == '/v1/chat/completions'
                    assert body['model'] == 'local-test'
                    assert '不会随请求发送的标注' not in str(body)
                    assert body['messages'][-1]['content'] == '帮我剪辑一个2026年在泰国海边的小短片'
                    filters = dict(year=2026, country='泰国', tag='海边')
                    answer = dict(finish_reason='stop', message=dict(content=json.dumps(filters)))
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(json.dumps(dict(choices=[answer])).encode())
            with http.server.HTTPServer(('127.0.0.1', 0), Handler) as server:
                server.timeout = 10
                print(server.server_port, flush=True)
                server.handle_request()
            """]
        let pipe = Pipe()
        model.standardOutput = pipe
        try model.run()
        defer { if model.isRunning { model.terminate() } }
        let port = try XCTUnwrap(Int(String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        let provider = SemanticProvider(baseURL: "http://127.0.0.1:\(port)/v1", model: "local-test")
        let images = DerivedImageTestSupport.makeLibraryAssetImageLoader(
            database: env.database, fileImages: env.makeService().0, maximumConcurrentLoads: 2)
        let models = Self.isolatedModels(story: provider)
        let session = DiscoverySession(catalog: .init(database: env.database), media: images, models: models)
        session.choose(env.sourceID)
        try models.save(SemanticProvider(baseURL: provider.baseURL, model: "other-model", key: "test-only"))
        session.refreshModel()
        XCTAssertEqual(session.target?.label, "http://127.0.0.1:\(port) · other-model")
        try models.selectStory()
        do {
            try await session.search(question: "不应发送给更改后的模型")
            XCTFail("Should require a new send after changing the destination")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("未发送"))
        }
        XCTAssertEqual(session.target, try provider.target)
        XCTAssertEqual(try models.saved()?.model, "other-model")
        try await session.search(question: "帮我剪辑一个2026年在泰国海边的小短片")
        try models.clear()
        XCTAssertThrowsError(try models.selected())
        let result = session.result
        XCTAssertEqual(result.matches.map(\.id), [env.assetID])
        XCTAssertEqual(result.pendingCount, 0)
        let app = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let map = try XCTUnwrap(LibraryDiscovery.countryPolygon("泰国", bundle: XCTUnwrap(Bundle(url: app))))
        XCTAssertTrue(map.contains(CGPoint(x: 100.5, y: 13.75), using: .evenOdd))
        XCTAssertFalse(map.contains(CGPoint(x: 139.7, y: 35.7), using: .evenOdd))
    }
}

extension LibraryDiscoveryTests {
    // Deterministic sky and water gradients exercise the bundled Core ML path.
    private static func syntheticWater() throws -> CGImage {
        var pixels = [UInt8]()
        for y in 0..<224 {
            for x in 0..<224 {
                let t = Double(y) / 100
                let v = Double(y - 100) / 124
                let wave = 0.06 * sin(Double(y) * 1.4 + sin(Double(x) / 9)) + 0.04 * cos(Double(y) * 3.7 + Double(x) / 25)
                let rgb = y < 100 ? [0.24 + 0.6*t, 0.62 + 0.3*t, 0.95 + 0.05*t]
                                  : [0.03 + v*0.15 + wave, 0.29 + v*0.56 + wave, 0.49 + v*0.37 + wave]
                pixels.append(contentsOf: rgb.map { UInt8(clamping: Int($0 * 255)) })
                pixels.append(255)
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        return try XCTUnwrap(CGImage(width: 224, height: 224, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 896, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    /// Keep automation inside this XCTest window. Never send clicks to the frontmost app.
    @MainActor
    func testOverviewFindViewAndRevokeInWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("find-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try SourceImportUIFixture(root: root)
        let photo = fixture.target.appendingPathComponent("river.jpg")
        let movie = fixture.target.appendingPathComponent("clip.mov")
        typealias Images = DerivedImageTestSupport.DerivedImageRenderingTestFixtures
        let exif: [CFString: Any] = [kCGImagePropertyExifDateTimeOriginal: "2025:12:15 11:20:00",
                                     kCGImagePropertyExifOffsetTimeOriginal: "+09:00"]
        let location: [CFString: Any] = [kCGImagePropertyGPSLatitude: 35.01, kCGImagePropertyGPSLatitudeRef: "N",
                                         kCGImagePropertyGPSLongitude: 135.76, kCGImagePropertyGPSLongitudeRef: "E"]
        let jpeg = try Images.encodeImage(Self.syntheticWater(),
            uti: UTType.jpeg.identifier, properties: [kCGImagePropertyExifDictionary: exif,
                                                     kCGImagePropertyGPSDictionary: location] as CFDictionary)
        try jpeg.write(to: photo)
        let date = AVMutableMetadataItem()
        date.identifier = .quickTimeMetadataCreationDate
        date.value = "2026-01-02T12:00:00+09:00" as NSString
        let gps = AVMutableMetadataItem()
        gps.identifier = .quickTimeMetadataLocationISO6709
        gps.value = "+35.0100+135.7600/" as NSString
        try await FolderMediaClassificationTests.writeSyntheticMOV(to: movie, embeddedMetadata: [date, gps])
        let movieBytes = try Data(contentsOf: movie)
        try fixture.enqueue()
        try fixture.scan()
        let records = try await fixture.database.pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT a.id, a.file_name, a.media_created_at_ms, l.source_kind
                FROM asset a LEFT JOIN asset_location l ON a.id = l.asset_id
                WHERE a.media_created_at_ms IS NOT NULL ORDER BY a.media_created_at_ms
                """).map { ($0["id"] as String, $0["file_name"] as String, $0["source_kind"] as String?) }
        }
        XCTAssertEqual(records.map { $0.1 }, ["river.jpg", "clip.mov"])
        XCTAssertEqual(records.compactMap { $0.2 }, ["embeddedGPS", "embeddedGPS"])
        let id = try XCTUnwrap(records.first.flatMap { UUID(uuidString: $0.0) })
        let movieID = try XCTUnwrap(records.last.flatMap { UUID(uuidString: $0.0) })
        let tags = GRDBTagCatalogRepository(database: fixture.database)
        let tag = try tags.createTag(rawName: "片头", timestampMs: 1)
        _ = try tags.batchAccept(tagID: tag.id, assetIDs: [id, movieID], timestampMs: 2)
        let source = LibrarySourceSummary(id: fixture.sourceID, displayName: "合成旅行素材", state: .active)
        let items = try fixture.page().items
        let service = FakeLibraryWorkspaceService(connectedSource: source, reconciledItems: items,
            initialItems: items, startsConnected: true, hasPendingCatalogReconcileJobs: false)
        service.sourceImportFixture = fixture
        let media = DerivedImageTestSupport.makeLibraryAssetImageLoader(
            database: fixture.database, fileImages: fixture.images, maximumConcurrentLoads: 2)
        service.fixtureImages = media
        let localPort = ProcessInfo.processInfo.environment["IMAGEALL_TEST_OLLAMA_PORT"].flatMap(UInt16.init)
        let exportParent = root.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: exportParent, withIntermediateDirectories: false)
        let folders = GRDBFolderSourceAuthorizationRepository(database: fixture.database)
        let isolation = PortableExportSourceIsolationValidator(sourceRepository: folders,
            bookmarkPort: fixture.bookmarks, relationshipChecker: FoundationFolderRootRelationshipChecker())
        let access = FolderReconcileTestSupport.makeSourceAccess(database: fixture.database, bookmarkPort: fixture.bookmarks)
        let storyMedia = TimeStoryProductionMedia(images: media, videos: FolderVideoAnalysisService(
            database: fixture.database, sourceAccess: access, clock: SystemJobClock()))
        let authorization = FolderAuthorizationCoordinator(dependencies: .init(repository: folders,
            picker: FolderAuthorizationTestSupport.FakeDirectoryPicker(), bookmarkPort: fixture.bookmarks,
            rootValidator: FolderRootValidator(), relationshipChecker: FoundationFolderRootRelationshipChecker(),
            clock: SystemJobClock(), idGenerator: { UUID() }))
        let playbackProvider = AppKitLibraryVideoPlaybackProvider(database: fixture.database,
            folderAuthorization: authorization, photosLibrary: CloudVideoPhotosFake(url: movie))
        var presented: DiscoverySession?
        let geo = try Self.productGeography()
        let models = Self.isolatedModels()
        let context = DiscoveryContext(catalog: .init(database: fixture.database, geography: { geo })) { catalog in
            let session = DiscoverySession(catalog: catalog, media: storyMedia,
                exporter: DiscoveryFolderExporter(isolation: isolation), pickDirectory: { count in
                    XCTAssertEqual(count, 2)
                    return exportParent
                }, models: models)
            presented = session
            return session
        }
        let second = LibrarySourceSummary(id: UUID(), displayName: "其他来源", state: .active)
        XCTAssertNil(context.open(browsing: nil, sources: [source, second]).source)
        XCTAssertNil(context.open(browsing: second.id, sources: [source]).source)
        XCTAssertEqual(context.open(browsing: source.id, sources: [source, second]).source, source.id)
        let workspace = LibraryWorkspaceModel(service: service, discovery: context,
            videoPlaybackProvider: playbackProvider, idlePrewarmInstallEventMonitor: false)
        await workspace.start()
        // SwiftUI builds the in-process accessibility tree lazily.
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previous ?? false, forAttribute: enhanced) }
        let view = RootView(presentation: .init(productName: "ImageAll", foundationReady: true, catalogState: .catalogReady),
                            workspaceModel: workspace).environmentObject(ToolbarDisplayModeSettingsModel())
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 1240, height: 820),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "ImageAll · 合成图库"
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        defer { presented?.revoke(); window.close() }

        let ui = SyntheticWindowControls()
        try await ui.settle(900)
        try ui.capture("overview", window)
        try await ui.press("查找与取材", in: window)
        let sheet = try XCTUnwrap(window.attachedSheet)
        let session = try XCTUnwrap(presented)
        XCTAssertEqual(session.source, fixture.sourceID)
        XCTAssertNil(session.grant)
        XCTAssertNil(session.target)
        if let localPort {
            try await ui.press("语言模型…", in: sheet)
            let settings = try XCTUnwrap(sheet.attachedSheet)
            try await ui.press("本机示例", in: settings)
            func editable(_ view: NSView) -> [NSTextField] {
                if let field = view as? NSTextField, field.isEditable { return [field] }
                return view.subviews.flatMap { editable($0) }
            }
            let fields = editable(try XCTUnwrap(settings.contentView))
            let address = try XCTUnwrap(fields.first { $0.stringValue == "http://127.0.0.1:11434/v1" })
            let name = try XCTUnwrap(fields.first { $0.stringValue.isEmpty && !($0 is NSSecureTextField) })
            func replace(_ field: NSTextField, _ text: String) throws {
                XCTAssertTrue(settings.makeFirstResponder(field))
                let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
                editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            }
            let addressText = "http://127.0.0.1:\(localPort)/v1"
            try replace(address, addressText)
            try await ui.settle(150)
            try replace(name, "qwen2.5:1.5b")
            try await ui.settle(150)
            try ui.capture("model-draft", settings)
            func trialEnabled() throws -> Bool {
                let trial = try XCTUnwrap(ui.nodes(settings).first {
                    $0.accessibilityLabel?() == "发送并试解析" || $0.accessibilityTitle?() == "发送并试解析"
                })
                return try XCTUnwrap(trial.isAccessibilityEnabled?())
            }
            XCTAssertFalse(try trialEnabled())
            try await ui.press("保存配置", in: settings)
            try ui.capture("model-saved", settings)
            // A saved provider exists. An unsaved draft must still disable the trial.
            try await ui.press("DeepSeek V4.1 Flash", in: settings)
            XCTAssertFalse(try trialEnabled())
            try await ui.press("重新读取", in: settings)
            let selected = try models.selected()
            XCTAssertEqual(selected.baseURL, addressText)
            XCTAssertEqual(selected.model, "qwen2.5:1.5b")
            XCTAssertTrue(selected.key.isEmpty)
            XCTAssertTrue(try trialEnabled())
            try await ui.press("发送并试解析", in: settings)
            for _ in 0..<140 {
                if ui.nodes(settings).contains(where: { $0.accessibilityLabel?() == "发送并试解析" || $0.accessibilityTitle?() == "发送并试解析" }) { break }
                try await ui.settle(250)
            }
            try ui.capture("model-trial", settings)
            XCTAssertTrue(ui.nodes(settings).contains { node in
                let value = (node as? any NSAccessibilityProtocol)?.accessibilityValue() as? String
                let texts = [value, node.accessibilityLabel?(), node.accessibilityTitle?()]
                return texts.contains { $0?.contains("泰国 · 标签「海边」") == true }
            })
            try await ui.press("返回取材", in: settings)
            XCTAssertEqual(session.target, try selected.target)
            func queryField(in view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.isEditable { return field }
                for child in view.subviews {
                    if let field = queryField(in: child) { return field }
                }
                return nil
            }
            let field = try XCTUnwrap(queryField(in: XCTUnwrap(sheet.contentView)))
            XCTAssertTrue(sheet.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.insertText("找2025年12月15日到2026年1月2日在京都拍摄、标签为片头的素材", replacementRange: editor.selectedRange())
            try await ui.settle(150)
            try await ui.press("发送并查找", in: sheet)
            for _ in 0..<360 {
                if !session.busy { break }
                try await ui.settle(100)
            }
            try ui.capture("question", sheet)
            XCTAssertTrue(session.message.isEmpty, session.message)
            XCTAssertEqual(Set(session.result.matches.map(\.id)), [id, movieID])
            XCTAssertEqual(session.filters?.startDate, "2025-12-15")
            XCTAssertEqual(session.filters?.endDate, "2026-01-02")
            XCTAssertEqual(session.filters?.place, "京都")
            XCTAssertEqual(session.filters?.tag, "片头")
            XCTAssertNil(session.grant)
        }
        if localPort == nil {
            try await session.search(SemanticFilters.parse(Data(#"{"startDate":"2025-12-15","endDate":"2026-01-02","place":"京都","tag":"片头"}"#.utf8)))
            try await ui.settle()
        }
        XCTAssertEqual(session.result.pendingCount, 2)
        XCTAssertTrue(session.result.matches.allSatisfy { $0.suggestions.isEmpty })
        let videoRevision = try XCTUnwrap(session.result.matches.first { $0.id == movieID }?.revision)
        let revision = try XCTUnwrap(session.result.matches.first { $0.id == id }?.revision)
        XCTAssertEqual(session.result.matches.map(\.facts.nearbyCity), ["京都（JP）", "京都（JP）"])
        XCTAssertFalse(session.agentQuery)
        try await ui.press("选择 river.jpg", in: sheet)
        try await ui.press("选择 clip.mov", in: sheet)
        XCTAssertEqual(session.selected, [id, movieID])
        try await ui.press("导出所选副本…", in: sheet)
        for _ in 0..<100 where session.busy { try await ui.settle(100) }
        let folder = try XCTUnwrap(session.exportedFolder, session.message)
        XCTAssertNil(session.grant)
        XCTAssertNil(session.permission)
        let exported = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(exported.map(\.lastPathComponent).sorted(), ["0001.jpg", "0002.mov"])
        let imageURL = folder.appendingPathComponent("0001.jpg")
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(imageURL as CFURL, nil))
        let metadata = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])
        XCTAssertNil(metadata[kCGImagePropertyGPSDictionary])
        // ImageIO can emit the output's color space and dimensions when re-encoding.
        let exportedExif = metadata[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        XCTAssertTrue(Set(exportedExif.keys).isSubset(of: [kCGImagePropertyExifColorSpace,
                                                 kCGImagePropertyExifPixelXDimension,
                                                 kCGImagePropertyExifPixelYDimension]))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("0002.mov")), movieBytes)
        XCTAssertEqual(try Data(contentsOf: movie), movieBytes)
        XCTAssertEqual(try Data(contentsOf: photo), jpeg)
        for copy in exported { try Self.checkDecodeIfConfigured(copy) }
        try ui.capture("folder-delivery", sheet)
        try await ui.press("允许本机 Agent 查询所选来源", in: sheet)
        let token = try XCTUnwrap(session.grant)
        let counts = try await Self.agentTags(grant: token, dates: ["--from", "2025-12-15", "--to", "2026-01-02"])
        XCTAssertEqual(counts, [.init(name: "片头", photo: 1, video: 1)])
        let broad = try await Self.runAgent(grant: token, args: ["query", "--year", "2025", "--tag", "片头"])
        XCTAssertEqual(session.result.pendingCount, 0)
        XCTAssertTrue(broad.contains("京都（JP）"))
        XCTAssertTrue(session.agentQuery)
        try await ui.settle()
        try ui.capture("nearby", sheet)
        XCTAssertEqual(session.result.matches.map(\.id), [id])
        _ = try await Self.runAgent(grant: token, args: ["query", "--date", "2026-01-02", "--tag", "片头"])
        XCTAssertEqual(session.result.matches.map(\.id), [movieID])
        _ = try await Self.runAgent(grant: token, args: ["query", "--from", "2025-12-16", "--to", "2026-01-01"])
        XCTAssertTrue(session.result.matches.isEmpty)
        let query = ["query", "--from", "2025-12-15", "--to", "2026-01-02", "--place", "京都", "--tag", "片头"]
        let facts = try await Self.runAgent(grant: token, args: query)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(facts.utf8)) as? [String: Any])
        let stops = try XCTUnwrap(payload["possibleStops"] as? [[String: Any]])
        XCTAssertEqual(stops.compactMap { $0["date"] as? String }, ["2025-12-15", "2026-01-02"])
        XCTAssertEqual(stops.first?["nearbyCity"] as? String, "京都（JP）")
        XCTAssertEqual(stops.first?["photo"] as? Int, 1)
        XCTAssertEqual(stops.last?["video"] as? Int, 1)
        XCTAssertEqual((payload["inferredDays"] as? [Any])?.count, 0)
        XCTAssertEqual(session.result.pendingCount, 2)
        XCTAssertFalse(facts.contains("135.76"))
        XCTAssertFalse(facts.contains("35.01"))
        XCTAssertEqual(Set(session.result.matches.map(\.id)), [id, movieID])
        try await ui.settle()
        try ui.capture("found", sheet)
        try await ui.press("查看", in: sheet)
        let viewer = try XCTUnwrap(sheet.attachedSheet)
        try await ui.settle(500)
        try ui.capture("viewer", viewer)
        XCTAssertTrue(ui.nodes(viewer).contains { $0.accessibilityLabel?() == "照片预览" })
        try await ui.press("返回候选", in: viewer)
        try await ui.press("播放", in: sheet)
        let player = try XCTUnwrap(sheet.attachedSheet)
        for _ in 0..<40 where workspace.videoViewingSession.state != .ready { try await ui.settle(100) }
        XCTAssertEqual(workspace.videoViewingSession.identity?.assetID, movieID)
        XCTAssertEqual(workspace.videoViewingSession.state, .ready)
        let playback = workspace.videoViewingSession.player
        let playerItem = try XCTUnwrap(playback.currentItem)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        playerItem.add(output)
        try await ui.press("播放／暂停", in: player)
        for _ in 0..<20 where playback.currentTime().seconds < 0.1 { try await ui.settle(100) }
        let time = playback.currentTime()
        XCTAssertGreaterThan(time.seconds, 0)
        XCTAssertNotNil(output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil))
        playerItem.remove(output)
        try await ui.press("返回候选", in: player)
        XCTAssertEqual(workspace.videoViewingSession.state, .idle)
        XCTAssertNil(playback.currentItem)
        try await ui.press("选择 river.jpg", in: sheet)
        XCTAssertEqual(session.selected, [id])
        try await ui.press("仅允许预览", in: sheet)
        XCTAssertEqual(session.permission, .preview)
        _ = try await Self.runAgent(grant: token, args: ["preview", root.path])
        try await ui.press("交付所选…", in: sheet)
        try await ui.press("允许交付", in: sheet.attachedSheet ?? sheet)
        XCTAssertEqual(session.permission, .delivery)
        try ui.capture("approved", sheet)
        _ = try await Self.runAgent(grant: token, args: ["delivery", root.path])
        let kyoto = try tags.createTag(rawName: "京都", timestampMs: 3)
        try await ui.press("选择 clip.mov", in: sheet)
        try await ui.press("交付所选…", in: sheet)
        try await ui.press("允许交付", in: sheet.attachedSheet ?? sheet)
        XCTAssertEqual(session.selected, [id, movieID])
        XCTAssertEqual(session.permission, .delivery)
        _ = try tags.batchReject(tagID: kyoto.id, assetIDs: [id], timestampMs: 4)
        for _ in 0..<50 where session.result.matches.count != 1 { try await ui.settle(100) }
        XCTAssertEqual(session.result.matches.map(\.id), [movieID])
        XCTAssertEqual(session.selected, [movieID])
        XCTAssertNil(session.permission)
        XCTAssertEqual(session.grant, token)
        XCTAssertTrue(session.agentQuery)
        try ui.capture("live-candidate-update", sheet)
        _ = try await Self.runAgent(grant: token, args: ["preview", root.path], valid: false)
        _ = try await Self.runAgent(grant: token, args: ["delivery", root.path], valid: false)
        _ = try await Self.runAgent(grant: token, args: query)
        XCTAssertEqual(session.result.matches.map(\.id), [movieID])
        try await ui.settle()
        try ui.capture("after-city-rejection", sheet)
        try await ui.press("完成", in: sheet)
        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(session.grant == nil)
        _ = try await Self.runAgent(grant: token, args: query, valid: false)
        try await ui.press("查找与取材", in: window)
        let next = try XCTUnwrap(presented)
        XCTAssertFalse(next === session)
        XCTAssertNil(next.grant)
        XCTAssertNil(next.filters)
        XCTAssertTrue(next.result.matches.isEmpty)
        let manualSheet = try XCTUnwrap(window.attachedSheet)
        try await ui.press("手动", in: manualSheet)
        try await ui.press("指定日期", in: manualSheet)
        func pickers(_ view: NSView) -> [NSDatePicker] {
            if let picker = view as? NSDatePicker { return [picker] }
            return view.subviews.flatMap { pickers($0) }
        }
        let dateControls = pickers(try XCTUnwrap(manualSheet.contentView))
        XCTAssertEqual(dateControls.count, 2)
        let style = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
        for (picker, value) in zip(dateControls, ["2025-12-15", "2026-01-02"]) {
            picker.dateValue = try style.parse(value)
            XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
            try await ui.settle(150)
        }
        let standard = StandardOntologyCatalog.tinyCLIPScenes
        func water(_ pack: StandardOntologyPackageInput) throws -> UUID {
            let installed = try tags.installStandardOntologyPackage(pack, timestampMs: 5)
            return try XCTUnwrap(installed.installedTags.first { $0.displayName == "水域" }).id
        }
        let personal = try tags.createTag(rawName: "水域", timestampMs: 6).id
        let scene = try water(standard)
        let legacy = try water(StandardOntologyCatalog.bundledSceneFixture)
        _ = try tags.batchAccept(tagID: personal, assetIDs: [movieID], timestampMs: 7)
        _ = try tags.batchReject(tagID: personal, assetIDs: [id], timestampMs: 8)
        _ = try tags.batchAccept(tagID: legacy, assetIDs: [movieID], timestampMs: 9)
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        let packageURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/TinyCLIPScenes")
        let client = AppSceneSuggestionClient(directory: packageURL, isEnabled: { true })
        let suggestions = try await client.suggestions(imageData: jpeg, requestID: UUID().uuidString,
            target: .standard(standard.capability.target))
        XCTAssertTrue(suggestions.contains { $0.conceptID == "scene.water" && $0.recommendedState == .suggested })
        let inserted = try review.replaceStandardSuggestions(assetID: id, contentRevision: revision,
            suggestions: suggestions, expectedTarget: standard.capability.target, createdAtMs: 11)
        XCTAssertGreaterThan(inserted, 0)
        // Seed an existing suggestion for the movie. This exercises review, not video classification.
        _ = try review.replaceStandardSuggestions(assetID: movieID, contentRevision: videoRevision,
            suggestions: suggestions, expectedTarget: standard.capability.target, createdAtMs: 11)
        try await next.search(SemanticFilters.parse(Data(#"{"year":2026,"scene":"scene.water","kind":"video"}"#.utf8)))
        XCTAssertEqual(next.result.matches.first?.suggestions.map(\.id), [scene])
        try await ui.settle()
        try await ui.press("播放", in: manualSheet)
        let clipViewer = try XCTUnwrap(manualSheet.attachedSheet)
        for _ in 0..<40 where workspace.videoViewingSession.state != .ready { try await ui.settle(100) }
        XCTAssertEqual(workspace.videoViewingSession.identity?.assetID, movieID)
        XCTAssertEqual(workspace.videoViewingSession.state, .ready)
        try ui.capture("review-clip", clipViewer)
        try await ui.press("拒绝建议「标准场景 · 水域」", in: clipViewer)
        for _ in 0..<50 where !next.result.matches.isEmpty { try await ui.settle(100) }
        XCTAssertTrue(next.result.matches.isEmpty)
        try await ui.press("返回候选", in: clipViewer)
        let sceneFilter = try SemanticFilters.parse(Data(#"{"year":2025,"scene":"scene.water"}"#.utf8))
        if localPort != nil {
            try await next.search(question: "找2025年标准场景为水域的照片")
            XCTAssertEqual(next.filters?.kind, "photo")
            XCTAssertNil(next.filters?.tag)
        } else {
            try await next.search(sceneFilter)
        }
        XCTAssertEqual(next.filters?.year, 2025)
        XCTAssertEqual(next.filters?.scene, "scene.water")
        try await ui.settle()
        try ui.capture("scene-pending", manualSheet)
        XCTAssertEqual(next.result.matches.map(\.id), [id])
        XCTAssertEqual(next.result.matches.first?.facts.pending, ["标准场景 · 水域"])
        let candidate = try XCTUnwrap(next.result.matches.first)
        XCTAssertEqual(candidate.suggestions.map(\.id), [scene])
        let suggestion = try XCTUnwrap(candidate.suggestions.first)
        // A stale preview must not apply the decision to a renamed tag or a different source.
        for expected in [(fixture.sourceID, "旧名"), (UUID(), suggestion.name)] {
            XCTAssertThrowsError(try tags.decidePending(tagID: scene, assetID: id, revision: revision,
                decision: .rejected, now: 12, expected: expected)) {
                XCTAssertEqual($0 as? CatalogQueryError, .tagUndoConflict)
            }
        }
        try await ui.press("查看", in: manualSheet)
        let preview = try XCTUnwrap(manualSheet.attachedSheet)
        try await ui.settle()
        try ui.capture("review-water", preview)
        try await ui.press("接受建议「标准场景 · 水域」", in: preview)
        for _ in 0..<50 where next.result.pendingCount != 0 { try await ui.settle(100) }
        XCTAssertEqual(next.result.matches.first?.facts.scenes, ["scene.water"])
        XCTAssertEqual(next.result.matches.first?.suggestions, [])
        try ui.capture("review-accepted", preview)
        try await ui.press("返回候选", in: preview)

        try await ui.press("已用标签", in: manualSheet)
        let picker = try XCTUnwrap(manualSheet.attachedSheet)
        try ui.capture("used-tags", picker)
        try await ui.press("填入标签「片头」", in: picker)
        XCTAssertEqual(next.filters?.scene, "scene.water")
        try await ui.press("本机查找", in: manualSheet)
        XCTAssertEqual(next.filters?.tag, "片头")
        try ui.capture("manual-days", manualSheet)
        XCTAssertEqual(next.result.matches.map(\.id), [id, movieID])
        XCTAssertNil(next.grant)
        try await ui.press("已用标签", in: manualSheet)
        try await ui.press("填入标签「标准场景 · 水域」", in: XCTUnwrap(manualSheet.attachedSheet))
        try await ui.press("本机查找", in: manualSheet)
        XCTAssertEqual(next.filters?.tag, "片头")
        XCTAssertEqual(next.filters?.scene, "scene.water")
        XCTAssertEqual(next.result.matches.map(\.id), [id])
        XCTAssertEqual(next.result.matches.first?.facts.scenes, ["scene.water"])
        XCTAssertEqual(next.result.pendingCount, 0)
        try ui.capture("scene-result", manualSheet)
        try await ui.press("允许本机 Agent 查询所选来源", in: manualSheet)
        let scoped = try XCTUnwrap(next.grant)
        let days = ["--from", "2025-12-15", "--to", "2026-01-02"]
        let usage = try await Self.agentTags(grant: scoped, dates: days).filter { $0.name == "水域" }
        XCTAssertEqual(usage.count, 3)
        XCTAssertTrue(usage.contains(.init(name: "水域", photo: 1, video: 0, scene: "scene.water")))
        XCTAssertTrue(usage.contains(.init(name: "水域", photo: 0, video: 1, scene: "legacy.scene.water")))
        XCTAssertTrue(usage.contains(.init(name: "水域", photo: 0, video: 1)))
        let request = ["query"] + days
        _ = try await Self.runAgent(grant: scoped, args: request + ["--tag", "水域"])
        XCTAssertEqual(next.result.matches.map(\.id), [movieID])
        _ = try await Self.runAgent(grant: scoped, args: request + ["--scene", "legacy.scene.water"])
        XCTAssertEqual(next.result.matches.map(\.id), [movieID])
        let byScene = request + ["--scene", "scene.water"]
        _ = try await Self.runAgent(grant: scoped, args: byScene + ["--tag", "水域"])
        XCTAssertTrue(next.result.matches.isEmpty)
        _ = try await Self.runAgent(grant: scoped, args: byScene + ["--tag", "片头"])
        XCTAssertEqual(next.result.matches.map(\.id), [id])
        try await ui.settle()
        try await ui.press("选择 river.jpg", in: manualSheet)
        try await ui.press("仅允许预览", in: manualSheet)
        _ = try tags.batchReject(tagID: scene, assetIDs: [id], timestampMs: 13)
        _ = try await Self.runAgent(grant: scoped, args: ["preview", root.path], valid: false)
        try await ui.press("完成", in: manualSheet)
    }
}


/// AppKit accessibility actions scoped to a window owned by the isolated test process.
@MainActor
struct SyntheticWindowControls {
    func settle(_ ms: Int = 450) async throws {
        for _ in 0..<(ms / 50) {
            LibraryVideoViewingTests.processPendingAppKitEvents()
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    func nodes(_ parent: NSWindow) -> [AnyObject] {
        var found = [AnyObject]()
        func visit(_ node: AnyObject, _ depth: Int) {
            guard depth < 28, found.count < 800 else { return }
            found.append(node)
            for child in node.accessibilityChildren?() ?? [] {
                visit(child as AnyObject, depth + 1)
            }
        }
        visit(parent, 0)
        if found.count < 4 || found.contains(where: { $0.accessibilityRole?() == .outline }) {
            func subviews(_ view: NSView) {
                visit(view, 0)
                for child in view.subviews { subviews(child) }
            }
            if let view = parent.contentView { subviews(view) }
        }
        return found
    }
    func capture(_ name: String, _ parent: NSWindow) throws {
        guard ProcessInfo.processInfo.environment["IMAGEALL_TEST_CAPTURE"] == "1" else { return }
        let png = try renderedPNG(parent)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID()).png")
        try png.write(to: url, options: .withoutOverwriting)
        print(name, url.path)
    }
    func renderedPNG(_ parent: NSWindow) throws -> Data {
        let host = try XCTUnwrap(parent.contentView)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let context = NSGraphicsContext(bitmapImageRep: bitmap)?.cgContext, let layer = host.layer {
            context.setFillColor(NSColor.windowBackgroundColor.cgColor)
            context.fill(host.bounds)
            context.translateBy(x: 0, y: host.bounds.height)
            context.scaleBy(x: 1, y: -1)
            layer.render(in: context)
        }
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func press(_ label: String, in parent: NSWindow) async throws {
        var elements = nodes(parent)
        for _ in 0..<10 where !elements.contains(where: { $0.accessibilityLabel?() == label || $0.accessibilityTitle?() == label }) {
            try await settle(100)
            elements = nodes(parent)
        }
        let button = elements.first { $0.accessibilityLabel?() == label || $0.accessibilityTitle?() == label }
        if button == nil {
            try capture("missing", parent)
            print("Missing", label, elements.prefix(80).map {
                ($0.accessibilityRole?()?.rawValue ?? "?") + "/" + ($0.accessibilityLabel?() ?? $0.accessibilityTitle?() ?? "")
            })
        }
        let target = try XCTUnwrap(button, label)
        // AppKit alert buttons can return false even when the action runs.
        _ = target.accessibilityPerformPress?()
        try await settle()
    }
}
