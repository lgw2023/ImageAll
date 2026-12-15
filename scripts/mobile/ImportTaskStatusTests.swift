import Foundation
import ImageAllRemoteProtocol

@main
struct ImportTaskStatusTests {
    static func main() throws {
        var record = LocalShareTaskRecord()
        let selection = Set((0..<2_889).map { _ in UUID() })
        try record.begin(selectionIDs: selection, includeAlbumCatalog: true,
            hostID: UUID().uuidString, fingerprint: "synthetic-pin", target: "Fixture Mac", intent: .sealReceived)
        try record.bind(sourceInstallID: UUID(), sourceEpoch: UUID())
        try record.bind(migrationID: UUID())
        // Decode a synthetic seal receipt just as a network response would.
        let json: [String: Any] = ["migrationID": record.migrationID!.uuidString,
            "manifestSHA256": String(repeating: "a", count: 64), "itemCount": 2_866,
            "resourceCount": 4_169, "verifiedBytes": 100]
        let receipt = try JSONDecoder().decode(ImageAllMigrationTransferSealReceipt.self,
            from: JSONSerialization.data(withJSONObject: json))
        try record.receive(receipt)
        let query = record.statusQuery!
        func ui(_ task: LocalShareTask, connected: Bool = true, targetMatches: Bool = true) -> LocalSharePresentation {
            .resolve(task: task, selectedCount: 2_889, canReadPhotos: true, needsFullAccess: false,
                connected: connected, awaitingConsent: false, otherWork: false, selectionMatches: true,
                targetMatches: targetMatches)
        }
        for phase in [RemoteImportTaskStatus.Phase.awaitingImport, .verifying, .publishing, .needsAttention, .browsable] {
            try record.observe(.init(query: query, phase: phase, sourceID: phase == .browsable ? UUID() : nil,
                                     itemCount: 2_866))
            precondition(record.task.phase == .received && record.taskID == query.taskID)
            let presentation = ui(record.task)
            precondition(presentation.action == .macNextStep && !presentation.canDisconnectPhone)
            precondition(presentation.confirmedMacPhase == phase)
            precondition(!presentation.message.contains("保留待处理"))
        }
        precondition(ui(record.task).title == "已导入 Mac · 可浏览")
        precondition(ui(record.task, connected: false).action == .connect)
        let restored = try JSONDecoder().decode(LocalShareTaskRecord.self, from: JSONEncoder().encode(record)).restored()
        precondition(restored.statusQuery == query && restored.task.macStatus == nil)
        precondition(ui(restored.task).title == "Mac 已接收 · 状态待核对")
        func rejects(_ value: RemoteImportTaskStatus) {
            do { try record.observe(value); preconditionFailure("must reject stale/mismatched status") }
            catch {}
        }
        rejects(.init(query: .init(taskID: UUID(), migrationID: query.migrationID,
            sourceInstallID: query.sourceInstallID, sourceEpoch: query.sourceEpoch,
            manifestSHA256: query.manifestSHA256), phase: .browsable, sourceID: UUID(), itemCount: 2_866))
        rejects(.init(query: query, phase: .browsable, sourceID: UUID(), itemCount: 2_889))
        record.task.pause(reason: .userRequested)
        rejects(.init(query: query, phase: .browsable, sourceID: UUID(), itemCount: 2_866))
        precondition(record.task.pauseReason == .userRequested && record.task.phase == .paused)
        print("PASS: task/batch binding, five Mac stages, subset, cold reload, stale response and pause protection")

        var handoff = restored
        let handoffJSON = json.merging(["hostProcessingVersion": 1]) { _, new in new }
        let handoffReceipt = try JSONDecoder().decode(ImageAllMigrationTransferSealReceipt.self,
            from: JSONSerialization.data(withJSONObject: handoffJSON))
        try handoff.receive(handoffReceipt)
        let stages: [(RemoteImportTaskStatus.Phase, String)] = [
            (.awaitingImport, "Mac 已接管 · 等待入库"),
            (.verifying, "Mac 正在验证与入库"),
            (.publishing, "Mac 正在发布来源"),
            (.needsAttention, "Mac 导入需要处理"),
            (.browsable, "已导入 Mac · 可浏览"),
        ]
        for (phase, title) in stages {
            try handoff.observe(.init(query: query, phase: phase, sourceID: phase == .browsable ? UUID() : nil,
                                      itemCount: 2_866))
            let presentation = ui(handoff.task)
            precondition(presentation.title == title && presentation.confirmedMacPhase == phase)
            precondition(presentation.canDisconnectPhone && presentation.action == .macNextStep)
            precondition(!presentation.isError && presentation.needsMacAttention == (phase == .needsAttention))
            for notCurrent in [ui(handoff.task, connected: false), ui(handoff.task, targetMatches: false)] {
                precondition(notCurrent.title == "Mac 已接管 · 状态待刷新" && notCurrent.canDisconnectPhone)
                precondition(notCurrent.confirmedMacPhase == nil && !notCurrent.needsMacAttention)
            }
        }
        let handoffReloaded = try JSONDecoder().decode(LocalShareTaskRecord.self,
            from: JSONEncoder().encode(handoff)).restored()
        precondition(handoffReloaded.statusQuery == query && handoffReloaded.task.macStatus == nil)
        precondition(ui(handoffReloaded.task).canDisconnectPhone && ui(handoffReloaded.task).confirmedMacPhase == nil)
        print("PASS: v1 receipt independently enables disconnect; validated Mac phases distinguish needs action from transfer failure; offline, other host and cold reload show no old phase")
    }
}
