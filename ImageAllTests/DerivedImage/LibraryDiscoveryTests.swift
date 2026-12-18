import AppKit
import SwiftUI
import Foundation
import GRDB
import XCTest
@testable import ImageAll

final class LibraryDiscoveryTests: XCTestCase {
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
        _ = try await run(["delivery", env.root.path], valid: false)
        let preview = try await run(["preview", env.root.path])
        XCTAssertTrue(preview.contains(".jpg"))
        if video {
            let source = LibrarySourceSummary(id: env.sourceID, displayName: "合成素材", state: .active)
            let poster = try await media.loadStoryImage(assetID: env.assetID)
            let workspace = LibraryWorkspaceModel(
                service: FakeLibraryWorkspaceService(connectedSource: source, reconciledItems: [],
                                                     startsConnected: true, thumbnailData: poster),
                discovery: session, idlePrewarmInstallEventMonitor: false)
            await workspace.start()
            XCTAssertEqual(workspace.sources.map(\.id), [env.sourceID])
            let size = NSSize(width: 940, height: 660)
            let host = NSHostingView(rootView: LibraryDiscoveryView(session: session, model: workspace)
                .frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "ImageAll · 合成取材验证"
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(550))
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 1000)
            if ProcessInfo.processInfo.environment["IMAGEALL_TEST_CAPTURE"] == "1" {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("discovery-\(UUID()).png")
                try png.write(to: url, options: .withoutOverwriting)
            }
        }
        session.allow(.delivery)
        let delivered = try await run(["delivery", env.root.path])
        let entries = try JSONDecoder().decode([[String: String]].self, from: Data(delivered.utf8))
        let copy = URL(fileURLWithPath: try XCTUnwrap(entries.first?["path"]))
        if video { XCTAssertEqual(try Data(contentsOf: copy), original) }
        else { XCTAssertNotNil(NSImage(contentsOf: copy)) }
        try Self.checkDecodeIfConfigured(copy)
        _ = try tags.batchReject(tagID: beach.id, assetIDs: [env.assetID], timestampMs: 300)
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
        _ = try await run(query, valid: false)
        XCTAssertEqual(try Data(contentsOf: file), original)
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
        XCTAssertThrowsError(try FeedbackEvaluation.compare(Array(samples.dropLast()), threshold: 0))
    }
}

extension LibraryDiscoveryTests {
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
                    assert body['messages'][-1]['content'] == '帮我剪辑一个今年在泰国海边的小短片'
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
        let filters = try await SemanticSearch.interpret("帮我剪辑一个今年在泰国海边的小短片", provider: provider)
        let result = try LibraryDiscovery(database: env.database).search(filters, source: env.sourceID)
        XCTAssertEqual(result.matches.map(\.id), [env.assetID])
        XCTAssertEqual(result.pendingCount, 0)
        let app = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let map = try XCTUnwrap(LibraryDiscovery.countryPolygon("泰国", bundle: XCTUnwrap(Bundle(url: app))))
        XCTAssertTrue(map.contains(CGPoint(x: 100.5, y: 13.75), using: .evenOdd))
        XCTAssertFalse(map.contains(CGPoint(x: 139.7, y: 35.7), using: .evenOdd))
    }
}
