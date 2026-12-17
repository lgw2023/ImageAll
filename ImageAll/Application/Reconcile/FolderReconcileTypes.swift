import Foundation

struct FolderReconcileCheckpointV1: Equatable, Sendable, Codable {
    let contractVersion: Int
    let generation: Int
    let startedDirtyEpoch: Int
    let attempt: Int
    let enumeratedEntries: Int
    let candidateFiles: Int
    let committedAssets: Int
    let ignoredEntries: Int
    let unsupportedAssets: Int
    let unreadableAssets: Int
    let identityConflicts: Int

    enum CodingKeys: String, CodingKey {
        case contractVersion = "contract_version"
        case generation
        case startedDirtyEpoch = "started_dirty_epoch"
        case attempt
        case enumeratedEntries = "enumerated_entries"
        case candidateFiles = "candidate_files"
        case committedAssets = "committed_assets"
        case ignoredEntries = "ignored_entries"
        case unsupportedAssets = "unsupported_assets"
        case unreadableAssets = "unreadable_assets"
        case identityConflicts = "identity_conflicts"
    }

    static let contractVersionValue = 1

    init(
        generation: Int,
        startedDirtyEpoch: Int,
        attempt: Int,
        enumeratedEntries: Int = 0,
        candidateFiles: Int = 0,
        committedAssets: Int = 0,
        ignoredEntries: Int = 0,
        unsupportedAssets: Int = 0,
        unreadableAssets: Int = 0,
        identityConflicts: Int = 0
    ) {
        self.contractVersion = Self.contractVersionValue
        self.generation = generation
        self.startedDirtyEpoch = startedDirtyEpoch
        self.attempt = attempt
        self.enumeratedEntries = enumeratedEntries
        self.candidateFiles = candidateFiles
        self.committedAssets = committedAssets
        self.ignoredEntries = ignoredEntries
        self.unsupportedAssets = unsupportedAssets
        self.unreadableAssets = unreadableAssets
        self.identityConflicts = identityConflicts
    }
}

struct FolderReconcileAssetObservation: Equatable, Sendable {
    let relativePath: String
    let fileName: String
    let mediaKind: MediaKind
    let mediaType: String
    let durationMs: Int64?
    let width: Int?
    let height: Int?
    let mediaCreatedAtMs: Int64?
    let videoTechnicalMetadata: VideoTechnicalMetadata?
    let videoMetadataVersion: Int
    let location: AssetLocationCoordinate?
    let availability: AssetAvailability
    let sizeBytes: Int64?
    let modifiedAtNs: Int64?
    let resourceID: Data?
    let movePathProbe: FolderMovePathProbe?

    init(
        relativePath: String,
        fileName: String,
        mediaKind: MediaKind = .image,
        mediaType: String,
        durationMs: Int64? = nil,
        width: Int?,
        height: Int?,
        mediaCreatedAtMs: Int64?,
        location: AssetLocationCoordinate? = nil,
        videoMetadataVersion: Int = 0,
        videoTechnicalMetadata: VideoTechnicalMetadata? = nil,
        availability: AssetAvailability,
        sizeBytes: Int64?,
        modifiedAtNs: Int64?,
        resourceID: Data?,
        movePathProbe: FolderMovePathProbe?
    ) {
        self.relativePath = relativePath
        self.fileName = fileName
        self.mediaKind = mediaKind
        self.mediaType = mediaType
        self.durationMs = durationMs
        self.width = width
        self.height = height
        self.mediaCreatedAtMs = mediaCreatedAtMs
        self.location = location
        self.videoMetadataVersion = videoMetadataVersion
        self.videoTechnicalMetadata = videoTechnicalMetadata
        self.availability = availability
        self.sizeBytes = sizeBytes
        self.modifiedAtNs = modifiedAtNs
        self.resourceID = resourceID
        self.movePathProbe = movePathProbe
    }
}

struct FolderBeginGenerationResult: Equatable, Sendable {
    let generation: Int
    let startedDirtyEpoch: Int
    let checkpoint: FolderReconcileCheckpointV1
}

struct FolderBatchCommitResult: Equatable, Sendable {
    let jobSnapshot: JobRecordSnapshot
    let checkpoint: FolderReconcileCheckpointV1?
    let identityConflictsAdded: Int
}

struct FolderCompleteGenerationResult: Equatable, Sendable {
    let jobSnapshot: JobRecordSnapshot
    let checkpoint: FolderReconcileCheckpointV1
    let successorJobID: UUID?
    let successorDirtyEpoch: Int?
}

struct FolderBeginGenerationInput: Sendable {
    let lease: JobLeaseToken
    let sourceID: UUID
    let payloadVersion: Int
    let payload: Data
    let leaseDurationMs: Int64
}

struct FolderAssetBatchInput: Sendable {
    let lease: JobLeaseToken
    let sourceID: UUID
    let generation: Int
    let startedDirtyEpoch: Int
    let checkpoint: FolderReconcileCheckpointV1
    let observations: [FolderReconcileAssetObservation]
    let leaseDurationMs: Int64
    let outcome: JobHandlerOutcome
}

struct FolderCompleteGenerationInput: Sendable {
    struct Incremental: Sendable {
        let bookmark: Data
        let observations: [FolderReconcileAssetObservation]
        let absentPaths: [String]
        /// The watcher accounted for changes through this revision.
        let knownCurrentDirtyEpoch: Int?
        /// A part of the original path list still needs processing.
        let hasUnprocessedStartedPaths: Bool

        init(
            bookmark: Data, observations: [FolderReconcileAssetObservation], absentPaths: [String] = [],
            knownCurrentDirtyEpoch: Int? = nil, hasUnprocessedStartedPaths: Bool = false
        ) {
            self.bookmark = bookmark
            self.observations = observations
            self.absentPaths = absentPaths
            self.knownCurrentDirtyEpoch = knownCurrentDirtyEpoch
            self.hasUnprocessedStartedPaths = hasUnprocessedStartedPaths
        }
    }

    let lease: JobLeaseToken
    let sourceID: UUID
    let generation: Int
    let startedDirtyEpoch: Int
    let checkpoint: FolderReconcileCheckpointV1
    let leaseDurationMs: Int64
    let incremental: Incremental?

    init(
        lease: JobLeaseToken, sourceID: UUID, generation: Int, startedDirtyEpoch: Int,
        checkpoint: FolderReconcileCheckpointV1, leaseDurationMs: Int64, incremental: Incremental? = nil
    ) {
        self.lease = lease
        self.sourceID = sourceID
        self.generation = generation
        self.startedDirtyEpoch = startedDirtyEpoch
        self.checkpoint = checkpoint
        self.leaseDurationMs = leaseDurationMs
        self.incremental = incremental
    }
}

struct FolderStopIncompleteInput: Sendable {
    let lease: JobLeaseToken
    let sourceID: UUID
    let checkpoint: FolderReconcileCheckpointV1?
    let leaseDurationMs: Int64
    let errorCode: JobSafeErrorCode
    let outcome: JobHandlerOutcome
}
