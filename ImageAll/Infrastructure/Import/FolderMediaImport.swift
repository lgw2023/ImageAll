import Foundation
import CryptoKit
import Darwin

struct FolderMediaImportResult: Sendable {
    let count: Int
    let directory: URL
}

enum FolderMediaImportError: LocalizedError {
    case invalidInput, overlap, empty, changed
    var errorDescription: String? {
        switch self {
        case .invalidInput: "无法读取所选媒体；不支持符号链接、替身或照片图库包。"
        case .overlap: "输入与目标来源重叠，请选择来源目录之外的文件或文件夹。"
        case .empty: "所选范围没有支持的照片或视频。"
        case .changed: "复制期间文件或目录发生变化，本批未加入来源，请重试。"
        }
    }
}

/// Copies into a hidden, uniquely owned batch; only a verified complete batch is published.
struct FolderMediaImporter {
    static func run(inputs: [URL], root: URL) throws -> FolderMediaImportResult {
        let fm = FileManager.default
        try validate(root)
        let root = try canonical(root)
        var selected: [URL] = []
        for input in inputs.sorted(by: { $0.path.count < $1.path.count }) {
            try validate(input)
            let input = try canonical(input)
            guard !contains(root, input), !contains(input, root) else { throw FolderMediaImportError.overlap }
            if !selected.contains(where: { contains($0, input) }) { selected.append(input) }
        }
        let token = UUID().uuidString
        let staging = root.appendingPathComponent(".imageall-import-" + token)
        let destination = root.appendingPathComponent("导入-" + token)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        var published = false
        defer { if !published { try? fm.removeItem(at: staging) } }
        var count = 0
        for (index, input) in selected.enumerated() {
            let values = try input.resourceValues(forKeys: [.isDirectoryKey])
            let prefix = "\(index + 1)-" + input.lastPathComponent
            if values.isDirectory == true {
                var enumerationError: Error?
                guard let enumerator = fm.enumerator(at: input, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey], options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, error in enumerationError = error; return false }) else { throw FolderMediaImportError.invalidInput }
                for case let file as URL in enumerator {
                    let info = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .isAliasFileKey])
                    if info.isSymbolicLink == true || info.isAliasFile == true || info.isPackage == true || file.pathExtension.lowercased() == "photoslibrary" {
                        if info.isDirectory == true { enumerator.skipDescendants() }
                        continue
                    }
                    if info.isDirectory == true { continue }
                    if ApprovedSourceMediaTypes.shouldSkipUnsupportedFileName(file.lastPathComponent) { continue }
                    let relative = file.pathComponents.dropFirst(input.pathComponents.count).joined(separator: "/")
                    try copy(file, to: staging.appendingPathComponent(prefix).appendingPathComponent(relative))
                    count += 1
                }
                if let enumerationError { throw enumerationError }
            } else if !ApprovedSourceMediaTypes.shouldSkipUnsupportedFileName(input.lastPathComponent) {
                try copy(input, to: staging.appendingPathComponent(prefix)); count += 1
            }
        }
        guard count > 0 else { throw FolderMediaImportError.empty }
        try validate(root)
        try fm.moveItem(at: staging, to: destination)
        published = true
        return .init(count: count, directory: destination)
    }

    private static func canonical(_ url: URL) throws -> URL {
        guard let path = realpath(url.path, nil) else { throw FolderMediaImportError.invalidInput }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }

    private static func contains(_ parent: URL, _ child: URL) -> Bool {
        child.pathComponents.starts(with: parent.pathComponents)
    }

    private static func validate(_ url: URL) throws {
        var current = url
        while current.path != "/" {
            let values = try current.resourceValues(forKeys: [.isSymbolicLinkKey, .isAliasFileKey, .isPackageKey])
            guard values.isSymbolicLink != true, values.isAliasFile != true,
                  values.isPackage != true, current.pathExtension.lowercased() != "photoslibrary" else { throw FolderMediaImportError.invalidInput }
            current.deleteLastPathComponent()
        }
    }

    private static func copy(_ source: URL, to target: URL) throws {
        try validate(source)
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw FolderMediaImportError.invalidInput }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG else { throw FolderMediaImportError.invalidInput }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try validate(target.deletingLastPathComponent())
        let outFD = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard outFD >= 0 else { throw FolderMediaImportError.invalidInput }
        let output = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
        var hash = SHA256()
        while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
            try output.write(contentsOf: data); hash.update(data: data)
        }
        try output.synchronize(); try output.close()
        var after = stat()
        guard fstat(fd, &after) == 0, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw FolderMediaImportError.changed }
        let check = try FileHandle(forReadingFrom: target)
        defer { try? check.close() }
        var copiedHash = SHA256()
        while let data = try check.read(upToCount: 1024 * 1024), !data.isEmpty { copiedHash.update(data: data) }
        guard hash.finalize() == copiedHash.finalize() else { throw FolderMediaImportError.changed }
    }
}
