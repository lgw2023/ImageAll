import Foundation

/// Versioned policy for S1 identical / perceptual-duplicate clustering.
enum IdenticalDuplicatePolicy {
    /// Difference-hash algorithm identity persisted in `asset_similarity_fingerprint.algo_version`.
    static let perceptualAlgoVersion = "dhash-rgbverify-v2"
    /// Video identity and visual verification both run against videoPoster.v1.
    /// The visual-only revision invalidates former full-video SHA-256 fingerprints.
    static let videoPosterPerceptualAlgoVersion =
        "videoPoster.v1-visualdigest-dhash-rgbverify-v3"

    /// Maximum Hamming distance (inclusive) for the dHash candidate stage.
    static let perceptualDuplicateMaxHammingDistance = 8
}

extension IdenticalDuplicatePolicy {
    static func perceptualAlgoVersion(for mediaKind: MediaKind) -> String {
        switch mediaKind {
        case .image: perceptualAlgoVersion
        case .video: videoPosterPerceptualAlgoVersion
        }
    }
}

enum IdenticalDuplicateKind: String, Sendable, Equatable {
    case byteIdentical
    case perceptualDuplicate
}

struct IdenticalDuplicateCluster: Sendable, Equatable {
    let kind: IdenticalDuplicateKind
    let memberAssetIDs: [UUID]
    /// Stable pick: lexicographically smallest UUID among members.
    let representativeAssetID: UUID
    /// For `byteIdentical` this is 0; for perceptual, max pairwise Hamming among members.
    let score: Int
}

enum FingerprintCompletionError: Error, Equatable, Sendable {
    case notFound
    case ineligible
    case sourceChanged
    case sourceUnavailable
    case authorizationRequired
    case decodeFailed
    case persistenceFailed
    case photosOriginalStorageNotConfigured
}

/// Provenance of the bytes represented by `content_sha256`.
///
/// Only `verifiedOriginalBytes` may participate in deletion-grade exact
/// duplicate grouping. Visual derivatives remain useful for perceptual lanes.
enum AssetContentDigestOrigin: String, Sendable, Equatable {
    case verifiedOriginalBytes
    case visualDerivative
    case unverifiedLegacy
}

struct AssetContentFingerprint: Sendable, Equatable {
    let assetID: UUID
    let contentRevision: Int
    let sha256: Data
    let digestOrigin: AssetContentDigestOrigin
    let perceptualHash: Data
    let verificationSignature: Data
    let pixelWidth: Int
    let pixelHeight: Int
    let perceptualAlgoVersion: String
}

protocol FingerprintCompletionPort: Sendable {
    /// Fails before an analysis job is created when Photos still images in the
    /// requested scope need durable original storage but no write location is configured.
    func validatePrerequisites(assetIDs: [UUID]) throws

    /// Returns assets whose current catalog evidence already satisfies ordinary fingerprint completion.
    func completedAssetIDs(in assetIDs: [UUID]) throws -> Set<UUID>

    /// Completes durable content + perceptual verification for one folder or
    /// Photos asset. Missing Photos originals require a user-configured durable root.
    func completeAsset(assetID: UUID) throws -> AssetContentFingerprint

    /// User-initiated analysis may read original video bytes; background poster work must not.
    func completeExplicitAnalysisAsset(assetID: UUID, checkCancellation: () throws -> Void,
        onByteProgress: (Int64, Int64) -> Void) throws

    func completeExplicitAnalysisAsset(assetID: UUID, includePhotosOriginals: Bool,
        checkCancellation: () throws -> Void, onByteProgress: (Int64, Int64) -> Void) throws

    /// Backward-compatible folder-only entry point.
    func completeFolderAsset(assetID: UUID) throws -> AssetContentFingerprint

    /// Completes up to `limit` eligible assets that still need current analysis.
    func completePendingAssets(limit: Int) throws -> [AssetContentFingerprint]

    /// Backward-compatible folder-only batch entry point.
    func completePendingFolderAssets(limit: Int) throws -> [AssetContentFingerprint]
}

extension FingerprintCompletionPort {
    func validatePrerequisites(assetIDs _: [UUID]) throws {}

    func completedAssetIDs(in _: [UUID]) throws -> Set<UUID> { [] }

    func completeExplicitAnalysisAsset(assetID: UUID, includePhotosOriginals: Bool,
        checkCancellation: () throws -> Void, onByteProgress: (Int64, Int64) -> Void) throws {
        try completeExplicitAnalysisAsset(assetID: assetID,
            checkCancellation: checkCancellation, onByteProgress: onByteProgress)
    }


    func completeExplicitAnalysisAsset(assetID: UUID, checkCancellation: () throws -> Void,
        onByteProgress: (Int64, Int64) -> Void) throws {
        try checkCancellation()
        _ = try completeAsset(assetID: assetID)
    }
}

protocol IdenticalDuplicateScanPort: Sendable {
    /// Clusters assets that already have completed fingerprints. Incomplete assets are ignored.
    func clusterIdenticalDuplicates(
        assetIDs: [UUID],
        mediaKind: MediaKind
    ) throws -> [IdenticalDuplicateCluster]
}

extension IdenticalDuplicateScanPort {
    func clusterIdenticalDuplicates(assetIDs: [UUID]) throws -> [IdenticalDuplicateCluster] {
        try clusterIdenticalDuplicates(assetIDs: assetIDs, mediaKind: .image)
    }
}
