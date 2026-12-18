import Darwin
import Foundation
import UniformTypeIdentifiers

/// Both local delivery and the Agent use the same local-only media and normalized JPEG.
extension TimeStoryMediaLoading {
    func writeDiscoveryCopy(_ item: DiscoveryMatch, to url: URL) async throws -> String {
        try Task.checkCancellation()
        if item.facts.kind == "video" {
            let frozen = try await freezeStoryVideo(assetID: item.id, expectedRevision: item.revision, destination: url)
            return UTType(frozen.mediaType)?.preferredFilenameExtension ?? "mov"
        }
        let bytes = try await loadStoryImage(assetID: item.id)
        try Task.checkCancellation()
        try StoryRenderPackageExporter.writeNormalizedJPEG(bytes, to: url)
        return "jpg"
    }
}

struct DiscoveryFolderExporter: Sendable {
    let isolation: PortableExportSourceIsolationValidator

    func export(_ items: [DiscoveryMatch], to parent: URL, media: any TimeStoryMediaLoading,
                catalog: LibraryDiscovery, source: UUID, filters: SemanticFilters,
                progress: @MainActor @Sendable (Int) -> Void) async throws -> URL {
        guard parent.isFileURL, !items.isEmpty,
              items.allSatisfy({ $0.facts.availability == "available" }) else {
            throw PortableCatalogExportError.invalidRequest
        }
        let scoped = parent.startAccessingSecurityScopedResource()
        defer { if scoped { parent.stopAccessingSecurityScopedResource() } }
        func validateDestination() throws {
            guard !parent.resolvingSymlinksInPath().pathComponents.contains(where: {
                $0.lowercased().hasSuffix(".photoslibrary")
            }), case .valid = FolderRootValidator().validateRoot(at: parent) else {
                throw PortableCatalogExportError.destinationIsolationIndeterminate
            }
            try isolation.validate(parentDirectoryURL: parent)
        }
        let selected = Set(items.map(\.id))
        func validateSelection() throws {
            let result = try catalog.search(filters, source: source)
            guard result.matches.filter({ selected.contains($0.id) }) == items else {
                throw PortableCatalogExportError.validationFailed
            }
        }

        try Task.checkCancellation()
        try validateDestination()
        try validateSelection()
        let destination = try DerivedImageSecureIO.openDirectoryNoFollow(at: parent)
        defer { close(destination) }
        let name = "ImageAll-" + String(UUID().uuidString.prefix(8))
        let output = parent.appendingPathComponent(name, isDirectory: true)
        // macOS supplies a private workspace on the destination volume. Never remove
        // or replace anything already present in the directory picked by the user.
        let manager = FileManager.default
        let scratch = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: output, create: true)
        defer { try? manager.removeItem(at: scratch) }
        let batch = scratch.appendingPathComponent("batch", isDirectory: true)
        try manager.createDirectory(at: batch, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        for (index, item) in items.enumerated() {
            let temp = scratch.appendingPathComponent("copy")
            let ext = try await media.writeDiscoveryCopy(item, to: temp)
            guard ext.wholeMatch(of: /[A-Za-z0-9]{1,12}/) != nil else {
                throw PortableCatalogExportError.validationFailed
            }
            let file = batch.appendingPathComponent(String(format: "%04d", index + 1)).appendingPathExtension(ext)
            try manager.moveItem(at: temp, to: file)
            await progress(index + 1)
            try Task.checkCancellation()
        }
        try validateSelection()
        try validateDestination()
        var original = stat()
        var current = stat()
        guard fstat(destination, &original) == 0, lstat(parent.path, &current) == 0,
              current.st_dev == original.st_dev, current.st_ino == original.st_ino else {
            throw PortableCatalogExportError.destinationIsolationIndeterminate
        }
        let scratchFD = try DerivedImageSecureIO.openDirectoryNoFollow(at: scratch)
        defer { close(scratchFD) }
        try Task.checkCancellation()
        try DerivedImageSecureIO.renameatExclusive(fromDirectoryFD: scratchFD, fromName: "batch",
                                                  toDirectoryFD: destination, toName: name)
        return output
    }
}
