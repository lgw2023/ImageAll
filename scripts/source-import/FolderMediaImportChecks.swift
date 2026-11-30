import Foundation
import Darwin

@main struct Checks {
    static func main() throws {
        let fm = FileManager.default
        if CommandLine.arguments.count == 6, CommandLine.arguments[1] == "--copy-fixture" {
            let args = CommandLine.arguments
            guard let id = UUID(uuidString: args[5]) else { throw FolderMediaImportError.invalidInput }
            _ = try FolderMediaImporter.run(inputs: [URL(fileURLWithPath: args[2])], root: URL(fileURLWithPath: args[3]),
                journal: FolderImportJournal(directory: URL(fileURLWithPath: args[4]), sourceID: id))
            return
        }
        let base = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ImageAll-Import-Checks-" + UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("destination")
        let journal = FolderImportJournal(directory: base.appendingPathComponent("Receipts"), sourceID: UUID())
        let input = base.appendingPathComponent("input")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        try fm.createDirectory(at: input.appendingPathComponent("nested"), withIntermediateDirectories: true)
        let original = root.appendingPathComponent("same.jpg")
        try Data("existing".utf8).write(to: original)
        let first = input.appendingPathComponent("same.jpg")
        let second = input.appendingPathComponent("nested/same.jpg")
        try Data(repeating: 0x41, count: 2_100_000).write(to: first)
        try Data("second".utf8).write(to: second)
        try Data("skip".utf8).write(to: input.appendingPathComponent("notes.txt"))
        try fm.createSymbolicLink(at: input.appendingPathComponent("link.jpg"), withDestinationURL: first)
        let result = try FolderMediaImporter.run(inputs: [input, first], root: root, journal: journal)
        precondition(result.count == 2)
        precondition(tryData(original) == Data("existing".utf8))
        precondition(tryData(result.directory.appendingPathComponent("1-input/same.jpg")) == tryData(first))
        precondition(tryData(result.directory.appendingPathComponent("1-input/nested/same.jpg")) == tryData(second))
        let repeatBatch = try FolderMediaImporter.run(inputs: [first, second], root: root, journal: journal)
        precondition(repeatBatch.count == 2 && repeatBatch.directory != result.directory)
        func rejects(_ inputs: [URL]) throws {
            let before = try fm.contentsOfDirectory(atPath: root.path).sorted()
            do { _ = try FolderMediaImporter.run(inputs: inputs, root: root, journal: journal); fatalError("expected rejection") } catch { }
            let after = try fm.contentsOfDirectory(atPath: root.path).sorted()
            precondition(after == before)
        }
        try rejects([root]); try rejects([base]); try rejects([input.appendingPathComponent("link.jpg")])
        try rejects([input.appendingPathComponent("notes.txt")])
        let package = base.appendingPathComponent("test.photoslibrary")
        try fm.createDirectory(at: package, withIntermediateDirectories: false)
        try rejects([package])
        // A non-regular file after a valid copy must roll back this entire staging batch.
        let fifo = input.appendingPathComponent("broken.jpg")
        precondition(mkfifo(fifo.path, 0o600) == 0)
        try rejects([first, fifo])
        // Explicit missing second input is rejected before publication.
        try rejects([first, base.appendingPathComponent("missing.jpg")])
        // Snapshot the durable record while the writer holds it, then replay the state
        // a restart sees after the publication rename and before receipt retirement.
        var saved: (URL, Data)?
        let recoveredPublication = try journal.publish(root: root) { media in
            let token = String(media.deletingLastPathComponent().lastPathComponent.dropFirst(".imageall-import-".count))
            let receipt = journal.directory.appendingPathComponent(journal.sourceID.uuidString).appendingPathComponent(token)
            saved = (receipt, try Data(contentsOf: receipt))
            try Data("published".utf8).write(to: media.appendingPathComponent("published.jpg"))
            return 1
        }
        guard let saved else { throw FolderMediaImportError.changed }
        try saved.1.write(to: saved.0)
        let pending = try journal.interrupted(root: root)
        precondition(pending.isEmpty && !fm.fileExists(atPath: saved.0.path))
        precondition(tryData(recoveredPublication.directory.appendingPathComponent("published.jpg")) == Data("published".utf8))
        try interruptAndRecover(base: base, root: root, journal: journal)
        print("PASS: copy + hash, hierarchy, overlap dedup, same names, originals preserved, overlap/link/package/empty/missing rejection and staging cleanup")
    }
    static func interruptAndRecover(base: URL, root: URL, journal: FolderImportJournal) throws {
        let fm = FileManager.default
        let input = base.appendingPathComponent("interrupt.mov")
        fm.createFile(atPath: input.path, contents: nil)
        let file = try FileHandle(forWritingTo: input)
        try file.truncate(atOffset: 128 * 1024 * 1024)
        try file.close()
        let unknown = root.appendingPathComponent(".imageall-import-" + UUID().uuidString)
        try fm.createDirectory(at: unknown, withIntermediateDirectories: false)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--copy-fixture", input.path, root.path, journal.directory.path, journal.sourceID.uuidString]
        try child.run()
        defer { if child.isRunning { kill(child.processIdentifier, SIGKILL); child.waitUntilExit() } }
        let records = journal.directory.appendingPathComponent(journal.sourceID.uuidString)
        var batch: UUID?
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, child.isRunning {
            for name in try fm.contentsOfDirectory(atPath: records.path) {
                guard let id = UUID(uuidString: name) else { continue }
                let path = root.appendingPathComponent(".imageall-import-" + name + "/media/1-interrupt.mov").path
                if let size = (try? fm.attributesOfItem(atPath: path)[.size]) as? NSNumber, size.int64Value > 0 {
                    batch = id; break
                }
            }
            if batch != nil { break }
            usleep(1000)
        }
        guard let batch else { throw FolderMediaImportError.changed }
        guard kill(child.processIdentifier, SIGSTOP) == 0 else { throw FolderMediaImportError.changed }
        let active = try journal.interrupted(root: root)
        precondition(active.isEmpty)
        do { try journal.clean(root: root, id: batch); fatalError("live writer") } catch { }
        guard kill(child.processIdentifier, SIGKILL) == 0 else { throw FolderMediaImportError.changed }
        child.waitUntilExit()
        precondition(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL)
        let other = base.appendingPathComponent("other")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        do { try journal.clean(root: other, id: batch); fatalError("wrong source root") } catch { }
        let remounted = base.appendingPathComponent("remounted")
        try fm.moveItem(at: root, to: remounted)
        defer { try? fm.moveItem(at: remounted, to: root) }
        let found = try journal.interrupted(root: remounted)
        precondition(found.count == 1 && found[0].id == batch && found[0].allocatedBytes > 0)
        let before = try fm.contentsOfDirectory(atPath: remounted.path)
        try journal.clean(root: remounted, id: batch)
        try journal.clean(root: remounted, id: batch)
        let after = try fm.contentsOfDirectory(atPath: remounted.path)
        precondition(Set(before).subtracting(after) == [".imageall-import-" + batch.uuidString])
        precondition(after.contains(unknown.lastPathComponent) && after.contains("same.jpg"))
        let remaining = try journal.interrupted(root: remounted)
        precondition(remaining.isEmpty)
        print("SIGKILL 9; refused active writer/wrong root; rediscovered after root rename; removed", found[0].allocatedBytes, "allocated bytes; originals, prior published batches and unknown directory retained")
    }
    static func tryData(_ url: URL) -> Data { try! Data(contentsOf: url) }
}
