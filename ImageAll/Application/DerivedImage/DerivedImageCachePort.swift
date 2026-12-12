import Foundation

protocol DerivedImageCachePort: Sendable {
    func loadCached(_ request: DerivedImageRequest) async throws -> DerivedImagePayload?
    func loadOrGenerate(_ request: DerivedImageRequest) async throws -> DerivedImagePayload
    func cacheUsage() throws -> DerivedImageCacheUsage
    func clearCache() async throws -> DerivedImageCacheClearResult
    func performMaintenance() async throws -> DerivedImageMaintenanceResult
}

extension DerivedImageCachePort {
    func loadCached(_: DerivedImageRequest) async throws -> DerivedImagePayload? {
        nil
    }
}

protocol DownloadedPreviewCachePort: Sendable {
    func loadDownloadedPreview(assetID: UUID) throws -> Data?
    func storeDownloadedPreview(assetID: UUID, sourceBytes: Data) async throws -> Data
    func loadDownloadedPreview(assetID: UUID, contentRevision: Int?) throws -> Data?
    func storeDownloadedPreview(
        assetID: UUID,
        sourceBytes: Data,
        contentRevision: Int?
    ) async throws -> Data
}

extension DownloadedPreviewCachePort {
    func loadDownloadedPreview(assetID: UUID, contentRevision _: Int?) throws -> Data? {
        try loadDownloadedPreview(assetID: assetID)
    }

    func storeDownloadedPreview(
        assetID: UUID,
        sourceBytes: Data,
        contentRevision _: Int?
    ) async throws -> Data {
        try await storeDownloadedPreview(assetID: assetID, sourceBytes: sourceBytes)
    }
}

protocol PhotoThumbnailCachePort: Sendable {
    func loadPhotoThumbnail(assetID: UUID) throws -> Data?
    func storePhotoThumbnail(assetID: UUID, sourceBytes: Data) async throws -> Data
    func loadPhotoOriginalAspectThumbnail(assetID: UUID) throws -> Data?
    func storePhotoOriginalAspectThumbnail(assetID: UUID, sourceBytes: Data) async throws -> Data
    func loadPhotoThumbnail(assetID: UUID, contentRevision: Int?) throws -> Data?
    func storePhotoThumbnail(
        assetID: UUID,
        sourceBytes: Data,
        contentRevision: Int?
    ) async throws -> Data
    func loadPhotoOriginalAspectThumbnail(assetID: UUID, contentRevision: Int?) throws -> Data?
    func storePhotoOriginalAspectThumbnail(
        assetID: UUID,
        sourceBytes: Data,
        contentRevision: Int?
    ) async throws -> Data
}

extension PhotoThumbnailCachePort {
    func loadPhotoThumbnail(assetID: UUID, contentRevision _: Int?) throws -> Data? {
        try loadPhotoThumbnail(assetID: assetID)
    }

    func storePhotoThumbnail(
        assetID: UUID,
        sourceBytes: Data,
        contentRevision _: Int?
    ) async throws -> Data {
        try await storePhotoThumbnail(assetID: assetID, sourceBytes: sourceBytes)
    }

    func loadPhotoOriginalAspectThumbnail(assetID: UUID, contentRevision _: Int?) throws -> Data? {
        try loadPhotoOriginalAspectThumbnail(assetID: assetID)
    }

    func storePhotoOriginalAspectThumbnail(
        assetID: UUID,
        sourceBytes: Data,
        contentRevision _: Int?
    ) async throws -> Data {
        try await storePhotoOriginalAspectThumbnail(assetID: assetID, sourceBytes: sourceBytes)
    }
}
