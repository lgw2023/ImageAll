import Darwin
import Foundation

struct InterruptedFolderImport: Identifiable, Equatable, Sendable {
    let id: UUID
    let allocatedBytes: Int64
}

/// The local receipt is independent of the removable volume. Only the payload moves
/// on publication, so a crash after rename cannot turn published media into garbage.
struct FolderImportJournal: Sendable {
    let directory: URL
    let sourceID: UUID

    private struct Identity: Codable, Equatable {
        let inode: UInt64
        let born: Int
        let nanos: Int

        init(_ info: stat) {
            inode = info.st_ino
            born = info.st_birthtimespec.tv_sec
            nanos = info.st_birthtimespec.tv_nsec
        }
    }

    private struct Receipt: Codable {
        let version: Int
        let source: UUID
        let batch: UUID
        let volume: String
        let relativeRoot: [String]
        let proof: UUID?
        let root: Identity
        let wrapper: Identity
        let payload: Identity
    }

    private var receipts: URL { directory.appendingPathComponent(sourceID.uuidString) }
    private func receiptURL(_ id: UUID) -> URL { receipts.appendingPathComponent(id.uuidString) }
    private func wrapperName(_ id: UUID) -> String { ".imageall-import-" + id.uuidString }
    private func publishedName(_ id: UUID) -> String { "导入-" + id.uuidString }

    /// Reject a replaced journal or source directory before enumerating or creating receipts.
    private func prepareReceipts(create: Bool) throws -> Bool {
        for folder in [directory, receipts] {
            if create, mkdir(folder.path, 0o700) != 0, errno != EEXIST { throw FolderMediaImportError.changed }
            var info = stat()
            if lstat(folder.path, &info) != 0 {
                if !create, errno == ENOENT { return false }
                throw FolderMediaImportError.changed
            }
            guard (info.st_mode & S_IFMT) == S_IFDIR else { throw FolderMediaImportError.changed }
        }
        return true
    }

    private func withDirectory<T>(_ parent: Int32, _ name: String, _ body: (Int32, stat) throws -> T) throws -> T {
        let fd = openat(parent, name, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw FolderMediaImportError.changed }
        return try body(fd, info)
    }

    private let proofName = ".imageall-owner"

    private func relativePath(_ root: URL, volume: URL?) throws -> [String] {
        guard let volume else { throw FolderMediaImportError.changed }
        let components = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let base = volume.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard components.starts(with: base) else { throw FolderMediaImportError.changed }
        return Array(components.dropFirst(base.count))
    }

    private func writeProof(_ token: UUID, in payload: Int32) throws {
        let fd = openat(payload, proofName, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw FolderMediaImportError.changed }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: Data(token.uuidString.utf8))
        try file.synchronize()
    }

    private func verifyProof(_ token: UUID, in payload: Int32) throws {
        let fd = openat(payload, proofName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw FolderMediaImportError.changed }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size == 36,
              try file.read(upToCount: 37) == Data(token.uuidString.utf8) else { throw FolderMediaImportError.changed }
    }

    private func publishPayload(from wrapper: Int32, to root: Int32, name: String) throws {
        if renameatx_np(wrapper, "media", root, name, UInt32(RENAME_EXCL)) == 0 { return }
        guard errno == ENOTSUP else { throw FolderMediaImportError.changed }
        // exFAT lacks RENAME_EXCL. Reserve this exact new name exclusively; rename
        // may replace only an empty directory. Never fall back to a recursive copy.
        guard mkdirat(root, name, 0o700) == 0 else { throw FolderMediaImportError.changed }
        try withDirectory(root, name) { _, info in
            let reservation = Identity(info)
            guard try matches(root, name, identity: reservation) else { throw FolderMediaImportError.changed }
            if renameat(wrapper, "media", root, name) != 0 {
                if try matches(root, name, identity: reservation) { _ = unlinkat(root, name, AT_REMOVEDIR) }
                throw FolderMediaImportError.changed
            }
        }
    }

    func publish(root: URL, copy: (URL) throws -> Int) throws -> FolderMediaImportResult {
        let fm = FileManager.default
        let volume = try root.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey, .volumeSupportsPersistentIDsKey])
        let proof = volume.volumeSupportsPersistentIDs == true ? nil : UUID()
        let rootPath = proof == nil ? [] : try relativePath(root, volume: volume.volume)
        _ = try prepareReceipts(create: true)
        let id = UUID()
        let record = receiptURL(id)
        let fd = open(record.path, O_RDWR | O_CREAT | O_EXCL | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw FolderMediaImportError.changed }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            var info = stat()
            if fstat(fd, &info) == 0, info.st_size == 0 { try? fm.removeItem(at: record) }
            try? file.close()
        }
        let wrapper = wrapperName(id)
        return try withDirectory(AT_FDCWD, root.path) { rootFD, rootInfo in
            guard mkdirat(rootFD, wrapper, 0o700) == 0 else { throw FolderMediaImportError.changed }
            return try withDirectory(rootFD, wrapper) { wrapperFD, wrapperInfo in
                defer {
                    if (try? matches(rootFD, wrapper, identity: Identity(wrapperInfo))) == true,
                       unlinkat(rootFD, wrapper, AT_REMOVEDIR) == 0 { try? fm.removeItem(at: record) }
                }
                guard mkdirat(wrapperFD, "media", 0o700) == 0 else { throw FolderMediaImportError.changed }
                return try withDirectory(wrapperFD, "media") { payloadFD, payloadInfo in
                    let receipt = Receipt(version: 1, source: sourceID, batch: id, volume: volume.volumeUUIDString ?? "",
                                          relativeRoot: rootPath, proof: proof,
                                          root: Identity(rootInfo), wrapper: Identity(wrapperInfo), payload: Identity(payloadInfo))
                    do {
                        if let proof { try writeProof(proof, in: payloadFD) }
                        try file.write(contentsOf: JSONEncoder().encode(receipt))
                        try file.synchronize()
                        let folder = root.appendingPathComponent(wrapper).appendingPathComponent("media")
                        let count = try copy(folder)
                        guard try matches(wrapperFD, "media", identity: receipt.payload),
                              try matches(rootFD, wrapper, identity: receipt.wrapper) else { throw FolderMediaImportError.changed }
                        try publishPayload(from: wrapperFD, to: rootFD, name: publishedName(id))
                        // Publication committed. A force quit here may leave the small hidden
                        // proof with the published batch; recovery never opens that directory.
                        if proof != nil { _ = unlinkat(payloadFD, proofName, 0) }
                        return .init(count: count, directory: root.appendingPathComponent(publishedName(id)))
                    } catch {
                        _ = try? walk(payloadFD, device: payloadInfo.st_dev, remove: true)
                        if (try? matches(wrapperFD, "media", identity: receipt.payload)) == true {
                            _ = unlinkat(wrapperFD, "media", AT_REMOVEDIR)
                        }
                        throw error
                    }
                }
            }
        }
    }

    func interrupted(root: URL) throws -> [InterruptedFolderImport] {
        guard try prepareReceipts(create: false) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(atPath: receipts.path)
        return try files.sorted().compactMap { name in
            guard let id = UUID(uuidString: name), name == id.uuidString else { return nil }
            do { return try inspect(root: root, id: id, remove: false) }
            catch let error as POSIXError where [.EWOULDBLOCK, .ENOENT].contains(error.code) { return nil }
            catch FolderMediaImportError.changed { return nil }
        }
    }

    func clean(root: URL, id: UUID) throws {
        guard try prepareReceipts(create: false) else { return }
        _ = try inspect(root: root, id: id, remove: true)
    }

    private func matches(_ parent: Int32, _ name: String, identity: Identity) throws -> Bool {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw FolderMediaImportError.changed
        }
        return (info.st_mode & S_IFMT) == S_IFDIR && Identity(info) == identity
    }

    private func inspect(root: URL, id: UUID, remove: Bool) throws -> InterruptedFolderImport? {
        let record = receiptURL(id)
        let fd = open(record.path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT && remove { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var recordInfo = stat()
        guard fstat(fd, &recordInfo) == 0, (recordInfo.st_mode & S_IFMT) == S_IFREG,
              recordInfo.st_nlink == 1, (1...4096).contains(recordInfo.st_size),
              let bytes = try file.read(upToCount: 4096),
              let r = try? JSONDecoder().decode(Receipt.self, from: bytes),
              r.version == 1, r.batch == id, r.source == sourceID, !r.volume.isEmpty,
              try root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString == r.volume
        else { throw FolderMediaImportError.changed }
        return try withDirectory(AT_FDCWD, root.path) { rootFD, rootInfo in
            func sameDirectory(_ current: stat, as saved: Identity) -> Bool {
                let actual = Identity(current)
                if r.proof == nil { return actual == saved }
                // exFAT assigns file numbers at lookup time. Pair the volume-relative
                // path and birth time with an independently stored random payload proof.
                return (current.st_mode & S_IFMT) == S_IFDIR && actual.born == saved.born && actual.nanos == saved.nanos
            }
            guard sameDirectory(rootInfo, as: r.root) else { throw FolderMediaImportError.changed }
            if r.proof != nil {
                let volume = try root.resourceValues(forKeys: [.volumeURLKey]).volume
                guard try relativePath(root, volume: volume) == r.relativeRoot else { throw FolderMediaImportError.changed }
            }
            let wrapper = wrapperName(id)
            var wrapperStat = stat()
            if fstatat(rootFD, wrapper, &wrapperStat, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
                try FileManager.default.removeItem(at: record)
                return nil
            }
            return try withDirectory(rootFD, wrapper) { wrapperFD, info in
                guard sameDirectory(info, as: r.wrapper) else { throw FolderMediaImportError.changed }
                var payloadStat = stat()
                if fstatat(wrapperFD, "media", &payloadStat, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
                    guard unlinkat(rootFD, wrapper, AT_REMOVEDIR) == 0 else { throw FolderMediaImportError.changed }
                    try FileManager.default.removeItem(at: record)
                    return nil
                }
                return try withDirectory(wrapperFD, "media") { payloadFD, payload in
                    guard sameDirectory(payload, as: r.payload) else { throw FolderMediaImportError.changed }
                    if let proof = r.proof { try verifyProof(proof, in: payloadFD) }
                    let bytes = try walk(payloadFD, device: payload.st_dev, remove: remove,
                                         preserving: r.proof == nil ? nil : proofName)
                    if remove {
                        if r.proof != nil {
                            guard unlinkat(payloadFD, proofName, 0) == 0 else { throw FolderMediaImportError.changed }
                        }
                        guard try matches(wrapperFD, "media", identity: Identity(payload)),
                              unlinkat(wrapperFD, "media", AT_REMOVEDIR) == 0,
                              try matches(rootFD, wrapper, identity: Identity(info)),
                              unlinkat(rootFD, wrapper, AT_REMOVEDIR) == 0 else { throw FolderMediaImportError.changed }
                        try FileManager.default.removeItem(at: record)
                    }
                    return InterruptedFolderImport(id: id, allocatedBytes: bytes)
                }
            }
        }
    }

    /// Traverse relative to held descriptors. Never follow links or descend onto another volume.
    private func walk(_ fd: Int32, device: dev_t, remove: Bool, preserving: String? = nil) throws -> Int64 {
        let owned = dup(fd)
        guard owned >= 0 else { throw FolderMediaImportError.changed }
        guard let entries = fdopendir(owned) else { close(owned); throw FolderMediaImportError.changed }
        defer { closedir(entries) }
        var bytes: Int64 = 0
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                guard errno == 0 else { throw FolderMediaImportError.changed }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
            }
            guard let name else { throw FolderMediaImportError.changed }
            if name == "." || name == ".." { continue }
            var info = stat()
            // Removing a primary file on exFAT can also retire its AppleDouble entry.
            if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if remove, errno == ENOENT { continue }
                throw FolderMediaImportError.changed
            }
            guard info.st_dev == device else { throw FolderMediaImportError.changed }
            let folder = (info.st_mode & S_IFMT) == S_IFDIR
            if folder {
                bytes += try withDirectory(fd, name) { sub, current in
                    guard current.st_dev == device, Identity(current) == Identity(info) else { throw FolderMediaImportError.changed }
                    return try walk(sub, device: device, remove: remove)
                }
            }
            bytes += Int64(info.st_blocks) * 512
            if remove, name != preserving, unlinkat(fd, name, folder ? AT_REMOVEDIR : 0) != 0, errno != ENOENT { throw FolderMediaImportError.changed }
        }
        return bytes
    }
}
