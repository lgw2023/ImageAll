import Foundation
import Darwin

@main struct Checks {
    static func main() throws {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ImageAll-Import-Checks-" + UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("destination")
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
        let result = try FolderMediaImporter.run(inputs: [input, first], root: root)
        precondition(result.count == 2)
        precondition(tryData(original) == Data("existing".utf8))
        precondition(tryData(result.directory.appendingPathComponent("1-input/same.jpg")) == tryData(first))
        precondition(tryData(result.directory.appendingPathComponent("1-input/nested/same.jpg")) == tryData(second))
        let repeatBatch = try FolderMediaImporter.run(inputs: [first, second], root: root)
        precondition(repeatBatch.count == 2 && repeatBatch.directory != result.directory)
        func rejects(_ inputs: [URL]) throws {
            let before = try fm.contentsOfDirectory(atPath: root.path).sorted()
            do { _ = try FolderMediaImporter.run(inputs: inputs, root: root); fatalError("expected rejection") } catch { }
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
        print("PASS: copy + hash, hierarchy, overlap dedup, same names, originals preserved, overlap/link/package/empty/missing rejection and staging cleanup")
    }
    static func tryData(_ url: URL) -> Data { try! Data(contentsOf: url) }
}
