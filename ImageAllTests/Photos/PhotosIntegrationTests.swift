import AppKit
import SwiftUI
import AVFoundation
import CryptoKit
import Foundation
import GRDB
import Photos
import XCTest
@testable import ImageAll

final class PhotosIntegrationTests: XCTestCase {
    func testOriginalVideoResourcePolicyAndStreamingDigestNeverUseEditedRendition() throws {
        let original = PHAssetResourceType.video.rawValue
        let edited = PHAssetResourceType.fullSizeVideo.rawValue
        let paired = PHAssetResourceType.pairedVideo.rawValue
        XCTAssertEqual(PhotoKitPhotosLibraryAdapter.originalVideoResourceIndex(types: [edited, original]), 1)
        XCTAssertNil(PhotoKitPhotosLibraryAdapter.originalVideoResourceIndex(types: [edited, paired]))
        XCTAssertNil(PhotoKitPhotosLibraryAdapter.originalVideoResourceIndex(types: [original, original]))
        XCTAssertFalse(PhotoKitPhotosLibraryAdapter.makeLocalOnlyVideoResourceRequestOptions().isNetworkAccessAllowed)
        let stream = PhotosOriginalVideoStreamState()
        let chunk = Data(repeating: 21, count: 256 * 1024)
        var expected = SHA256()
        for _ in 0..<9 { stream.receive(chunk); expected.update(data: chunk) }
        stream.complete(nil)
        stream.receive(Data([0])) // Ignore late callbacks after completion.
        let result = try stream.finalDigest()
        XCTAssertEqual(result.byteCount, Int64(chunk.count * 9))
        XCTAssertEqual(result.sha256, Data(expected.finalize()))
        let cancelled = PhotosOriginalVideoStreamState()
        cancelled.receive(chunk)
        cancelled.cancel()
        cancelled.receive(chunk)
        XCTAssertEqual(cancelled.snapshot().byteCount, Int64(chunk.count))
        XCTAssertThrowsError(try cancelled.finalDigest()) { XCTAssertTrue($0 is CancellationError) }
    }

    func testPhotoKitImageRequestCancellationHandlesBothInstallationOrdersOnce() {
        var cancelledRequestIDs: [PHImageRequestID] = []
        var cancellationCompletions = 0
        let installedFirst = PhotoKitImageRequestCancellation { requestID in
            cancelledRequestIDs.append(requestID)
        }
        installedFirst.install(requestID: 41) {
            cancellationCompletions += 1
        }
        installedFirst.cancel()
        installedFirst.cancel()

        let cancelledFirst = PhotoKitImageRequestCancellation { requestID in
            cancelledRequestIDs.append(requestID)
        }
        cancelledFirst.cancel()
        cancelledFirst.install(requestID: 42) {
            cancellationCompletions += 1
        }

        XCTAssertEqual(cancelledRequestIDs, [41, 42])
        XCTAssertEqual(cancellationCompletions, 2)
    }

    func testPhotoKitPolicyIncludesLivePhotoStillImageButExcludesVideoAndNetwork() {
        let supportedTypes = [
            "public.jpeg", "public.png", "public.heic", "public.heif",
            "public.tiff", "org.webmproject.webp",
        ]
        for type in supportedTypes {
            XCTAssertTrue(
                PhotoKitPhotosLibraryAdapter.isSupportedStaticImage(
                    mediaType: .image,
                    mediaSubtypes: [],
                    uniformTypeIdentifier: type
                )
            )
        }
        XCTAssertFalse(
            PhotoKitPhotosLibraryAdapter.isSupportedStaticImage(
                mediaType: .video,
                mediaSubtypes: [],
                uniformTypeIdentifier: "public.jpeg"
            )
        )
        XCTAssertTrue(
            PhotoKitPhotosLibraryAdapter.isSupportedStaticImage(
                mediaType: .image,
                mediaSubtypes: .photoLive,
                uniformTypeIdentifier: "public.heic"
            )
        )
        XCTAssertFalse(PhotoKitPhotosLibraryAdapter.makeLocalOnlyImageRequestOptions().isNetworkAccessAllowed)
        let featureOptions = PhotoKitPhotosLibraryAdapter.makeLocalOnlyFeaturePrintRequestOptions()
        XCTAssertTrue(featureOptions.isSynchronous)
        XCTAssertFalse(featureOptions.isNetworkAccessAllowed)
        XCTAssertFalse(
            PhotoKitPhotosLibraryAdapter.makeLocalOnlyVideoResourceRequestOptions()
                .isNetworkAccessAllowed
        )
        XCTAssertFalse(
            PhotoKitPhotosLibraryAdapter.makeLocalOnlyOriginalVideoRequestOptions()
                .isNetworkAccessAllowed
        )
    }

    func testPhotoKitMediaPolicyIncludesApprovedVideosButRejectsUnsupportedVideoTypes() {
        XCTAssertTrue(
            PhotoKitPhotosLibraryAdapter.isSupportedMediaAsset(
                mediaType: .video,
                mediaSubtypes: [],
                uniformTypeIdentifier: "public.mpeg-4"
            )
        )
        XCTAssertTrue(
            PhotoKitPhotosLibraryAdapter.isSupportedMediaAsset(
                mediaType: .video,
                mediaSubtypes: [],
                uniformTypeIdentifier: "com.apple.quicktime-movie"
            )
        )
        XCTAssertFalse(
            PhotoKitPhotosLibraryAdapter.isSupportedMediaAsset(
                mediaType: .video,
                mediaSubtypes: [],
                uniformTypeIdentifier: "public.jpeg"
            )
        )
        XCTAssertFalse(
            PhotoKitPhotosLibraryAdapter.isSupportedMediaAsset(
                mediaType: .audio,
                mediaSubtypes: [],
                uniformTypeIdentifier: "public.mpeg-4"
            )
        )
        XCTAssertFalse(PhotoKitPhotosLibraryAdapter.makeLocalOnlyImageRequestOptions().isNetworkAccessAllowed)
        XCTAssertFalse(PhotoKitPhotosLibraryAdapter.makeLocalOnlyFeaturePrintRequestOptions().isNetworkAccessAllowed)
        XCTAssertFalse(
            PhotoKitPhotosLibraryAdapter.makeLocalOnlyVideoResourceRequestOptions()
                .isNetworkAccessAllowed
        )
        XCTAssertFalse(
            PhotoKitPhotosLibraryAdapter.makeLocalOnlyOriginalVideoRequestOptions()
                .isNetworkAccessAllowed
        )
    }

    func testVideoCompositionHasExplicitUnsupportedResultAndDiskFullHasRecoveryReason() {
        XCTAssertThrowsError(try PhotoKitPhotosLibraryAdapter.localOriginalVideoURL(AVMutableComposition())) {
            XCTAssertEqual($0 as? PhotosVideoResourceError, .unsupportedAssetRepresentation)
        }
        let diskFull = NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.notEnoughSpace.rawValue)
        XCTAssertEqual(PhotoKitPhotosLibraryAdapter.mapVideoRequestError(diskFull) as? PhotosVideoResourceError,
                       .insufficientSpace)
    }

    func testOriginalVideoNetworkRequiresExplicitGrantAndRetainsOriginalVersion() {
        let local = PhotoKitPhotosLibraryAdapter.makeLocalOnlyOriginalVideoRequestOptions()
        XCTAssertFalse(local.isNetworkAccessAllowed)
        XCTAssertEqual(local.version, .original)
        let granted = PhotoKitPhotosLibraryAdapter.makeCloudOriginalVideoRequestOptions(
            grant: .issue(), onProgress: { _ in }
        )
        XCTAssertTrue(granted.isNetworkAccessAllowed)
        XCTAssertEqual(granted.version, .original)
        XCTAssertEqual(granted.deliveryMode, .highQualityFormat)
        XCTAssertNotNil(granted.progressHandler)
    }

    func testPhotoKitCloudPreviewPolicyOnlyEnablesNetworkForExplicit2048Request() {
        let options = PhotoKitPhotosLibraryAdapter.makeCloudPreviewRequestOptions { _ in }

        XCTAssertTrue(options.isNetworkAccessAllowed)
        XCTAssertFalse(options.isSynchronous)
        XCTAssertEqual(PhotoKitPhotosLibraryAdapter.cloudPreviewTargetSize, NSSize(width: 2_048, height: 2_048))
        XCTAssertFalse(PhotoKitPhotosLibraryAdapter.makeLocalOnlyImageRequestOptions().isNetworkAccessAllowed)
        XCTAssertFalse(PhotoKitPhotosLibraryAdapter.makeLocalOnlyFeaturePrintRequestOptions().isNetworkAccessAllowed)
    }

    func testPhotoKitOriginalOpenPolicyStaysLocalOnlyWithoutCloudDownloadGrant() {
        let options = PhotoKitPhotosLibraryAdapter.makeOriginalContentEditingInputRequestOptions()
        let originalOptions =
            PhotoKitPhotosLibraryAdapter.makeExactAnalysisOriginalImageRequestOptions()

        XCTAssertFalse(options.isNetworkAccessAllowed)
        XCTAssertTrue(originalOptions.isNetworkAccessAllowed)
        XCTAssertTrue(originalOptions.isSynchronous)
        XCTAssertFalse(PhotoKitPhotosLibraryAdapter.makeLocalOnlyImageRequestOptions().isNetworkAccessAllowed)
        XCTAssertFalse(PhotoKitPhotosLibraryAdapter.makeLocalOnlyFeaturePrintRequestOptions().isNetworkAccessAllowed)
    }

    func testIndexableStaticImageCountMatchesSupportedUTIPolicy() {
        // Startup full-repair heuristics compare this count to catalog rows.
        // Video must not inflate the library side of that ratio; RAW/GIF are now approved (ADR-041).
        let count = PhotoKitPhotosLibraryAdapter.indexableStaticImageCount(
            assets: [
                (.image, "public.heic"),
                (.image, "public.jpeg"),
                (.image, "public.png"),
                (.image, "com.adobe.raw-image"),
                (.image, "com.compuserve.gif"),
                (.image, "public.mpeg-4"),
                (.video, "public.mpeg-4"),
            ]
        )

        XCTAssertEqual(count, 5)
    }

    func testPersistentChangeBatchKeepsOnlyExplicitDeletes() {
        let resolved = metadata("photos-a", name: "A.HEIC", type: "public.heic")
        let batch = PhotoKitPhotosLibraryAdapter.makePersistentChangeBatch(
            upsertedAssets: [resolved],
            deletedLocalIdentifiers: ["photos-deleted", "photos-also-deleted"],
            changeToken: Data("photos-token".utf8)
        )

        XCTAssertEqual(batch.upsertedAssets.map(\.localIdentifier), ["photos-a"])
        XCTAssertEqual(batch.deletedLocalIdentifiers, ["photos-also-deleted", "photos-deleted"])
        XCTAssertFalse(batch.deletedLocalIdentifiers.contains("photos-unresolved-update"))
    }

    func testPersistentChangeErrorMappingOnlyTreatsHistoryErrorsAsInvalidTokens() {
        let expiredToken = NSError(
            domain: PHPhotosErrorDomain,
            code: PHPhotosError.Code.persistentChangeTokenExpired.rawValue
        )
        let unavailableBackend = NSError(
            domain: PHPhotosErrorDomain,
            code: 41_015,
            userInfo: [
                NSUnderlyingErrorKey: NSError(
                    domain: NSCocoaErrorDomain,
                    code: 134_060
                ),
            ]
        )

        XCTAssertEqual(
            PhotoKitPhotosLibraryAdapter.mapPersistentChangeError(expiredToken),
            .changeTokenInvalid
        )
        XCTAssertEqual(
            PhotoKitPhotosLibraryAdapter.mapPersistentChangeError(unavailableBackend),
            .libraryUnavailable
        )
        XCTAssertEqual(
            PhotoKitPhotosLibraryAdapter.mapPersistentChangeError(
                NSError(domain: NSCocoaErrorDomain, code: 134_060)
            ),
            .libraryUnavailable
        )
        XCTAssertEqual(
            PhotoKitPhotosLibraryAdapter.mapPersistentChangeError(
                PhotosLibraryError.persistenceFailure
            ),
            .persistenceFailure
        )
    }

    func testReconnectPreservesSyncCursorForIncrementalSync() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let access = FakePhotosLibraryAccess(state: .authorized)
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let firstJobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let secondJobID = UUID(uuidString: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let service = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, firstJobID, secondJobID]).next
        )
        let token = Data("photos-token".utf8)

        _ = try await service.connect()
        try await database.pool.write { db in
            try db.execute(
                sql: "UPDATE source SET sync_cursor = ? WHERE id = ?",
                arguments: [token, sourceID.uuidString.lowercased()]
            )
        }

        let reconnect = try await service.connect()
        XCTAssertEqual(reconnect, .alreadyConnected(sourceID: sourceID))

        let cursor = try await database.pool.read { db in
            try Data.fetchOne(
                db,
                sql: "SELECT sync_cursor FROM source WHERE id = ?",
                arguments: [sourceID.uuidString.lowercased()]
            )
        }
        XCTAssertEqual(cursor, token)
    }

    func testDisabledSourceRequiresExplicitReactivationBeforeSyncIsEnqueued() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let jobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let originalUpdatedAtMs = DatabaseTestSupport.timestampMs
        let reactivationTimeMs = originalUpdatedAtMs + 1_000
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (
                    id, kind, display_name, bookmark, state,
                    created_at_ms, updated_at_ms
                ) VALUES (?, 'photos', 'Apple Photos', NULL, 'disabled', ?, ?)
                """,
                arguments: [
                    sourceID.uuidString.lowercased(),
                    originalUpdatedAtMs,
                    originalUpdatedAtMs,
                ]
            )
        }
        let service = PhotosLibraryConnectionService(
            database: database,
            access: FakePhotosLibraryAccess(state: .authorized),
            clock: FixedJobClock(nowMs: reactivationTimeMs),
            idGenerator: IDSequence([jobID]).next
        )

        do {
            _ = try await service.connect()
            XCTFail("Expected a disabled source to require explicit reactivation")
        } catch {
            XCTAssertEqual(error as? PhotosLibraryError, .libraryUnavailable)
        }

        let blockedEvidence = try await database.pool.read { db in
            (
                state: try String.fetchOne(
                    db,
                    sql: "SELECT state FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                ),
                updatedAtMs: try Int64.fetchOne(
                    db,
                    sql: "SELECT updated_at_ms FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                ),
                jobCount: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job")
            )
        }
        XCTAssertEqual(blockedEvidence.state, SourceState.disabled.rawValue)
        XCTAssertEqual(blockedEvidence.updatedAtMs, originalUpdatedAtMs)
        XCTAssertEqual(blockedEvidence.jobCount, 0)

        try service.reactivate(sourceID: sourceID)

        let reactivatedEvidence = try await database.pool.read { db in
            (
                state: try String.fetchOne(
                    db,
                    sql: "SELECT state FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                ),
                jobCount: try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*) FROM job
                    WHERE source_id = ? AND kind = ? AND state = 'pending'
                    """,
                    arguments: [
                        sourceID.uuidString.lowercased(),
                        PhotosReconcileJobFactory.kind,
                    ]
                )
            )
        }
        XCTAssertEqual(reactivatedEvidence.state, SourceState.active.rawValue)
        XCTAssertEqual(reactivatedEvidence.jobCount, 1)
    }

    func testSyncNowPreservesCursorAndFullRepairClearsCursor() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let access = FakePhotosLibraryAccess(state: .authorized)
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let firstJobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let secondJobID = UUID(uuidString: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let service = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, firstJobID, secondJobID]).next
        )
        let token = Data("photos-token".utf8)

        _ = try await service.connect()
        try await database.pool.write { db in
            try db.execute(
                sql: "UPDATE source SET sync_cursor = ? WHERE id = ?",
                arguments: [token, sourceID.uuidString.lowercased()]
            )
        }

        try service.syncNow(sourceID: sourceID)
        let cursorAfterSync = try await database.pool.read { db in
            try Data.fetchOne(
                db,
                sql: "SELECT sync_cursor FROM source WHERE id = ?",
                arguments: [sourceID.uuidString.lowercased()]
            )
        }
        XCTAssertEqual(cursorAfterSync, token)

        try service.requestFullRepair(sourceID: sourceID)
        let cursorAfterRepair = try await database.pool.read { db in
            try Data.fetchOne(
                db,
                sql: "SELECT sync_cursor FROM source WHERE id = ?",
                arguments: [sourceID.uuidString.lowercased()]
            )
        }
        XCTAssertNil(cursorAfterRepair)
    }

    func testSyncCursorWithoutCompletedFullScanRunsFullEnumeration() async throws {
        let first = PhotosAssetMetadata(
            localIdentifier: "photos-a",
            fileName: "A.HEIC",
            mediaType: "public.heic",
            width: 1_200,
            height: 800,
            createdAtMs: DatabaseTestSupport.timestampMs,
            modifiedAtMs: DatabaseTestSupport.timestampMs,
            location: AssetLocationCoordinate(latitude: 35.6895, longitude: 139.6917),
            isFavorite: true
        )
        let second = metadata("photos-b", name: "B.PNG", type: "public.png")
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let access = FakePhotosLibraryAccess(
            state: .authorized,
            batches: [[first, second]]
        )
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let jobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, jobID]).next
        )
        _ = try await connection.connect()
        try await database.pool.write { db in
            try db.execute(
                sql: "UPDATE source SET sync_cursor = ? WHERE id = ?",
                arguments: [Data("photos-token-1".utf8), sourceID.uuidString.lowercased()]
            )
        }

        let queue = GRDBJobQueue(database: database, clock: clock, retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000))
        let handler = PhotosReconcileHandler(
            database: database,
            queue: queue,
            access: access,
            changeHistory: access,
            clock: clock
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let claim = ClaimNextInput(
            owner: "photos-full-scan-without-history-test",
            leaseDurationMs: 60_000,
            allowedKinds: [PhotosReconcileJobFactory.kind]
        )
        XCTAssertEqual(try coordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)

        let assetCount = try await database.pool.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM asset WHERE source_id = ?",
                arguments: [sourceID.uuidString.lowercased()]
            )
        }
        XCTAssertEqual(assetCount, 2)
        let storedLocation = try await database.pool.read { db in
            try Row.fetchOne(
                db,
                sql: """
                SELECT location.latitude, location.longitude, location.source_kind
                FROM asset_location AS location
                JOIN asset ON asset.id = location.asset_id
                WHERE asset.photos_local_identifier = 'photos-a'
                """
            )
        }
        XCTAssertEqual(storedLocation?["latitude"] as Double?, 35.6895)
        XCTAssertEqual(storedLocation?["longitude"] as Double?, 139.6917)
        XCTAssertEqual(storedLocation?["source_kind"] as String?, "photosGPS")
        let favorite = try await database.pool.read { db in
            try Row.fetchOne(
                db,
                sql: """
                SELECT favorite.desired_value, favorite.photos_observed_value,
                       favorite.sync_status, favorite.intent_revision
                FROM asset_favorite_state AS favorite
                JOIN asset ON asset.id = favorite.asset_id
                WHERE asset.photos_local_identifier = 'photos-a'
                """
            )
        }
        XCTAssertEqual(favorite?["desired_value"] as Int?, 1)
        XCTAssertEqual(favorite?["photos_observed_value"] as Int?, 1)
        XCTAssertEqual(favorite?["sync_status"] as String?, FavoriteSyncStatus.synced.rawValue)
        XCTAssertEqual(favorite?["intent_revision"] as Int?, 0)
    }

    func testExternalPhotosFavoriteBecomesSyncedImageAllFavorite() async throws {
        let evidence = try await reconcileFavoriteChange(
            initialFavorite: false,
            updatedFavorite: true,
            pendingDesiredValue: nil,
            recordedWriteModifiedAtMs: nil
        )

        XCTAssertEqual(evidence["desired_value"] as Int?, 1)
        XCTAssertEqual(evidence["photos_observed_value"] as Int?, 1)
        XCTAssertEqual(evidence["sync_status"] as String?, FavoriteSyncStatus.synced.rawValue)
        XCTAssertEqual(evidence["intent_revision"] as Int?, 0)
    }

    func testPendingImageAllFavoriteIntentWinsExternalConflict() async throws {
        let evidence = try await reconcileFavoriteChange(
            initialFavorite: false,
            updatedFavorite: false,
            pendingDesiredValue: true,
            recordedWriteModifiedAtMs: nil
        )

        XCTAssertEqual(evidence["desired_value"] as Int?, 1)
        XCTAssertEqual(evidence["photos_observed_value"] as Int?, 0)
        XCTAssertEqual(evidence["sync_status"] as String?, FavoriteSyncStatus.pending.rawValue)
        XCTAssertEqual(evidence["intent_revision"] as Int?, 9)
    }

    func testVerifiedImageAllFavoriteWriteConvergesWithoutInvalidatingContentRevision() async throws {
        let writeModifiedAtMs = DatabaseTestSupport.timestampMs + 100
        let evidence = try await reconcileFavoriteChange(
            initialFavorite: false,
            updatedFavorite: true,
            pendingDesiredValue: true,
            recordedWriteModifiedAtMs: writeModifiedAtMs
        )

        XCTAssertEqual(evidence["desired_value"] as Int?, 1)
        XCTAssertEqual(evidence["photos_observed_value"] as Int?, 1)
        XCTAssertEqual(evidence["sync_status"] as String?, FavoriteSyncStatus.synced.rawValue)
        XCTAssertEqual(evidence["intent_revision"] as Int?, 9)
        XCTAssertEqual(evidence["content_revision"] as Int?, 1)
    }

    func testIncrementalUpdateWithoutUpsertDoesNotMarkExistingAssetMissing() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let first = metadata("photos-a", name: "A.HEIC", type: "public.heic")
        let retainedWithoutUpsert = metadata("photos-b", name: "B.PNG", type: "public.png")
        let updated = metadata("photos-a", name: "A-UPDATED.HEIC", type: "public.heic")
        let oldToken = Data("photos-token-1".utf8)
        let newToken = Data("photos-token-2".utf8)
        let access = FakePhotosLibraryAccess(
            state: .authorized,
            batches: [[first, retainedWithoutUpsert]],
            persistentChanges: [
                PhotosPersistentChangeBatch(
                    upsertedAssets: [updated],
                    deletedLocalIdentifiers: [],
                    changeToken: newToken
                ),
            ]
        )
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let firstJobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let secondJobID = UUID(uuidString: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, firstJobID]).next
        )
        _ = try await connection.connect()

        let queue = GRDBJobQueue(database: database, clock: clock, retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000))
        let fullScanHandler = PhotosReconcileHandler(database: database, queue: queue, access: access, clock: clock)
        let fullScanCoordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [fullScanHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let claim = ClaimNextInput(
            owner: "photos-unresolved-update-test",
            leaseDurationMs: 60_000,
            allowedKinds: [PhotosReconcileJobFactory.kind]
        )
        XCTAssertEqual(try fullScanCoordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)
        try await database.pool.write { db in
            try db.execute(
                sql: "UPDATE source SET sync_cursor = ? WHERE id = ?",
                arguments: [oldToken, sourceID.uuidString.lowercased()]
            )
        }

        _ = try queue.enqueue(
            PhotosReconcileJobFactory.makeEnqueueCommand(
                jobID: secondJobID,
                sourceID: sourceID,
                notBeforeMs: clock.nowMs
            )
        )
        let incrementalHandler = PhotosReconcileHandler(
            database: database,
            queue: queue,
            access: access,
            changeHistory: access,
            clock: clock
        )
        let incrementalCoordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [incrementalHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        XCTAssertEqual(try incrementalCoordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)

        let assets = try await database.pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                SELECT photos_local_identifier, file_name, availability
                FROM asset WHERE source_id = ? ORDER BY photos_local_identifier
                """,
                arguments: [sourceID.uuidString.lowercased()]
            )
        }
        let byID = Dictionary(
            uniqueKeysWithValues: assets.compactMap { row -> (String, Row)? in
                guard let identifier: String = row["photos_local_identifier"] else { return nil }
                return (identifier, row)
            }
        )
        XCTAssertEqual(byID["photos-a"]?["file_name"] as String?, "A-UPDATED.HEIC")
        XCTAssertEqual(byID["photos-a"]?["availability"] as String?, AssetAvailability.available.rawValue)
        XCTAssertEqual(byID["photos-b"]?["file_name"] as String?, "B.PNG")
        XCTAssertEqual(byID["photos-b"]?["availability"] as String?, AssetAvailability.available.rawValue)
    }

    func testAuthorizedConnectionCreatesOnePhotosSourceAndOneActiveJob() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let access = FakePhotosLibraryAccess(state: .authorized)
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let jobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let service = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs),
            idGenerator: IDSequence([sourceID, jobID]).next
        )

        let firstConnection = try await service.connect()
        XCTAssertEqual(firstConnection, .connected(sourceID: sourceID))

        let secondConnection = try await service.connect()
        XCTAssertEqual(secondConnection, .alreadyConnected(sourceID: sourceID))

        let evidence = try await database.pool.read { db in
            (
                sources: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM source WHERE kind = 'photos'"),
                activeJobs: try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*) FROM job
                    WHERE kind = ? AND state IN ('pending', 'running', 'paused', 'retryableFailed')
                    """,
                    arguments: [PhotosReconcileJobFactory.kind]
                )
            )
        }
        XCTAssertEqual(evidence.sources, 1)
        XCTAssertEqual(evidence.activeJobs, 1)
    }

    func testDeniedConnectionCreatesNoSourceOrJob() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let service = PhotosLibraryConnectionService(
            database: database,
            access: FakePhotosLibraryAccess(state: .denied),
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        )

        do {
            _ = try await service.connect()
            XCTFail("Expected authorization denial")
        } catch {
            XCTAssertEqual(error as? PhotosLibraryError, .authorizationDenied)
        }

        let counts = try await database.pool.read { db in
            (
                sources: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM source") ?? -1,
                jobs: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job") ?? -1
            )
        }
        XCTAssertEqual(counts.sources, 0)
        XCTAssertEqual(counts.jobs, 0)
    }

    func testAuthorizationFailureDuringReconcileMarksPhotosSourceForReauthorization() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let jobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: FakePhotosLibraryAccess(state: .authorized),
            clock: clock,
            idGenerator: IDSequence([sourceID, jobID]).next
        )
        _ = try await connection.connect()

        let queue = GRDBJobQueue(
            database: database,
            clock: clock,
            retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000)
        )
        let handler = PhotosReconcileHandler(
            database: database,
            queue: queue,
            access: FakePhotosLibraryAccess(state: .denied),
            clock: clock
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )

        _ = try coordinator.claimAndExecuteOnce(
            ClaimNextInput(
                owner: "photos-authorization-test",
                leaseDurationMs: 60_000,
                allowedKinds: [PhotosReconcileJobFactory.kind]
            )
        )

        XCTAssertEqual(try connection.fetchSources().first?.state, .authorizationRequired)
    }

    func testReconcilePublishesTwoMetadataBatchesAndSourceFilteringFindsThem() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let access = FakePhotosLibraryAccess(
            state: .authorized,
            batches: [
                [metadata("photos-a", name: "A.HEIC", type: "public.heic")],
                [
                    metadata("photos-b", name: "B.PNG", type: "public.png"),
                    metadata("photos-c", name: "C.WEBP", type: "org.webmproject.webp"),
                ],
            ]
        )
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let jobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, jobID]).next
        )
        _ = try await connection.connect()

        let queue = GRDBJobQueue(database: database, clock: clock, retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000))
        let handler = PhotosReconcileHandler(database: database, queue: queue, access: access, clock: clock)
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let result = try coordinator.claimAndExecuteOnce(
            ClaimNextInput(owner: "photos-test", leaseDurationMs: 60_000, allowedKinds: [PhotosReconcileJobFactory.kind])
        )
        XCTAssertEqual(result?.snapshot.state, .completed)

        let query = GRDBAssetCatalogQueryRepository(database: database)
        let all = try query.fetchAssetPage(
            AssetPageRequest(filter: AssetPageFilter(), sort: .newest, cursor: nil, limit: 100)
        )
        let photosOnly = try query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(sourceIDs: [sourceID]),
                sort: .newest,
                cursor: nil,
                limit: 100
            )
        )
        XCTAssertEqual(all.items.map(\.fileName).sorted { ($0 ?? "") < ($1 ?? "") }, ["A.HEIC", "B.PNG", "C.WEBP"])
        XCTAssertEqual(photosOnly.items.count, 3)
        XCTAssertEqual(Set(photosOnly.items.map(\.sourceID)), [sourceID])
    }

    func testReconcilePersistsPhotoKitVideoMetadataAndKeepsMediaPagesDisjoint() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let video = PhotosAssetMetadata(
            localIdentifier: "photos-video-a",
            fileName: "Clip.MOV",
            mediaType: "com.apple.quicktime-movie",
            width: 1_920,
            height: 1_080,
            createdAtMs: DatabaseTestSupport.timestampMs,
            modifiedAtMs: DatabaseTestSupport.timestampMs,
            mediaKind: .video,
            durationMs: 12_345,
            location: AssetLocationCoordinate(latitude: 35.6895, longitude: 139.6917)
        )
        let access = FakePhotosLibraryAccess(
            state: .authorized,
            batches: [
                [metadata("photos-image-a", name: "Still.HEIC", type: "public.heic"), video],
            ]
        )
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let jobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, jobID]).next
        )
        _ = try await connection.connect()

        let queue = GRDBJobQueue(
            database: database,
            clock: clock,
            retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000)
        )
        let handler = PhotosReconcileHandler(database: database, queue: queue, access: access, clock: clock)
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )

        let result = try coordinator.claimAndExecuteOnce(
            ClaimNextInput(
                owner: "photos-video-metadata-test",
                leaseDurationMs: 60_000,
                allowedKinds: [PhotosReconcileJobFactory.kind]
            )
        )
        XCTAssertEqual(result?.snapshot.state, .completed)

        let query = GRDBAssetCatalogQueryRepository(database: database)
        let photos = try query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(sourceIDs: [sourceID], mediaKinds: [.image]),
                sort: .newest,
                cursor: nil,
                limit: 100
            )
        )
        let videos = try query.fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(sourceIDs: [sourceID], mediaKinds: [.video]),
                sort: .newest,
                cursor: nil,
                limit: 100
            )
        )

        XCTAssertEqual(photos.items.map(\.fileName), ["Still.HEIC"])
        XCTAssertEqual(videos.items.map(\.fileName), ["Clip.MOV"])
        XCTAssertEqual(videos.items.first?.mediaKind, .video)
        XCTAssertEqual(videos.items.first?.durationMs, 12_345)

        let assetID = try XCTUnwrap(videos.items.first?.assetID)
        let map = try LibraryDiscoveryTests.productGeography()
        let discovery = LibraryDiscovery(database: database, geography: { map })
        let city = try SemanticFilters.parse(Data(
            #"{"year":2023,"place":"东京","kind":"video","format":"mov","minSeconds":12}"#.utf8))
        let cityResult = try discovery.search(city, source: sourceID)
        XCTAssertEqual(cityResult.matches.map(\.id), [assetID])
        XCTAssertEqual(cityResult.pendingCount, 1)
        XCTAssertEqual(cityResult.matches.first?.facts.origin, .applePhotos)
        XCTAssertEqual(cityResult.matches.first?.facts.availability, "localCheckRequired")
        let current = try query.fetchInspectorDetail(assetID: assetID)
        let technical = VideoTechnicalMetadata(codec: "avc1", nominalFrameRate: 30,
                                               estimatedDataRate: 120_000, audioTrackCount: 1)
        XCTAssertTrue(try query.recordPhotoKitVideoTechnicalMetadata(
            assetID: assetID, expectedRevision: current.contentRevision, metadata: technical, timestampMs: clock.nowMs
        ))
        for changesContent in [false, true] {
            let next = PhotosAssetMetadata(
                localIdentifier: video.localIdentifier, fileName: video.fileName, mediaType: video.mediaType,
                width: video.width, height: video.height, createdAtMs: video.createdAtMs,
                modifiedAtMs: changesContent ? clock.nowMs + 1 : video.modifiedAtMs,
                mediaKind: .video, durationMs: video.durationMs
            )
            let nextAccess = FakePhotosLibraryAccess(state: .authorized, batches: [[next]])
            _ = try queue.enqueue(PhotosReconcileJobFactory.makeEnqueueCommand(
                jobID: UUID(), sourceID: sourceID, notBeforeMs: clock.nowMs
            ))
            let nextCoordinator = JobExecutionCoordinator(
                queue: queue,
                registry: MultiJobHandlerRegistry(handlers: [PhotosReconcileHandler(
                    database: database, queue: queue, access: nextAccess, clock: clock
                )]), leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
            )
            XCTAssertEqual(try nextCoordinator.claimAndExecuteOnce(ClaimNextInput(
                owner: "photos-video-technical-invalidation", leaseDurationMs: 60_000,
                allowedKinds: [PhotosReconcileJobFactory.kind]
            ))?.snapshot.state, .completed)
            let refreshed = try query.fetchInspectorDetail(assetID: assetID)
            // Removing GPS alone must retire the location hint even when video bytes are unchanged.
            XCTAssertTrue(try discovery.search(city, source: sourceID).matches.isEmpty)
            XCTAssertEqual(refreshed.videoTechnicalMetadata, changesContent ? nil : technical)
            XCTAssertEqual(refreshed.contentRevision, current.contentRevision + (changesContent ? 1 : 0))
        }
    }

    func testReconcileUsesPersistedChangeCursorForIncrementalAssetChanges() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let first = metadata("photos-a", name: "A.HEIC", type: "public.heic")
        let removed = metadata("photos-b", name: "B.PNG", type: "public.png")
        let inserted = metadata("photos-c", name: "C.WEBP", type: "org.webmproject.webp")
        let updated = metadata("photos-a", name: "A-UPDATED.HEIC", type: "public.heic")
        let oldToken = Data("photos-token-1".utf8)
        let newToken = Data("photos-token-2".utf8)
        let access = FakePhotosLibraryAccess(
            state: .authorized,
            batches: [[first, removed]],
            persistentChanges: [
                PhotosPersistentChangeBatch(
                    upsertedAssets: [updated, inserted],
                    deletedLocalIdentifiers: [removed.localIdentifier],
                    changeToken: newToken
                ),
            ]
        )
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let firstJobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let secondJobID = UUID(uuidString: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, firstJobID]).next
        )
        _ = try await connection.connect()

        let queue = GRDBJobQueue(database: database, clock: clock, retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000))
        let fullScanHandler = PhotosReconcileHandler(database: database, queue: queue, access: access, clock: clock)
        let fullScanCoordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [fullScanHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let claim = ClaimNextInput(
            owner: "photos-change-history-test",
            leaseDurationMs: 60_000,
            allowedKinds: [PhotosReconcileJobFactory.kind]
        )
        XCTAssertEqual(try fullScanCoordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)
        try await database.pool.write { db in
            try db.execute(
                sql: "UPDATE source SET sync_cursor = ? WHERE id = ?",
                arguments: [oldToken, sourceID.uuidString.lowercased()]
            )
        }

        _ = try queue.enqueue(
            PhotosReconcileJobFactory.makeEnqueueCommand(
                jobID: secondJobID,
                sourceID: sourceID,
                notBeforeMs: clock.nowMs
            )
        )
        let incrementalHandler = PhotosReconcileHandler(
            database: database,
            queue: queue,
            access: access,
            changeHistory: access,
            clock: clock
        )
        let incrementalCoordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [incrementalHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        XCTAssertEqual(try incrementalCoordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)

        let evidence = try await database.pool.read { db in
            (
                assets: try Row.fetchAll(
                    db,
                    sql: """
                    SELECT photos_local_identifier, file_name, availability, content_revision
                    FROM asset WHERE source_id = ? ORDER BY photos_local_identifier
                    """,
                    arguments: [sourceID.uuidString.lowercased()]
                ),
                cursor: try Data.fetchOne(
                    db,
                    sql: "SELECT sync_cursor FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                )
            )
        }
        XCTAssertEqual(evidence.assets.count, 3)
        let assetsByIdentifier = Dictionary(
            uniqueKeysWithValues: evidence.assets.compactMap { row -> (String, Row)? in
                guard let identifier: String = row["photos_local_identifier"] else { return nil }
                return (identifier, row)
            }
        )
        XCTAssertEqual(assetsByIdentifier["photos-a"]?["file_name"] as String?, "A-UPDATED.HEIC")
        XCTAssertEqual(
            assetsByIdentifier["photos-a"]?["availability"] as String?,
            AssetAvailability.available.rawValue
        )
        XCTAssertEqual(assetsByIdentifier["photos-a"]?["content_revision"] as Int?, 2)
        XCTAssertEqual(
            assetsByIdentifier["photos-b"]?["availability"] as String?,
            AssetAvailability.missing.rawValue
        )
        XCTAssertEqual(assetsByIdentifier["photos-c"]?["file_name"] as String?, "C.WEBP")
        XCTAssertEqual(
            assetsByIdentifier["photos-c"]?["availability"] as String?,
            AssetAvailability.available.rawValue
        )
        XCTAssertEqual(evidence.cursor, newToken)
        XCTAssertEqual(access.enumerationStartOffsets, [0])
        XCTAssertEqual(access.requestedChangeTokens, [oldToken])
    }

    func testInvalidChangeCursorFallsBackToFullGenerationBeforeMarkingMissing() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let retained = metadata("photos-a", name: "A.HEIC", type: "public.heic")
        let removed = metadata("photos-b", name: "B.PNG", type: "public.png")
        let changedDuringScan = metadata("photos-c", name: "C.WEBP", type: "org.webmproject.webp")
        let invalidToken = Data("photos-expired-token".utf8)
        let replacementToken = Data("photos-replacement-token".utf8)
        let replayedToken = Data("photos-replayed-token".utf8)
        let access = FakePhotosLibraryAccess(
            state: .authorized,
            batches: [[retained, removed]],
            persistentChanges: [
                PhotosPersistentChangeBatch(
                    upsertedAssets: [changedDuringScan],
                    deletedLocalIdentifiers: [],
                    changeToken: replayedToken
                ),
            ],
            currentChangeToken: replacementToken,
            invalidChangeTokens: [invalidToken]
        )
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let firstJobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let secondJobID = UUID(uuidString: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, firstJobID]).next
        )
        _ = try await connection.connect()
        let queue = GRDBJobQueue(database: database, clock: clock, retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000))
        let fullScanHandler = PhotosReconcileHandler(database: database, queue: queue, access: access, clock: clock)
        let fullScanCoordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [fullScanHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let claim = ClaimNextInput(
            owner: "photos-invalid-token-test",
            leaseDurationMs: 60_000,
            allowedKinds: [PhotosReconcileJobFactory.kind]
        )
        XCTAssertEqual(try fullScanCoordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)
        try await database.pool.write { db in
            try db.execute(
                sql: "UPDATE source SET sync_cursor = ? WHERE id = ?",
                arguments: [invalidToken, sourceID.uuidString.lowercased()]
            )
        }
        access.configure(batches: [[retained]], failAfterBatches: false)
        _ = try queue.enqueue(
            PhotosReconcileJobFactory.makeEnqueueCommand(
                jobID: secondJobID,
                sourceID: sourceID,
                notBeforeMs: clock.nowMs
            )
        )

        let recoveryHandler = PhotosReconcileHandler(
            database: database,
            queue: queue,
            access: access,
            changeHistory: access,
            clock: clock
        )
        let recoveryCoordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [recoveryHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        XCTAssertEqual(try recoveryCoordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)

        let evidence = try await database.pool.read { db in
            (
                availability: try String.fetchOne(
                    db,
                    sql: "SELECT availability FROM asset WHERE photos_local_identifier = 'photos-b'"
                ),
                cursor: try Data.fetchOne(
                    db,
                    sql: "SELECT sync_cursor FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                ),
                replayedAssetCount: try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM asset WHERE photos_local_identifier = 'photos-c'"
                )
            )
        }
        XCTAssertEqual(evidence.availability, AssetAvailability.missing.rawValue)
        XCTAssertEqual(evidence.cursor, replayedToken)
        XCTAssertEqual(evidence.replayedAssetCount, 1)
        XCTAssertEqual(access.enumerationStartOffsets, [0, 0])
        XCTAssertEqual(access.requestedChangeTokens, [invalidToken, replacementToken])
    }

    func testPhotoLibraryObserverOnlyCoalescesOneReconcileJob() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let access = FakePhotosLibraryAccess(state: .authorized)
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let firstJobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let observedJobID = UUID(uuidString: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, firstJobID]).next
        )
        _ = try await connection.connect()
        let queue = GRDBJobQueue(database: database, clock: clock, retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000))
        let handler = PhotosReconcileHandler(database: database, queue: queue, access: access, clock: clock)
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let claim = ClaimNextInput(
            owner: "photos-observer-test",
            leaseDurationMs: 60_000,
            allowedKinds: [PhotosReconcileJobFactory.kind]
        )
        XCTAssertEqual(try coordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)

        let observer = FakePhotosChangeObserver()
        let notifications = PhotosObserverNotificationRecorder()
        let changeCoordinator = PhotosLibraryChangeObserverCoordinator(
            observer: observer,
            database: database,
            clock: clock,
            idGenerator: IDSequence([observedJobID]).next
        )
        changeCoordinator.start {
            notifications.record()
        }
        observer.emitChange()
        observer.emitChange()
        changeCoordinator.stop()
        observer.emitChange()

        let evidence = try await database.pool.read { db in
            (
                activeJobs: try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*) FROM job
                    WHERE kind = ? AND state IN ('pending', 'running', 'paused', 'retryableFailed')
                    """,
                    arguments: [PhotosReconcileJobFactory.kind]
                ),
                assets: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset")
            )
        }
        XCTAssertEqual(evidence.activeJobs, 1)
        XCTAssertEqual(evidence.assets, 0)
        XCTAssertEqual(notifications.count, 3)
    }

    func testPhotoLibraryObserverStartupQueuesCatchUpWithoutFabricatingAChangeEvent() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let access = FakePhotosLibraryAccess(state: .authorized)
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let firstJobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let startupJobID = UUID(uuidString: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, firstJobID]).next
        )
        _ = try await connection.connect()

        let queue = GRDBJobQueue(database: database, clock: clock, retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000))
        let handler = PhotosReconcileHandler(database: database, queue: queue, access: access, clock: clock)
        let execution = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let claim = ClaimNextInput(
            owner: "photos-startup-catch-up-test",
            leaseDurationMs: 60_000,
            allowedKinds: [PhotosReconcileJobFactory.kind]
        )
        XCTAssertEqual(try execution.claimAndExecuteOnce(claim)?.snapshot.state, .completed)

        PhotosLibraryChangeObserverCoordinator(
            observer: FakePhotosChangeObserver(),
            database: database,
            clock: clock,
            idGenerator: IDSequence([startupJobID]).next
        ).start()

        let evidence = try await database.pool.read { db in
            (
                activeJobs: try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*) FROM job
                    WHERE kind = ? AND state IN ('pending', 'running', 'paused', 'retryableFailed')
                    """,
                    arguments: [PhotosReconcileJobFactory.kind]
                ),
                dirtyEpoch: try Int.fetchOne(
                    db,
                    sql: "SELECT dirty_epoch FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                )
            )
        }
        XCTAssertEqual(evidence.activeJobs, 1)
        XCTAssertEqual(evidence.dirtyEpoch, 0)
    }

    func testPhotoLibraryObserverDoesNotNotifyWithoutActivePhotosSource() throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let disabledSourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        try database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (
                    id, kind, display_name, bookmark, state,
                    created_at_ms, updated_at_ms
                ) VALUES (?, 'photos', 'Apple Photos', NULL, 'disabled', ?, ?)
                """,
                arguments: [
                    disabledSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
        }
        let observer = FakePhotosChangeObserver()
        let availability = FakePhotosAvailabilityObserver()
        let notifications = PhotosObserverNotificationRecorder()
        let coordinator = PhotosLibraryChangeObserverCoordinator(
            observer: observer,
            availabilityObserver: availability,
            database: database
        )
        coordinator.start {
            notifications.record()
        }

        observer.emitChange()

        XCTAssertEqual(observer.startCount, 0)
        XCTAssertEqual(availability.startCount, 0)
        XCTAssertEqual(notifications.count, 0)
        let jobCount = try database.pool.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM job WHERE kind = ?",
                arguments: [PhotosReconcileJobFactory.kind]
            )
        }
        XCTAssertEqual(jobCount, 0)

        try database.pool.write { db in
            try db.execute(
                sql: "UPDATE source SET state = 'active' WHERE id = ?",
                arguments: [disabledSourceID.uuidString.lowercased()]
            )
        }
        coordinator.refreshRegistration()

        XCTAssertEqual(observer.startCount, 1)
        XCTAssertEqual(availability.startCount, 1)
    }

    func testPhotoLibraryUnavailabilitySuspendsSourceWithoutChangingAssetFacts() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let assetID = UUID(uuidString: "33333333-4444-5555-6666-777777777777")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: FakePhotosLibraryAccess(state: .authorized),
            clock: clock,
            idGenerator: IDSequence([
                sourceID,
                UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!,
            ]).next
        )
        _ = try await connection.connect()
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'photos', NULL, 'photos-existing', 'public.jpeg', 'available', ?, ?, 'Existing.jpg')
                """,
                arguments: [
                    assetID.uuidString.lowercased(), sourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
        }

        let changes = FakePhotosChangeObserver()
        let availability = FakePhotosAvailabilityObserver()
        let notifications = PhotosObserverNotificationRecorder()
        let coordinator = PhotosLibraryChangeObserverCoordinator(
            observer: changes,
            availabilityObserver: availability,
            database: database,
            clock: clock
        )
        coordinator.start { notifications.record() }
        let notificationsBeforeLoss = notifications.count

        availability.emit(.systemLibrarySwitch)

        let evidence = try await database.pool.read { db in
            (
                sourceState: try String.fetchOne(
                    db,
                    sql: "SELECT state FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                ),
                assetAvailability: try String.fetchOne(
                    db,
                    sql: "SELECT availability FROM asset WHERE id = ?",
                    arguments: [assetID.uuidString.lowercased()]
                ),
                activeJobs: try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*) FROM job
                    WHERE source_id = ? AND kind = ?
                        AND state IN ('pending', 'running', 'paused', 'retryableFailed')
                    """,
                    arguments: [sourceID.uuidString.lowercased(), PhotosReconcileJobFactory.kind]
                )
            )
        }
        XCTAssertEqual(evidence.sourceState, SourceState.unavailable.rawValue)
        XCTAssertEqual(evidence.assetAvailability, AssetAvailability.available.rawValue)
        XCTAssertEqual(evidence.activeJobs, 0)
        XCTAssertEqual(notifications.count, notificationsBeforeLoss + 1)
    }

    func testPhotoLibraryAlreadyUnavailableAtStartupSuspendsSourceBeforeObservation() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let assetID = UUID(uuidString: "33333333-4444-5555-6666-777777777777")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: FakePhotosLibraryAccess(state: .authorized),
            clock: clock,
            idGenerator: IDSequence([
                sourceID,
                UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!,
            ]).next
        )
        _ = try await connection.connect()
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'photos', NULL, 'photos-existing', 'public.jpeg',
                          'available', ?, ?, 'Existing.jpg')
                """,
                arguments: [
                    assetID.uuidString.lowercased(), sourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
        }

        let changes = FakePhotosChangeObserver()
        let availability = FakePhotosAvailabilityObserver(currentReason: .other)
        let notifications = PhotosObserverNotificationRecorder()
        PhotosLibraryChangeObserverCoordinator(
            observer: changes,
            availabilityObserver: availability,
            database: database,
            clock: clock
        ).start { notifications.record() }

        let evidence = try await database.pool.read { db in
            (
                sourceState: try String.fetchOne(
                    db,
                    sql: "SELECT state FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                ),
                assetAvailability: try String.fetchOne(
                    db,
                    sql: "SELECT availability FROM asset WHERE id = ?",
                    arguments: [assetID.uuidString.lowercased()]
                ),
                activeJobs: try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*) FROM job
                    WHERE source_id = ? AND kind = ?
                        AND state IN ('pending', 'running', 'paused', 'retryableFailed')
                    """,
                    arguments: [sourceID.uuidString.lowercased(), PhotosReconcileJobFactory.kind]
                )
            )
        }
        XCTAssertEqual(evidence.sourceState, SourceState.unavailable.rawValue)
        XCTAssertEqual(evidence.assetAvailability, AssetAvailability.available.rawValue)
        XCTAssertEqual(evidence.activeJobs, 0)
        XCTAssertEqual(changes.startCount, 0)
        XCTAssertEqual(availability.startCount, 0)
        XCTAssertEqual(notifications.count, 1)
    }

    func testReconcileLibraryUnavailableSuspendsSourceWhenObserverMissedTransition() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let assetID = UUID(uuidString: "33333333-4444-5555-6666-777777777777")!
        let jobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: FakePhotosLibraryAccess(state: .authorized),
            clock: clock,
            idGenerator: IDSequence([sourceID, jobID]).next
        )
        _ = try await connection.connect()
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'photos', NULL, 'photos-existing', 'public.jpeg',
                          'available', ?, ?, 'Existing.jpg')
                """,
                arguments: [
                    assetID.uuidString.lowercased(), sourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
        }

        let queue = GRDBJobQueue(
            database: database,
            clock: clock,
            retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000)
        )
        let handler = PhotosReconcileHandler(
            database: database,
            queue: queue,
            access: UnavailablePhotosLibraryAccess(),
            clock: clock
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let result = try coordinator.claimAndExecuteOnce(
            ClaimNextInput(
                owner: "photos-unavailable-fallback-test",
                leaseDurationMs: 60_000,
                allowedKinds: [PhotosReconcileJobFactory.kind]
            )
        )

        let evidence = try await database.pool.read { db in
            (
                sourceState: try String.fetchOne(
                    db,
                    sql: "SELECT state FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                ),
                assetAvailability: try String.fetchOne(
                    db,
                    sql: "SELECT availability FROM asset WHERE id = ?",
                    arguments: [assetID.uuidString.lowercased()]
                )
            )
        }
        XCTAssertEqual(result?.snapshot.state, .terminalFailed)
        XCTAssertEqual(result?.snapshot.lastErrorCode, .photosSourceUnavailable)
        XCTAssertEqual(evidence.sourceState, SourceState.unavailable.rawValue)
        XCTAssertEqual(evidence.assetAvailability, AssetAvailability.available.rawValue)
    }

    func testUnavailablePhotosSourceCannotBeSilentlyReactivatedByConnect() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: FakePhotosLibraryAccess(state: .authorized),
            clock: clock,
            idGenerator: IDSequence([
                sourceID,
                UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!,
            ]).next
        )
        _ = try await connection.connect()
        let availability = FakePhotosAvailabilityObserver()
        PhotosLibraryChangeObserverCoordinator(
            observer: FakePhotosChangeObserver(),
            availabilityObserver: availability,
            database: database,
            clock: clock
        ).start()
        availability.emit(.systemLibrarySwitch)

        do {
            _ = try await connection.connect()
            XCTFail("Expected unavailable source to require an explicit future rebind flow")
        } catch {
            XCTAssertEqual(error as? PhotosLibraryError, .libraryUnavailable)
        }

        let deniedConnection = PhotosLibraryConnectionService(
            database: database,
            access: FakePhotosLibraryAccess(state: .denied),
            clock: clock
        )
        do {
            _ = try await deniedConnection.connect()
            XCTFail("Expected unavailable source state to take precedence over authorization changes")
        } catch {
            XCTAssertEqual(error as? PhotosLibraryError, .libraryUnavailable)
        }

        let evidence = try await database.pool.read { db in
            (
                sourceState: try String.fetchOne(
                    db,
                    sql: "SELECT state FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                ),
                activeJobs: try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*) FROM job
                    WHERE source_id = ? AND kind = ?
                        AND state IN ('pending', 'running', 'paused', 'retryableFailed')
                    """,
                    arguments: [sourceID.uuidString.lowercased(), PhotosReconcileJobFactory.kind]
                )
            )
        }
        XCTAssertEqual(evidence.sourceState, SourceState.unavailable.rawValue)
        XCTAssertEqual(evidence.activeJobs, 0)
    }

    func testConnectRechecksUnavailableSourceAfterAuthorizationWait() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let unavailableSourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let access = SuspendedPhotosAuthorizationAccess()
        let service = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs),
            idGenerator: IDSequence([
                UUID(uuidString: "22222222-3333-4444-5555-666666666666")!,
                UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!,
            ]).next
        )

        let connection = Task { try await service.connect() }
        for _ in 0 ..< 10_000 where !access.hasPendingRequest {
            await Task.yield()
        }
        XCTAssertTrue(access.hasPendingRequest)
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (
                    id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms
                ) VALUES (?, 'photos', 'Apple Photos', NULL, 'unavailable', ?, ?)
                """,
                arguments: [
                    unavailableSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
        }
        access.resumeAuthorization(with: .authorized)

        do {
            _ = try await connection.value
            XCTFail("Expected the transaction recheck to require explicit rebind")
        } catch {
            XCTAssertEqual(error as? PhotosLibraryError, .libraryUnavailable)
        }

        let evidence = try await database.pool.read { db in
            (
                photosSourceCount: try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM source WHERE kind = 'photos'"
                ),
                activeSourceCount: try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM source WHERE kind = 'photos' AND state = 'active'"
                ),
                jobCount: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job")
            )
        }
        XCTAssertEqual(evidence.photosSourceCount, 1)
        XCTAssertEqual(evidence.activeSourceCount, 0)
        XCTAssertEqual(evidence.jobCount, 0)
    }

    func testExplicitRebindCreatesDistinctActiveSourceAndPreservesHistoricalFacts() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let historicalSourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let historicalJobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let historicalAssetID = UUID(uuidString: "33333333-4444-5555-6666-777777777777")!
        let tagID = UUID(uuidString: "44444444-5555-6666-7777-888888888888")!
        let activeSourceID = UUID(uuidString: "22222222-3333-4444-5555-666666666666")!
        let activeJobID = UUID(uuidString: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff")!
        let activeAssetID = UUID(uuidString: "55555555-6666-7777-8888-999999999999")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: FakePhotosLibraryAccess(state: .authorized),
            clock: clock,
            idGenerator: IDSequence([
                historicalSourceID,
                historicalJobID,
                activeSourceID,
                activeJobID,
            ]).next
        )
        _ = try await connection.connect()
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'photos', NULL, 'shared-local-identifier', 'public.jpeg',
                          'available', ?, ?, 'Historical.jpg')
                """,
                arguments: [
                    historicalAssetID.uuidString.lowercased(),
                    historicalSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO tag (id, name, normalized_name, state, created_at_ms, updated_at_ms)
                VALUES (?, 'Keep', 'keep', 'active', ?, ?)
                """,
                arguments: [
                    tagID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO asset_tag_decision (asset_id, tag_id, decision, updated_at_ms)
                VALUES (?, ?, 'accepted', ?)
                """,
                arguments: [
                    historicalAssetID.uuidString.lowercased(),
                    tagID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: "UPDATE source SET state = 'unavailable' WHERE id = ?",
                arguments: [historicalSourceID.uuidString.lowercased()]
            )
            try db.execute(
                sql: "UPDATE job SET state = 'cancelled' WHERE id = ?",
                arguments: [historicalJobID.uuidString.lowercased()]
            )
        }

        let outcome = try await connection.rebind(unavailableSourceID: historicalSourceID)
        XCTAssertEqual(
            outcome,
            .rebound(previousSourceID: historicalSourceID, sourceID: activeSourceID)
        )
        do {
            _ = try await connection.rebind(unavailableSourceID: historicalSourceID)
            XCTFail("Expected the existing active Photos source to block a second rebind")
        } catch {
            XCTAssertEqual(error as? PhotosLibraryError, .libraryUnavailable)
        }

        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'photos', NULL, 'shared-local-identifier', 'public.jpeg',
                          'available', ?, ?, 'Current.jpg')
                """,
                arguments: [
                    activeAssetID.uuidString.lowercased(),
                    activeSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
        }

        let evidence = try await database.pool.read { db in
            (
                photosSourceCount: try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM source WHERE kind = 'photos'"
                ),
                activeSourceCount: try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM source WHERE kind = 'photos' AND state = 'active'"
                ),
                historicalState: try String.fetchOne(
                    db,
                    sql: "SELECT state FROM source WHERE id = ?",
                    arguments: [historicalSourceID.uuidString.lowercased()]
                ),
                historicalAssetCount: try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM asset WHERE id = ? AND source_id = ?",
                    arguments: [
                        historicalAssetID.uuidString.lowercased(),
                        historicalSourceID.uuidString.lowercased(),
                    ]
                ),
                historicalDecisionCount: try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM asset_tag_decision WHERE asset_id = ? AND tag_id = ?",
                    arguments: [
                        historicalAssetID.uuidString.lowercased(),
                        tagID.uuidString.lowercased(),
                    ]
                ),
                sharedIdentifierCount: try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM asset WHERE photos_local_identifier = 'shared-local-identifier'"
                ),
                newActiveJobCount: try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*) FROM job
                    WHERE id = ? AND source_id = ? AND state = 'pending'
                    """,
                    arguments: [
                        activeJobID.uuidString.lowercased(),
                        activeSourceID.uuidString.lowercased(),
                    ]
                )
            )
        }
        XCTAssertEqual(evidence.photosSourceCount, 2)
        XCTAssertEqual(evidence.activeSourceCount, 1)
        XCTAssertEqual(evidence.historicalState, SourceState.unavailable.rawValue)
        XCTAssertEqual(evidence.historicalAssetCount, 1)
        XCTAssertEqual(evidence.historicalDecisionCount, 1)
        XCTAssertEqual(evidence.sharedIdentifierCount, 2)
        XCTAssertEqual(evidence.newActiveJobCount, 1)
    }

    func testConnectReusesCurrentActiveSourceWhenHistoricalUnavailableSourceExists() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let historicalSourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let activeSourceID = UUID(uuidString: "22222222-3333-4444-5555-666666666666")!
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (
                    id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms
                ) VALUES (?, 'photos', 'Apple Photos', NULL, 'unavailable', ?, ?),
                         (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    historicalSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                    activeSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs + 1,
                    DatabaseTestSupport.timestampMs + 1,
                ]
            )
        }
        let service = PhotosLibraryConnectionService(
            database: database,
            access: FakePhotosLibraryAccess(state: .authorized),
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs + 2),
            idGenerator: IDSequence([
                UUID(uuidString: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff")!,
            ]).next
        )

        let outcome = try await service.connect()

        XCTAssertEqual(outcome, .alreadyConnected(sourceID: activeSourceID))
        let states = try await database.pool.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT id, state FROM source WHERE kind = 'photos' ORDER BY created_at_ms"
            )
        }
        XCTAssertEqual(states.map { $0["id"] as String }, [
            historicalSourceID.uuidString.lowercased(),
            activeSourceID.uuidString.lowercased(),
        ])
        XCTAssertEqual(states.map { $0["state"] as String }, [
            SourceState.unavailable.rawValue,
            SourceState.active.rawValue,
        ])
    }

    func testAuthorizationFailureDoesNotRewriteHistoricalUnavailableSource() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let historicalSourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let activeSourceID = UUID(uuidString: "22222222-3333-4444-5555-666666666666")!
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (
                    id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms
                ) VALUES (?, 'photos', 'Apple Photos', NULL, 'unavailable', ?, ?),
                         (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    historicalSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                    activeSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs + 1,
                    DatabaseTestSupport.timestampMs + 1,
                ]
            )
        }
        let service = PhotosLibraryConnectionService(
            database: database,
            access: FakePhotosLibraryAccess(state: .denied),
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs + 2)
        )

        do {
            _ = try await service.connect()
            XCTFail("Expected authorization denial")
        } catch {
            XCTAssertEqual(error as? PhotosLibraryError, .authorizationDenied)
        }

        let states = try await database.pool.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT id, state FROM source WHERE kind = 'photos' ORDER BY created_at_ms"
            )
        }
        XCTAssertEqual(states.map { $0["id"] as String }, [
            historicalSourceID.uuidString.lowercased(),
            activeSourceID.uuidString.lowercased(),
        ])
        XCTAssertEqual(states.map { $0["state"] as String }, [
            SourceState.unavailable.rawValue,
            SourceState.authorizationRequired.rawValue,
        ])
    }

    func testLibrarySwitchDuringFullReconcileCancelsWithoutPublishingAssetFacts() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let newAsset = metadata("photos-new", name: "New.HEIC", type: "public.heic")
        let access = FakePhotosLibraryAccess(state: .authorized, batches: [[newAsset]])
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let existingAssetID = UUID(uuidString: "33333333-4444-5555-6666-777777777777")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([
                sourceID,
                UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!,
            ]).next
        )
        _ = try await connection.connect()
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'photos', NULL, 'photos-existing', 'public.jpeg', 'available', ?, ?, 'Existing.jpg')
                """,
                arguments: [
                    existingAssetID.uuidString.lowercased(), sourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
        }

        let availability = FakePhotosAvailabilityObserver()
        PhotosLibraryChangeObserverCoordinator(
            observer: FakePhotosChangeObserver(),
            availabilityObserver: availability,
            database: database,
            clock: clock
        ).start()
        access.configureOnEnumerationStart { availability.emit(.systemLibrarySwitch) }

        let queue = GRDBJobQueue(
            database: database,
            clock: clock,
            retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000)
        )
        let handler = PhotosReconcileHandler(database: database, queue: queue, access: access, clock: clock)
        let execution = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let result = try execution.claimAndExecuteOnce(
            ClaimNextInput(
                owner: "photos-library-switch-test",
                leaseDurationMs: 60_000,
                allowedKinds: [PhotosReconcileJobFactory.kind]
            )
        )

        let evidence = try await database.pool.read { db in
            (
                sourceState: try String.fetchOne(
                    db,
                    sql: "SELECT state FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                ),
                existingAvailability: try String.fetchOne(
                    db,
                    sql: "SELECT availability FROM asset WHERE id = ?",
                    arguments: [existingAssetID.uuidString.lowercased()]
                ),
                newAssetCount: try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM asset WHERE photos_local_identifier = 'photos-new'"
                )
            )
        }
        XCTAssertEqual(result?.snapshot.state, .cancelled)
        XCTAssertEqual(evidence.sourceState, SourceState.unavailable.rawValue)
        XCTAssertEqual(evidence.existingAvailability, AssetAvailability.available.rawValue)
        XCTAssertEqual(evidence.newAssetCount, 0)
    }

    func testPhotoLibraryChangeDuringReconcileQueuesOneFollowUpJob() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let access = FakePhotosLibraryAccess(
            state: .authorized,
            batches: [[metadata("photos-a", name: "A.HEIC", type: "public.heic")]]
        )
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let firstJobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, firstJobID]).next
        )
        _ = try await connection.connect()

        let observer = FakePhotosChangeObserver()
        PhotosLibraryChangeObserverCoordinator(
            observer: observer,
            database: database,
            clock: clock
        ).start()
        access.configureOnEnumerationStart { observer.emitChange() }

        let queue = GRDBJobQueue(database: database, clock: clock, retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000))
        let handler = PhotosReconcileHandler(database: database, queue: queue, access: access, clock: clock)
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let claim = ClaimNextInput(
            owner: "photos-observer-race-test",
            leaseDurationMs: 60_000,
            allowedKinds: [PhotosReconcileJobFactory.kind]
        )
        XCTAssertEqual(try coordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)

        let evidence = try await database.pool.read { db in
            (
                activeJobs: try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*) FROM job
                    WHERE kind = ? AND state IN ('pending', 'running', 'paused', 'retryableFailed')
                    """,
                    arguments: [PhotosReconcileJobFactory.kind]
                ),
                totalJobs: try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM job WHERE kind = ?",
                    arguments: [PhotosReconcileJobFactory.kind]
                )
            )
        }
        XCTAssertEqual(evidence.activeJobs, 1)
        XCTAssertEqual(evidence.totalJobs, 2)
    }

    func testInterruptedReconcileDoesNotMarkUnseenAssetsMissingUntilSuccessfulResume() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let first = metadata("photos-a", name: "A.HEIC", type: "public.heic")
        let second = metadata("photos-b", name: "B.PNG", type: "public.png")
        let access = FakePhotosLibraryAccess(state: .authorized, batches: [[first, second]])
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let clock = MutableJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([
                sourceID,
                UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!,
            ]).next
        )
        _ = try await connection.connect()

        let queue = GRDBJobQueue(database: database, clock: clock, retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000))
        let handler = PhotosReconcileHandler(database: database, queue: queue, access: access, clock: clock)
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let claim = ClaimNextInput(
            owner: "photos-interruption-test",
            leaseDurationMs: 60_000,
            allowedKinds: [PhotosReconcileJobFactory.kind]
        )
        XCTAssertEqual(try coordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)

        _ = try queue.enqueue(
            PhotosReconcileJobFactory.makeEnqueueCommand(
                jobID: UUID(uuidString: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff")!,
                sourceID: sourceID,
                notBeforeMs: clock.nowMs
            )
        )
        access.configure(batches: [[first]], failAfterBatches: true)
        XCTAssertEqual(try coordinator.claimAndExecuteOnce(claim)?.snapshot.state, .retryableFailed)

        let afterFailure = try await availabilityByName(database)
        XCTAssertEqual(afterFailure["A.HEIC"], .available)
        XCTAssertEqual(afterFailure["B.PNG"], .available)

        access.configure(batches: [[first]], failAfterBatches: false)
        clock.setNowMs(clock.nowMs + 1_000)
        try queue.settleRetryableJobs()
        XCTAssertEqual(try coordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)

        let afterCompletion = try await availabilityByName(database)
        XCTAssertEqual(afterCompletion["A.HEIC"], .available)
        XCTAssertEqual(afterCompletion["B.PNG"], .missing)
    }

    func testInterruptedReconcileResumesAtPersistedPhotoKitOffsetAndReportsTotal() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let first = metadata("photos-a", name: "A.HEIC", type: "public.heic")
        let second = metadata("photos-b", name: "B.PNG", type: "public.png")
        let third = metadata("photos-c", name: "C.WEBP", type: "org.webmproject.webp")
        let access = FakePhotosLibraryAccess(state: .authorized, batches: [[first]])
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let clock = MutableJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([
                sourceID,
                UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!,
            ]).next
        )
        _ = try await connection.connect()

        let queue = GRDBJobQueue(database: database, clock: clock, retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000))
        let handler = PhotosReconcileHandler(database: database, queue: queue, access: access, clock: clock, batchSize: 1)
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let claim = ClaimNextInput(
            owner: "photos-resume-test",
            leaseDurationMs: 60_000,
            allowedKinds: [PhotosReconcileJobFactory.kind]
        )

        access.configure(batches: [[first]], failAfterBatches: true)
        XCTAssertEqual(try coordinator.claimAndExecuteOnce(claim)?.snapshot.state, .retryableFailed)

        access.configure(batches: [[first], [second], [third]], failAfterBatches: false)
        clock.setNowMs(clock.nowMs + 1_000)
        try queue.settleRetryableJobs()
        let resumed = try coordinator.claimAndExecuteOnce(claim)?.snapshot

        XCTAssertEqual(access.enumerationStartOffsets, [0, 1])
        XCTAssertEqual(resumed?.state, .completed)
        XCTAssertEqual(resumed?.progress, JobProgress(completed: 3, total: 3))
    }

    func testDefaultPhotosReconcileRenewsLeaseDuringSlowMetadataEnumeration() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let jobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let clock = MutableJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let access = LeaseAdvancingPhotosLibraryAccess(
            assetCount: 5,
            elapsedMsPerAsset: 13_000,
            clock: clock
        )
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, jobID]).next
        )
        _ = try await connection.connect()

        let queue = GRDBJobQueue(
            database: database,
            clock: clock,
            retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000)
        )
        let handler = PhotosReconcileHandler(
            database: database,
            queue: queue,
            access: access,
            clock: clock
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )

        let result = try coordinator.claimAndExecuteOnce(
            ClaimNextInput(
                owner: "slow-photos-metadata-test",
                leaseDurationMs: 60_000,
                allowedKinds: [PhotosReconcileJobFactory.kind]
            )
        )

        XCTAssertEqual(result?.snapshot.state, .completed)
        XCTAssertEqual(result?.snapshot.progress, JobProgress(completed: 5, total: 5))
        let assetCount = try await database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset")
        }
        XCTAssertEqual(assetCount, 5)
    }

    func testPhotosReconcileHeartbeatStopsEnumerationAtPauseBoundary() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let jobID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let clock = MutableJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let queue = GRDBJobQueue(
            database: database,
            clock: clock,
            retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000)
        )
        let access = LeaseAdvancingPhotosLibraryAccess(
            assetCount: 5,
            elapsedMsPerAsset: 13_000,
            clock: clock,
            afterAsset: { enumeratedCount in
                guard enumeratedCount == 2 else { return }
                _ = try? queue.applyStateCommand(
                    JobStateCommand(jobID: jobID, operation: .pause)
                )
            }
        )
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, jobID]).next
        )
        _ = try await connection.connect()

        let handler = PhotosReconcileHandler(
            database: database,
            queue: queue,
            access: access,
            clock: clock
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )

        let result = try coordinator.claimAndExecuteOnce(
            ClaimNextInput(
                owner: "slow-photos-pause-test",
                leaseDurationMs: 60_000,
                allowedKinds: [PhotosReconcileJobFactory.kind]
            )
        )

        XCTAssertEqual(result?.snapshot.state, .paused)
        XCTAssertEqual(access.enumeratedCount, 3)
        let assetCount = try await database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset")
        }
        XCTAssertEqual(assetCount, 0)
    }

    func testImageLoaderRoutesPhotosToLocalProviderAndFilesToDerivedCache() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let photosSourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let folderSourceID = UUID(uuidString: "22222222-3333-4444-5555-666666666666")!
        let photosAssetID = UUID(uuidString: "33333333-4444-5555-6666-777777777777")!
        let fileAssetID = UUID(uuidString: "44444444-5555-6666-7777-888888888888")!
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?),
                       (?, 'folder', 'Fixture', ?, 'active', ?, ?)
                """,
                arguments: [
                    photosSourceID.uuidString.lowercased(), DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs, folderSourceID.uuidString.lowercased(), Data([1]),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'photos', NULL, 'photos-local', 'public.jpeg', 'available', ?, ?, 'Photo.jpg'),
                         (?, ?, 'file', 'File.jpg', NULL, 'public.jpeg', 'available', ?, ?, 'File.jpg')
                """,
                arguments: [
                    photosAssetID.uuidString.lowercased(), photosSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                    fileAssetID.uuidString.lowercased(), folderSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
        }
        let photos = FakePhotosLibraryAccess(state: .authorized, localImageData: Data("photos".utf8))
        let files = FakeDerivedImageCache(data: Data("file".utf8))
        let loader = LibraryAssetImageLoader(database: database, fileImages: files, photosImages: photos)

        let photosData = try await loader.load(assetID: photosAssetID, variant: .grid)
        let fileData = try await loader.load(assetID: fileAssetID, variant: .preview)
        XCTAssertEqual(photosData, Data("photos".utf8))
        XCTAssertEqual(fileData, Data("file".utf8))
        XCTAssertEqual(photos.requestedVariants, [.grid])
        XCTAssertEqual(files.requestedVariants, [.preview])
    }

    func testOriginalAspectFolderThumbnailIsGeneratedOnlyByExplicitPrewarm() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID()
        let assetID = UUID()
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (
                    id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms
                ) VALUES (?, 'folder', 'Fixture', ?, 'active', ?, ?)
                """,
                arguments: [
                    sourceID.uuidString.lowercased(),
                    Data([1]),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, media_type, availability,
                    record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'file', 'Landscape.jpg', 'public.jpeg', 'available', ?, ?,
                          'Landscape.jpg')
                """,
                arguments: [
                    assetID.uuidString.lowercased(),
                    sourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
        }
        let files = FakeDerivedImageCache(data: Data("original-aspect-folder".utf8))
        let loader = LibraryAssetImageLoader(
            database: database,
            fileImages: files,
            photosImages: FakePhotosLibraryAccess(state: .authorized)
        )

        let uncached = try await loader.loadOriginalAspectThumbnailIfCached(assetID: assetID)
        XCTAssertNil(uncached)
        XCTAssertEqual(files.requestedVariants, [])

        let prewarmed = try await loader.prewarmOriginalAspectThumbnail(assetID: assetID)
        XCTAssertEqual(prewarmed, Data("original-aspect-folder".utf8))
        XCTAssertEqual(files.requestedVariants, [.gridOriginal])

        let cached = try await loader.loadOriginalAspectThumbnailIfCached(assetID: assetID)
        XCTAssertEqual(cached, Data("original-aspect-folder".utf8))
        XCTAssertEqual(files.requestedVariants, [.gridOriginal])
    }

    func testImageLoaderDoesNotResolveHistoricalIdentifierAgainstCurrentPhotosLibrary() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let historicalSourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let activeSourceID = UUID(uuidString: "22222222-3333-4444-5555-666666666666")!
        let historicalAssetID = UUID(uuidString: "33333333-4444-5555-6666-777777777777")!
        let activeAssetID = UUID(uuidString: "44444444-5555-6666-7777-888888888888")!
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'photos', 'Apple Photos', NULL, 'unavailable', ?, ?),
                       (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    historicalSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                    activeSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs + 1,
                    DatabaseTestSupport.timestampMs + 1,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'photos', NULL, 'shared-local-identifier', 'public.jpeg',
                          'available', ?, ?, 'Historical.jpg'),
                         (?, ?, 'photos', NULL, 'shared-local-identifier', 'public.jpeg',
                          'available', ?, ?, 'Current.jpg')
                """,
                arguments: [
                    historicalAssetID.uuidString.lowercased(),
                    historicalSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                    activeAssetID.uuidString.lowercased(),
                    activeSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs + 1,
                    DatabaseTestSupport.timestampMs + 1,
                ]
            )
        }
        let photos = FakePhotosLibraryAccess(
            state: .authorized,
            localImageData: Data("current-library-photo".utf8)
        )
        let loader = LibraryAssetImageLoader(
            database: database,
            fileImages: FakeDerivedImageCache(data: Data()),
            photosImages: photos
        )

        do {
            _ = try await loader.load(assetID: historicalAssetID, variant: .preview)
            XCTFail("Expected historical source to avoid resolving against the current library")
        } catch {
            XCTAssertEqual(error as? PhotosLibraryError, .libraryUnavailable)
        }
        XCTAssertEqual(photos.requestedVariants, [])

        let activeData = try await loader.load(assetID: activeAssetID, variant: .preview)
        XCTAssertEqual(activeData, Data("current-library-photo".utf8))
        XCTAssertEqual(photos.requestedVariants, [.preview])
    }

    func testImageLoaderPersistsLocalPhotosThumbnailAndReusesItAfterRecreation() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let assetID = UUID(uuidString: "33333333-4444-5555-6666-777777777777")!
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    sourceID.uuidString.lowercased(), DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'photos', NULL, 'photos-local', 'public.jpeg', 'available', ?, ?, 'Photo.jpg')
                """,
                arguments: [
                    assetID.uuidString.lowercased(), sourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
        }

        let localBytes = Data("local-photo".utf8)
        let persistedBytes = Data("persisted-thumbnail".utf8)
        let photos = FakePhotosLibraryAccess(state: .authorized, localImageData: localBytes)
        let thumbnails = FakePhotoThumbnailCache(storedResult: persistedBytes)
        let firstLoader = LibraryAssetImageLoader(
            database: database,
            fileImages: FakeDerivedImageCache(data: Data()),
            photosImages: photos,
            photoThumbnails: thumbnails
        )

        let firstResult = try await firstLoader.load(assetID: assetID, variant: .grid)
        XCTAssertEqual(firstResult, persistedBytes)
        XCTAssertEqual(photos.requestedVariants, [.grid])
        XCTAssertEqual(thumbnails.storedSourceBytes, [localBytes])

        let unavailablePhotos = FakePhotosLibraryAccess(
            state: .authorized,
            localImageError: .libraryUnavailable
        )
        let reopenedLoader = LibraryAssetImageLoader(
            database: database,
            fileImages: FakeDerivedImageCache(data: Data()),
            photosImages: unavailablePhotos,
            photoThumbnails: thumbnails
        )
        let reopenedResult = try await reopenedLoader.load(assetID: assetID, variant: .grid)
        XCTAssertEqual(reopenedResult, persistedBytes)
        XCTAssertEqual(unavailablePhotos.requestedVariants, [])
    }

    func testOriginalAspectPhotosThumbnailIsGeneratedOnlyByExplicitPrewarm() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID()
        let assetID = UUID()
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (
                    id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms
                ) VALUES (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    sourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, photos_local_identifier,
                    media_type, availability, record_created_at_ms, record_updated_at_ms,
                    file_name
                ) VALUES (?, ?, 'photos', 'photos-original-aspect', 'public.jpeg',
                          'available', ?, ?, 'Landscape.jpg')
                """,
                arguments: [
                    assetID.uuidString.lowercased(),
                    sourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
        }

        let localBytes = Data("local-original-aspect".utf8)
        let persistedBytes = Data("persisted-original-aspect".utf8)
        let photos = FakePhotosLibraryAccess(state: .authorized, localImageData: localBytes)
        let thumbnails = FakePhotoThumbnailCache(storedResult: persistedBytes)
        let loader = LibraryAssetImageLoader(
            database: database,
            fileImages: FakeDerivedImageCache(data: Data()),
            photosImages: photos,
            photoThumbnails: thumbnails
        )

        let uncached = try await loader.loadOriginalAspectThumbnailIfCached(assetID: assetID)
        XCTAssertNil(uncached)
        XCTAssertEqual(photos.requestedVariants, [])

        let prewarmed = try await loader.prewarmOriginalAspectThumbnail(assetID: assetID)
        XCTAssertEqual(
            prewarmed,
            persistedBytes
        )
        XCTAssertEqual(photos.requestedVariants, [.originalAspectThumbnail])
        XCTAssertEqual(thumbnails.storedOriginalAspectSourceBytes, [localBytes])

        let unavailablePhotos = FakePhotosLibraryAccess(
            state: .authorized,
            localImageError: .libraryUnavailable
        )
        let reopened = LibraryAssetImageLoader(
            database: database,
            fileImages: FakeDerivedImageCache(data: Data()),
            photosImages: unavailablePhotos,
            photoThumbnails: thumbnails
        )
        let cached = try await reopened.loadOriginalAspectThumbnailIfCached(assetID: assetID)
        XCTAssertEqual(cached, persistedBytes)
        XCTAssertEqual(unavailablePhotos.requestedVariants, [])
    }

    private static func cloudPhoto() async throws -> (CatalogDatabase, UUID, UUID) {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let assetID = UUID(uuidString: "33333333-4444-5555-6666-777777777777")!
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    sourceID.uuidString.lowercased(), DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    media_type, availability, media_created_at_ms, record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'photos', NULL, 'photos-cloud-only', 'public.jpeg', 'available', 1770000000000, ?, ?, 'Cloud.jpg')
                """,
                arguments: [
                    assetID.uuidString.lowercased(), sourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
        }

        return (database, sourceID, assetID)
    }

    @MainActor
    func testDiscoveryCloudPhotoReportsLocalCheckWithoutDownloading() async throws {
        guard ProcessInfo.processInfo.environment["IMAGEALL_TEST_HOST_ISOLATION"] == "1" else {
            throw XCTSkip("Requires isolated direct XCTest")
        }
        let (database, sourceID, assetID) = try await Self.cloudPhoto()
        let cloud = FakePhotosCloudPreview(data: Data())
        let images = LibraryAssetImageLoader(database: database, fileImages: FakeDerivedImageCache(data: Data()),
            photosImages: FakePhotosLibraryAccess(state: .authorized, localImageError: .cloudOnly), cloudPreviews: cloud)
        let session = DiscoverySession(catalog: .init(database: database), media: images,
                                       models: LibraryDiscoveryTests.isolatedModels())
        session.choose(sourceID)
        try session.start()
        defer { session.revoke() }
        for _ in 0..<100 where session.grant == nil { try await Task.sleep(for: .milliseconds(50)) }
        let grant = try XCTUnwrap(session.grant)
        let answer = try await LibraryDiscoveryTests.runAgent(grant: grant, args: ["query", "--year", "2026"])
        XCTAssertTrue(answer.contains("applePhotos"))
        XCTAssertTrue(answer.contains("localCheckRequired"))
        XCTAssertFalse(answer.contains("photos-cloud-only"))
        XCTAssertEqual(session.result.matches.map(\.id), [assetID])
        let service = FakeLibraryWorkspaceService(connectedSource: .init(id: sourceID, kind: .photos,
            displayName: "合成照片", state: .active), reconciledItems: [], initialItems: [], startsConnected: true)
        service.fixtureImages = images
        let model = LibraryWorkspaceModel(service: service, idlePrewarmInstallEventMonitor: false)
        await model.start()
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previous ?? false, forAttribute: enhanced) }
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 980, height: 760),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LibraryDiscoveryView(session: session, model: model))
        window.orderBack(nil)
        defer { window.close() }
        let ui = SyntheticWindowControls()
        try await ui.settle(750)
        try ui.capture("photos-result", window)
        try await ui.press("查看", in: window)
        let viewer = try XCTUnwrap(window.attachedSheet)
        try ui.capture("photos-cloud", viewer)
        XCTAssertTrue(ui.nodes(viewer).contains { $0.accessibilityIdentifier?() == "discovery.cloudOnly" })
        try await ui.press("返回候选", in: viewer)
        try await ui.press("选择 Cloud.jpg", in: window)
        try await ui.press("仅允许预览", in: window)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: out) }
        let message = try await LibraryDiscoveryTests.runAgent(grant: grant, args: ["preview", out.path], valid: false)
        XCTAssertTrue(message.contains("iCloud"), message)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
        XCTAssertTrue(cloud.requestedLocalIdentifiers.isEmpty)
        XCTAssertEqual(service.cloudPreviewDownloadCallCount, 0)
    }

    func testDownloadedCloudPreviewMaterializesSquareGridButDoesNotEnableOriginalAspect() async throws {
        let (database, _, assetID) = try await Self.cloudPhoto()
        let local = FakePhotosLibraryAccess(
            state: .authorized,
            localImageError: .cloudOnly
        )
        let cloud = FakePhotosCloudPreview(data: Data("cloud-source".utf8))
        let cache = FakeDownloadedPreviewCache(cachedData: Data("cached-preview".utf8))
        let thumbnails = FakePhotoThumbnailCache(
            storedResult: Data("cached-square-thumbnail".utf8)
        )
        let loader = LibraryAssetImageLoader(
            database: database,
            fileImages: FakeDerivedImageCache(data: Data()),
            photosImages: local,
            cloudPreviews: cloud,
            downloadedPreviews: cache,
            photoThumbnails: thumbnails
        )

        do {
            _ = try await loader.load(assetID: assetID, variant: .preview)
            XCTFail("Expected local-only request to report cloud-only")
        } catch {
            XCTAssertEqual(error as? PhotosLibraryError, .cloudOnly)
        }
        XCTAssertEqual(cloud.requestedLocalIdentifiers, [])

        let progress = CloudPreviewProgressProbe()
        let downloaded = try await loader.downloadCloudPreview(assetID: assetID) { value in
            progress.append(value)
        }
        XCTAssertEqual(downloaded, Data("cached-preview".utf8))
        XCTAssertEqual(progress.values, [0.25, 1.0])
        XCTAssertEqual(cloud.requestedLocalIdentifiers, ["photos-cloud-only"])
        XCTAssertEqual(cache.storedSourceBytes, [Data("cloud-source".utf8)])

        let cachedPreview = try await loader.load(assetID: assetID, variant: .preview)
        let cachedGrid = try await loader.load(assetID: assetID, variant: .grid)
        XCTAssertEqual(cachedPreview, downloaded)
        XCTAssertEqual(cachedGrid, Data("cached-square-thumbnail".utf8))
        XCTAssertEqual(thumbnails.storedSourceBytes, [downloaded])
        let originalAspect = try await loader.loadOriginalAspectThumbnailIfCached(
            assetID: assetID
        )
        XCTAssertNil(originalAspect)
        XCTAssertEqual(local.requestedVariants, [.preview])
        XCTAssertEqual(cloud.requestedLocalIdentifiers.count, 1)
    }

    func testDefaultFileImageLoadsHaveNoApplicationConcurrencyCeiling() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID()
        let assetIDs = (0 ..< 20).map { _ in UUID() }
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'folder', 'Fixture', ?, 'active', ?, ?)
                """,
                arguments: [
                    sourceID.uuidString.lowercased(), Data([1]),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
            for (index, assetID) in assetIDs.enumerated() {
                try db.execute(
                    sql: """
                    INSERT INTO asset (
                        id, source_id, locator_kind, relative_path, photos_local_identifier,
                        media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                    ) VALUES (?, ?, 'file', ?, NULL, 'public.jpeg', 'available', ?, ?, ?)
                    """,
                    arguments: [
                        assetID.uuidString.lowercased(), sourceID.uuidString.lowercased(),
                        "image-\(index).jpg", DatabaseTestSupport.timestampMs,
                        DatabaseTestSupport.timestampMs, "image-\(index).jpg",
                    ]
                )
            }
        }
        let probe = ConcurrentLoadProbe()
        let files = GateableConcurrencyProbingFakeDerivedImageCache(probe: probe)
        let loader = LibraryAssetImageLoader(
            database: database,
            fileImages: files,
            photosImages: FakePhotosLibraryAccess(state: .authorized)
        )

        let loadTask = Task {
            try await withThrowingTaskGroup(of: Data.self) { group in
                for assetID in assetIDs {
                    group.addTask {
                        try await loader.load(assetID: assetID, variant: .grid)
                    }
                }
                var results: [Data] = []
                for try await result in group {
                    results.append(result)
                }
                return results
            }
        }
        await files.waitUntilActiveCount(assetIDs.count)
        XCTAssertEqual(files.currentStartedCount, assetIDs.count)
        await files.releaseAll()
        let loaded = try await loadTask.value

        XCTAssertEqual(loaded.count, assetIDs.count)
        let peakConcurrentLoads = await probe.peakConcurrentLoads
        XCTAssertEqual(peakConcurrentLoads, assetIDs.count)
    }

    func testCancelledGridWaitersDoNotConsumeConcurrencySlots() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID()
        let assetIDs = (0 ..< 6).map { _ in UUID() }
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'folder', 'Fixture', ?, 'active', ?, ?)
                """,
                arguments: [
                    sourceID.uuidString.lowercased(), Data([1]),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
            for (index, assetID) in assetIDs.enumerated() {
                try db.execute(
                    sql: """
                    INSERT INTO asset (
                        id, source_id, locator_kind, relative_path, photos_local_identifier,
                        media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                    ) VALUES (?, ?, 'file', ?, NULL, 'public.jpeg', 'available', ?, ?, ?)
                    """,
                    arguments: [
                        assetID.uuidString.lowercased(), sourceID.uuidString.lowercased(),
                        "image-\(index).jpg", DatabaseTestSupport.timestampMs,
                        DatabaseTestSupport.timestampMs, "image-\(index).jpg",
                    ]
                )
            }
        }
        let probe = ConcurrentLoadProbe()
        let files = GateableConcurrencyProbingFakeDerivedImageCache(probe: probe)
        let loader = LibraryAssetImageLoader(
            database: database,
            fileImages: files,
            photosImages: FakePhotosLibraryAccess(state: .authorized),
            limits: LibraryAssetImageLoadLimits(
                maximumConcurrentGridLoads: 2,
                maximumConcurrentPreviewLoads: 1
            )
        )

        let blockers = Array(assetIDs.prefix(2))
        let cancelled = Array(assetIDs.dropFirst(2).prefix(2))
        let survivors = Array(assetIDs.suffix(2))

        let blockerTasks = blockers.map { assetID in
            Task {
                try await loader.load(assetID: assetID, variant: .grid)
            }
        }
        await files.waitUntilActiveCount(2)

        let cancelledTasks = cancelled.map { assetID in
            Task {
                try await loader.load(assetID: assetID, variant: .grid)
            }
        }
        // Give waiters time to park behind the two active slots.
        try await Task.sleep(nanoseconds: 50_000_000)
        for task in cancelledTasks {
            task.cancel()
        }
        for task in cancelledTasks {
            do {
                _ = try await task.value
                XCTFail("expected cancelled waiter to throw CancellationError")
            } catch is CancellationError {
                // Expected.
            } catch {
                XCTFail("unexpected error: \(error)")
            }
        }

        await files.releaseAll()
        for task in blockerTasks {
            _ = try await task.value
        }

        let survivorPayloads = try await withThrowingTaskGroup(of: Data.self) { group in
            for assetID in survivors {
                group.addTask {
                    try await loader.load(assetID: assetID, variant: .grid)
                }
            }
            var results: [Data] = []
            for try await result in group {
                results.append(result)
            }
            return results
        }

        XCTAssertEqual(survivorPayloads.count, survivors.count)
        let peakConcurrentLoads = await probe.peakConcurrentLoads
        XCTAssertLessThanOrEqual(peakConcurrentLoads, 2)
        // Two blockers + two survivors; cancelled waiters must not start work.
        XCTAssertEqual(files.currentStartedCount, 4)
    }

    func testDuplicateInFlightGridLoadsShareOneUnderlyingFetch() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID()
        let assetID = UUID()
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'folder', 'Fixture', ?, 'active', ?, ?)
                """,
                arguments: [
                    sourceID.uuidString.lowercased(), Data([1]),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'file', 'dup.jpg', NULL, 'public.jpeg', 'available', ?, ?, 'dup.jpg')
                """,
                arguments: [
                    assetID.uuidString.lowercased(), sourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
        }
        let probe = ConcurrentLoadProbe()
        let files = GateableConcurrencyProbingFakeDerivedImageCache(probe: probe)
        let loader = LibraryAssetImageLoader(
            database: database,
            fileImages: files,
            photosImages: FakePhotosLibraryAccess(state: .authorized),
            limits: LibraryAssetImageLoadLimits(
                maximumConcurrentGridLoads: 8,
                maximumConcurrentPreviewLoads: 2
            )
        )

        async let first = loader.load(assetID: assetID, variant: .grid)
        await files.waitUntilActiveCount(1)
        async let second = loader.load(assetID: assetID, variant: .grid)
        async let third = loader.load(assetID: assetID, variant: .grid)
        await Task.yield()
        await files.releaseAll()
        let payloads = try await [first, second, third]

        XCTAssertEqual(payloads.count, 3)
        XCTAssertEqual(files.currentStartedCount, 1)
        let peakConcurrentLoads = await probe.peakConcurrentLoads
        XCTAssertEqual(peakConcurrentLoads, 1)
    }

    func testDuplicateGridWaitersDoNotBlockDistinctAssetPermit() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID()
        let duplicateAssetID = UUID()
        let distinctAssetID = UUID()
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'folder', 'Fixture', ?, 'active', ?, ?)
                """,
                arguments: [
                    sourceID.uuidString.lowercased(), Data([1]),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
            for (assetID, path) in [
                (duplicateAssetID, "duplicate.jpg"),
                (distinctAssetID, "distinct.jpg"),
            ] {
                try db.execute(
                    sql: """
                    INSERT INTO asset (
                        id, source_id, locator_kind, relative_path, photos_local_identifier,
                        media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                    ) VALUES (?, ?, 'file', ?, NULL, 'public.jpeg', 'available', ?, ?, ?)
                    """,
                    arguments: [
                        assetID.uuidString.lowercased(), sourceID.uuidString.lowercased(), path,
                        DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs, path,
                    ]
                )
            }
        }
        let probe = ConcurrentLoadProbe()
        let files = GateableConcurrencyProbingFakeDerivedImageCache(probe: probe)
        let loader = LibraryAssetImageLoader(
            database: database,
            fileImages: files,
            photosImages: FakePhotosLibraryAccess(state: .authorized),
            limits: LibraryAssetImageLoadLimits(
                maximumConcurrentGridLoads: 2,
                maximumConcurrentPreviewLoads: 1
            )
        )

        let first = Task { try await loader.load(assetID: duplicateAssetID, variant: .grid) }
        await files.waitUntilActiveCount(1)
        let duplicate = Task { try await loader.load(assetID: duplicateAssetID, variant: .grid) }
        let distinct = Task { try await loader.load(assetID: distinctAssetID, variant: .grid) }
        let deadline = Date().addingTimeInterval(1)
        while files.currentStartedCount < 2, Date() < deadline {
            await Task.yield()
        }

        XCTAssertEqual(
            files.currentStartedCount,
            2,
            "a duplicate waiter must share work without consuming the distinct asset's permit"
        )
        await files.releaseAll()
        _ = try await [first.value, duplicate.value, distinct.value]
        XCTAssertEqual(files.currentStartedCount, 2)
    }

    func testCancellingOneDuplicateGridWaiterKeepsSharedFetchForRemainingWaiter() async throws {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID()
        let assetID = UUID()
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'folder', 'Fixture', ?, 'active', ?, ?)
                """,
                arguments: [
                    sourceID.uuidString.lowercased(), Data([1]),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                ) VALUES (?, ?, 'file', 'shared.jpg', NULL, 'public.jpeg', 'available', ?, ?, 'shared.jpg')
                """,
                arguments: [
                    assetID.uuidString.lowercased(), sourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                ]
            )
        }
        let probe = ConcurrentLoadProbe()
        let files = ConcurrencyProbingFakeDerivedImageCache(
            probe: probe,
            delayNanoseconds: 200_000_000
        )
        let loader = LibraryAssetImageLoader(
            database: database,
            fileImages: files,
            photosImages: FakePhotosLibraryAccess(state: .authorized),
            limits: LibraryAssetImageLoadLimits(
                maximumConcurrentGridLoads: 2,
                maximumConcurrentPreviewLoads: 1
            )
        )

        let cancelled = Task { try await loader.load(assetID: assetID, variant: .grid) }
        while await probe.peakConcurrentLoads == 0 {
            await Task.yield()
        }
        let survivor = Task { try await loader.load(assetID: assetID, variant: .grid) }
        try await Task.sleep(nanoseconds: 10_000_000)
        cancelled.cancel()

        do {
            _ = try await cancelled.value
            XCTFail("the cancelled duplicate waiter must settle independently")
        } catch is CancellationError {
            // Expected.
        }
        let survivorPayload = try await survivor.value
        let peakConcurrentLoads = await probe.peakConcurrentLoads
        XCTAssertEqual(survivorPayload, Data([1]))
        XCTAssertEqual(peakConcurrentLoads, 1)
    }

    func testCancelledInFlightGenerationCannotFinishAReplacementRequest() async throws {
        let coordinator = LibraryAssetImageInFlightCoordinator<Data>()
        let probe = RestartableInFlightProbe()
        let assetID = UUID()
        let oldPayload = Data("old".utf8)
        let newPayload = Data("new".utf8)

        let first = Task {
            try await coordinator.run(
                assetID: assetID,
                variant: .grid,
                filePersistence: nil
            ) {
                await probe.suspend()
            }
        }
        await probe.waitUntilStarted(1)
        first.cancel()
        do {
            _ = try await first.value
            XCTFail("the only cancelled waiter must settle independently")
        } catch is CancellationError {
            // Expected. The deliberately cancellation-insensitive operation is
            // still suspended so its late finish can exercise the replacement race.
        }

        let replacement = Task {
            try await coordinator.run(
                assetID: assetID,
                variant: .grid,
                filePersistence: nil
            ) {
                await probe.suspend()
            }
        }
        await probe.waitUntilStarted(2)
        await probe.release(invocation: 1, payload: oldPayload)
        try await Task.sleep(nanoseconds: 20_000_000)

        let duplicateReplacement = Task {
            try await coordinator.run(
                assetID: assetID,
                variant: .grid,
                filePersistence: nil
            ) {
                await probe.suspend()
            }
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        let startedBeforeRelease = await probe.startedCount
        await probe.releaseAll(payload: newPayload)

        let replacementPayload = try await replacement.value
        let duplicatePayload = try await duplicateReplacement.value
        XCTAssertEqual(startedBeforeRelease, 2)
        XCTAssertEqual(replacementPayload, newPayload)
        XCTAssertEqual(duplicatePayload, newPayload)
    }

    private func availabilityByName(_ database: CatalogDatabase) async throws -> [String: AssetAvailability] {
        try await database.pool.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT file_name, availability FROM asset")
            return Dictionary(uniqueKeysWithValues: rows.compactMap { row in
                guard let name: String = row["file_name"],
                      let availability = AssetAvailability(rawValue: row["availability"])
                else { return nil }
                return (name, availability)
            })
        }
    }

    private func reconcileFavoriteChange(
        initialFavorite: Bool,
        updatedFavorite: Bool,
        pendingDesiredValue: Bool?,
        recordedWriteModifiedAtMs: Int64?
    ) async throws -> Row {
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let sourceID = UUID()
        let firstJobID = UUID()
        let secondJobID = UUID()
        let oldToken = Data("favorite-token-1".utf8)
        let newToken = Data("favorite-token-2".utf8)
        let initial = PhotosAssetMetadata(
            localIdentifier: "favorite-asset",
            fileName: "Favorite.HEIC",
            mediaType: "public.heic",
            width: 1_200,
            height: 800,
            createdAtMs: DatabaseTestSupport.timestampMs,
            modifiedAtMs: DatabaseTestSupport.timestampMs,
            isFavorite: initialFavorite
        )
        let updated = PhotosAssetMetadata(
            localIdentifier: "favorite-asset",
            fileName: "Favorite.HEIC",
            mediaType: "public.heic",
            width: 1_200,
            height: 800,
            createdAtMs: DatabaseTestSupport.timestampMs,
            modifiedAtMs: DatabaseTestSupport.timestampMs + 100,
            isFavorite: updatedFavorite
        )
        let access = FakePhotosLibraryAccess(
            state: .authorized,
            batches: [[initial]],
            persistentChanges: [
                PhotosPersistentChangeBatch(
                    upsertedAssets: [updated],
                    deletedLocalIdentifiers: [],
                    changeToken: newToken
                ),
            ]
        )
        let clock = FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let connection = PhotosLibraryConnectionService(
            database: database,
            access: access,
            clock: clock,
            idGenerator: IDSequence([sourceID, firstJobID]).next
        )
        _ = try await connection.connect()
        let queue = GRDBJobQueue(
            database: database,
            clock: clock,
            retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000)
        )
        let fullHandler = PhotosReconcileHandler(
            database: database,
            queue: queue,
            access: access,
            clock: clock
        )
        let fullCoordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [fullHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let claim = ClaimNextInput(
            owner: "favorite-reconcile-test",
            leaseDurationMs: 60_000,
            allowedKinds: [PhotosReconcileJobFactory.kind]
        )
        XCTAssertEqual(try fullCoordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)

        try await database.pool.write { db in
            try db.execute(
                sql: "UPDATE source SET sync_cursor = ? WHERE id = ?",
                arguments: [oldToken, sourceID.uuidString.lowercased()]
            )
            if let pendingDesiredValue {
                try db.execute(
                    sql: """
                    UPDATE asset_favorite_state
                    SET desired_value = ?, sync_status = 'pending', intent_revision = 9,
                        requested_at_ms = ?, photos_write_modified_at_ms = ?, updated_at_ms = ?
                    WHERE asset_id = (
                        SELECT id FROM asset
                        WHERE source_id = ? AND photos_local_identifier = 'favorite-asset'
                    )
                    """,
                    arguments: [
                        pendingDesiredValue ? 1 : 0,
                        DatabaseTestSupport.timestampMs,
                        recordedWriteModifiedAtMs,
                        DatabaseTestSupport.timestampMs,
                        sourceID.uuidString.lowercased(),
                    ]
                )
            }
        }
        _ = try queue.enqueue(
            PhotosReconcileJobFactory.makeEnqueueCommand(
                jobID: secondJobID,
                sourceID: sourceID,
                notBeforeMs: clock.nowMs
            )
        )
        let incrementalHandler = PhotosReconcileHandler(
            database: database,
            queue: queue,
            access: access,
            changeHistory: access,
            clock: clock
        )
        let incrementalCoordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [incrementalHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        XCTAssertEqual(try incrementalCoordinator.claimAndExecuteOnce(claim)?.snapshot.state, .completed)

        return try database.pool.read { db in
            try XCTUnwrap(
                Row.fetchOne(
                    db,
                    sql: """
                    SELECT favorite.desired_value, favorite.photos_observed_value,
                           favorite.sync_status, favorite.intent_revision, asset.content_revision
                    FROM asset_favorite_state AS favorite
                    JOIN asset ON asset.id = favorite.asset_id
                    WHERE asset.source_id = ?
                      AND asset.photos_local_identifier = 'favorite-asset'
                    """,
                    arguments: [sourceID.uuidString.lowercased()]
                )
            )
        }
    }

    private func metadata(_ identifier: String, name: String, type: String) -> PhotosAssetMetadata {
        PhotosAssetMetadata(
            localIdentifier: identifier,
            fileName: name,
            mediaType: type,
            width: 1200,
            height: 800,
            createdAtMs: DatabaseTestSupport.timestampMs,
            modifiedAtMs: DatabaseTestSupport.timestampMs
        )
    }
}

private final class SuspendedPhotosAuthorizationAccess: PhotosLibraryAccessPort, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<PhotosAuthorizationState, Never>?

    var hasPendingRequest: Bool {
        lock.withLock { continuation != nil }
    }

    func authorizationState() -> PhotosAuthorizationState { .notDetermined }

    func requestAuthorization() async -> PhotosAuthorizationState {
        await withCheckedContinuation { continuation in
            lock.withLock { self.continuation = continuation }
        }
    }

    func resumeAuthorization(with state: PhotosAuthorizationState) {
        let pending = lock.withLock {
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume(returning: state)
    }

    func supportedStaticImageCount() throws -> Int { 0 }

    func enumerateStaticImages(
        startingAt _: Int,
        batchSize _: Int,
        onAssetEnumerated _: () throws -> Void,
        onBatch _: (PhotosAssetEnumerationBatch) throws -> Void
    ) throws {
        throw PhotosLibraryError.libraryUnavailable
    }

    func requestLocalImage(
        localIdentifier _: String,
        variant _: PhotosImageVariant
    ) async throws -> Data {
        throw PhotosLibraryError.libraryUnavailable
    }
}

private struct UnavailablePhotosLibraryAccess: PhotosLibraryAccessPort, Sendable {
    func authorizationState() -> PhotosAuthorizationState { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationState { .authorized }
    func supportedStaticImageCount() throws -> Int {
        throw PhotosLibraryError.libraryUnavailable
    }
    func enumerateStaticImages(
        startingAt _: Int,
        batchSize _: Int,
        onAssetEnumerated _: () throws -> Void,
        onBatch _: (PhotosAssetEnumerationBatch) throws -> Void
    ) throws {
        throw PhotosLibraryError.libraryUnavailable
    }
    func requestLocalImage(
        localIdentifier _: String,
        variant _: PhotosImageVariant
    ) async throws -> Data {
        throw PhotosLibraryError.libraryUnavailable
    }
}

private final class FakePhotosLibraryAccess: PhotosLibraryAccessPort, PhotosChangeHistoryPort, @unchecked Sendable {
    let state: PhotosAuthorizationState
    private let lock = NSLock()
    private var storedBatches: [[PhotosAssetMetadata]]
    private var failAfterBatches = false
    private let localImageData: Data
    private let localImageError: PhotosLibraryError?
    private var storedRequestedVariants: [PhotosImageVariant] = []
    private var storedEnumerationStartOffsets: [Int] = []
    private var storedPersistentChanges: [PhotosPersistentChangeBatch]
    private var storedRequestedChangeTokens: [Data] = []
    private let storedCurrentChangeToken: Data
    private let invalidChangeTokens: Set<Data>
    private var onEnumerationStart: (@Sendable () -> Void)?

    init(
        state: PhotosAuthorizationState,
        batches: [[PhotosAssetMetadata]] = [],
        localImageData: Data = Data(),
        localImageError: PhotosLibraryError? = nil,
        persistentChanges: [PhotosPersistentChangeBatch] = [],
        currentChangeToken: Data = Data("photos-current-token".utf8),
        invalidChangeTokens: Set<Data> = []
    ) {
        self.state = state
        storedBatches = batches
        self.localImageData = localImageData
        self.localImageError = localImageError
        storedPersistentChanges = persistentChanges
        storedCurrentChangeToken = currentChangeToken
        self.invalidChangeTokens = invalidChangeTokens
    }

    func authorizationState() -> PhotosAuthorizationState { state }
    func requestAuthorization() async -> PhotosAuthorizationState { state }

    func supportedStaticImageCount() throws -> Int {
        lock.withLock { storedBatches.reduce(0) { $0 + $1.count } }
    }

    func enumerateStaticImages(
        startingAt startOffset: Int,
        batchSize: Int,
        onAssetEnumerated: () throws -> Void,
        onBatch: (PhotosAssetEnumerationBatch) throws -> Void
    ) throws {
        switch state {
        case .authorized:
            break
        case .restricted:
            throw PhotosLibraryError.authorizationRestricted
        case .notDetermined, .denied:
            throw PhotosLibraryError.authorizationDenied
        }
        let configuration = lock.withLock {
            storedEnumerationStartOffsets.append(startOffset)
            let callback = onEnumerationStart
            onEnumerationStart = nil
            return (storedBatches, failAfterBatches, callback)
        }
        configuration.2?()
        let total = configuration.0.reduce(0) { $0 + $1.count }
        var completed = 0
        for batch in configuration.0 {
            let batchStart = completed
            completed += batch.count
            guard completed > startOffset else { continue }
            let unseenStart = max(0, startOffset - batchStart)
            for _ in batch.dropFirst(unseenStart) {
                try onAssetEnumerated()
            }
            try onBatch(
                PhotosAssetEnumerationBatch(
                    assets: Array(batch.dropFirst(unseenStart)),
                    completedCount: completed,
                    totalCount: total
                )
            )
        }
        if total <= startOffset {
            try onBatch(
                PhotosAssetEnumerationBatch(
                    assets: [],
                    completedCount: total,
                    totalCount: total
                )
            )
        }
        if configuration.1 {
            throw PhotosLibraryError.persistenceFailure
        }
    }

    func configure(batches: [[PhotosAssetMetadata]], failAfterBatches: Bool) {
        lock.withLock {
            storedBatches = batches
            self.failAfterBatches = failAfterBatches
        }
    }

    func configureOnEnumerationStart(_ callback: @escaping @Sendable () -> Void) {
        lock.withLock { onEnumerationStart = callback }
    }
    func requestLocalImage(
        localIdentifier: String,
        variant: PhotosImageVariant
    ) async throws -> Data {
        lock.withLock { storedRequestedVariants.append(variant) }
        if let localImageError { throw localImageError }
        return localImageData
    }

    func currentChangeToken() throws -> Data {
        storedCurrentChangeToken
    }

    func enumeratePersistentChanges(
        since changeToken: Data,
        onBatch: (PhotosPersistentChangeBatch) throws -> Void
    ) throws {
        let changes = lock.withLock {
            storedRequestedChangeTokens.append(changeToken)
            return storedPersistentChanges
        }
        if invalidChangeTokens.contains(changeToken) {
            throw PhotosLibraryError.changeTokenInvalid
        }
        for change in changes {
            try onBatch(change)
        }
    }

    var requestedVariants: [PhotosImageVariant] {
        lock.withLock { storedRequestedVariants }
    }

    var enumerationStartOffsets: [Int] {
        lock.withLock { storedEnumerationStartOffsets }
    }

    var requestedChangeTokens: [Data] {
        lock.withLock { storedRequestedChangeTokens }
    }
}

private final class LeaseAdvancingPhotosLibraryAccess: PhotosLibraryAccessPort, @unchecked Sendable {
    private let assetCount: Int
    private let elapsedMsPerAsset: Int64
    private let clock: MutableJobClock
    private let afterAsset: (@Sendable (Int) -> Void)?
    private let lock = NSLock()
    private var storedEnumeratedCount = 0

    init(
        assetCount: Int,
        elapsedMsPerAsset: Int64,
        clock: MutableJobClock,
        afterAsset: (@Sendable (Int) -> Void)? = nil
    ) {
        self.assetCount = assetCount
        self.elapsedMsPerAsset = elapsedMsPerAsset
        self.clock = clock
        self.afterAsset = afterAsset
    }

    var enumeratedCount: Int { lock.withLock { storedEnumeratedCount } }

    func authorizationState() -> PhotosAuthorizationState { .authorized }
    func requestAuthorization() async -> PhotosAuthorizationState { .authorized }

    func supportedStaticImageCount() throws -> Int { assetCount }

    func enumerateStaticImages(
        startingAt startOffset: Int,
        batchSize: Int,
        onAssetEnumerated: () throws -> Void,
        onBatch: (PhotosAssetEnumerationBatch) throws -> Void
    ) throws {
        guard batchSize > 0 else { throw PhotosLibraryError.libraryUnavailable }
        let start = min(max(0, startOffset), assetCount)
        guard start < assetCount else {
            try onBatch(
                PhotosAssetEnumerationBatch(
                    assets: [],
                    completedCount: assetCount,
                    totalCount: assetCount
                )
            )
            return
        }

        for batchStart in stride(from: start, to: assetCount, by: batchSize) {
            let batchEnd = min(batchStart + batchSize, assetCount)
            var assets: [PhotosAssetMetadata] = []
            assets.reserveCapacity(batchEnd - batchStart)
            for index in batchStart ..< batchEnd {
                clock.setNowMs(clock.nowMs + elapsedMsPerAsset)
                assets.append(
                    PhotosAssetMetadata(
                        localIdentifier: "slow-photos-\(index)",
                        fileName: "Slow-\(index).jpg",
                        mediaType: "public.jpeg",
                        width: 1_200,
                        height: 800,
                        createdAtMs: DatabaseTestSupport.timestampMs,
                        modifiedAtMs: DatabaseTestSupport.timestampMs
                    )
                )
                let currentCount = lock.withLock {
                    storedEnumeratedCount += 1
                    return storedEnumeratedCount
                }
                afterAsset?(currentCount)
                try onAssetEnumerated()
            }
            try onBatch(
                PhotosAssetEnumerationBatch(
                    assets: assets,
                    completedCount: batchEnd,
                    totalCount: assetCount
                )
            )
        }
    }

    func requestLocalImage(
        localIdentifier _: String,
        variant _: PhotosImageVariant
    ) async throws -> Data {
        throw PhotosLibraryError.libraryUnavailable
    }
}

private final class FakePhotosCloudPreview: PhotosCloudPreviewPort, @unchecked Sendable {
    private let lock = NSLock()
    private let data: Data
    private var identifiers: [String] = []

    init(data: Data) {
        self.data = data
    }

    func requestCloudPreview(
        localIdentifier: String,
        grant _: PhotosCloudDownloadGrant,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data {
        lock.withLock { identifiers.append(localIdentifier) }
        onProgress(0.25)
        onProgress(1.0)
        return data
    }

    var requestedLocalIdentifiers: [String] {
        lock.withLock { identifiers }
    }
}

private final class FakeDownloadedPreviewCache: DownloadedPreviewCachePort, @unchecked Sendable {
    private let lock = NSLock()
    private let cachedData: Data
    private var storedData: Data?
    private var sourceBytes: [Data] = []

    init(cachedData: Data) {
        self.cachedData = cachedData
    }

    func loadDownloadedPreview(assetID _: UUID) throws -> Data? {
        lock.withLock { storedData }
    }

    func storeDownloadedPreview(assetID _: UUID, sourceBytes: Data) async throws -> Data {
        lock.withLock {
            self.sourceBytes.append(sourceBytes)
            storedData = cachedData
        }
        return cachedData
    }

    var storedSourceBytes: [Data] {
        lock.withLock { sourceBytes }
    }
}

private final class FakePhotoThumbnailCache: PhotoThumbnailCachePort, @unchecked Sendable {
    private let lock = NSLock()
    private let storedResult: Data
    private var cachedData: Data?
    private var originalAspectCachedData: Data?
    private var storedSourceBytesValue: [Data] = []
    private var storedOriginalAspectSourceBytesValue: [Data] = []

    init(storedResult: Data) {
        self.storedResult = storedResult
    }

    func loadPhotoThumbnail(assetID _: UUID) throws -> Data? {
        lock.withLock { cachedData }
    }

    func storePhotoThumbnail(assetID _: UUID, sourceBytes: Data) async throws -> Data {
        lock.withLock {
            storedSourceBytesValue.append(sourceBytes)
            cachedData = storedResult
        }
        return storedResult
    }

    func loadPhotoOriginalAspectThumbnail(assetID _: UUID) throws -> Data? {
        lock.withLock { originalAspectCachedData }
    }

    func storePhotoOriginalAspectThumbnail(
        assetID _: UUID,
        sourceBytes: Data
    ) async throws -> Data {
        lock.withLock {
            storedOriginalAspectSourceBytesValue.append(sourceBytes)
            originalAspectCachedData = storedResult
        }
        return storedResult
    }

    var storedSourceBytes: [Data] {
        lock.withLock { storedSourceBytesValue }
    }

    var storedOriginalAspectSourceBytes: [Data] {
        lock.withLock { storedOriginalAspectSourceBytesValue }
    }
}

private final class CloudPreviewProgressProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValues: [Double] = []

    func append(_ value: Double) {
        lock.withLock { storedValues.append(value) }
    }

    var values: [Double] {
        lock.withLock { storedValues }
    }
}

private final class FakePhotosChangeObserver: PhotosChangeObserverPort, @unchecked Sendable {
    private let lock = NSLock()
    private var onChange: (@Sendable () -> Void)?
    private var storedStartCount = 0

    func startObservingChanges(_ onChange: @escaping @Sendable () -> Void) {
        lock.withLock {
            storedStartCount += 1
            self.onChange = onChange
        }
    }

    func stopObservingChanges() {
        lock.withLock { onChange = nil }
    }

    func emitChange() {
        let callback = lock.withLock { onChange }
        callback?()
    }

    var startCount: Int {
        lock.withLock { storedStartCount }
    }
}

private final class FakePhotosAvailabilityObserver: PhotosLibraryAvailabilityObserverPort,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var onUnavailable: (@Sendable (PhotosLibraryUnavailabilityReason) -> Void)?
    private var storedStartCount = 0
    private let currentReason: PhotosLibraryUnavailabilityReason?

    init(currentReason: PhotosLibraryUnavailabilityReason? = nil) {
        self.currentReason = currentReason
    }

    func currentUnavailabilityReason() -> PhotosLibraryUnavailabilityReason? {
        currentReason
    }

    func startObservingAvailability(
        _ onUnavailable: @escaping @Sendable (PhotosLibraryUnavailabilityReason) -> Void
    ) {
        lock.withLock {
            storedStartCount += 1
            self.onUnavailable = onUnavailable
        }
    }

    func stopObservingAvailability() {
        lock.withLock { onUnavailable = nil }
    }

    func emit(_ reason: PhotosLibraryUnavailabilityReason) {
        let callback = lock.withLock { onUnavailable }
        callback?(reason)
    }

    var startCount: Int {
        lock.withLock { storedStartCount }
    }
}

private final class PhotosObserverNotificationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCount = 0

    var count: Int {
        lock.withLock { storedCount }
    }

    func record() {
        lock.withLock { storedCount += 1 }
    }
}

private final class FakeDerivedImageCache: DerivedImageCachePort, @unchecked Sendable {
    private let lock = NSLock()
    private let data: Data
    private var variants: [DerivedImageVariant] = []
    private var cachedOriginalAspectAssetIDs: Set<UUID> = []

    init(data: Data) {
        self.data = data
    }

    func loadOrGenerate(_ request: DerivedImageRequest) async throws -> DerivedImagePayload {
        lock.withLock {
            variants.append(request.variant)
            if request.variant == .gridOriginal {
                cachedOriginalAspectAssetIDs.insert(request.assetID)
            }
        }
        return DerivedImagePayload(
            entryID: UUID(),
            assetID: request.assetID,
            contentRevision: 1,
            representationVersion: DerivedImageRepresentationVersion.production,
            variant: request.variant,
            storageFormat: .jpeg,
            pixelWidth: 1,
            pixelHeight: 1,
            encodedBytes: data,
            origin: .cacheHit
        )
    }

    func loadCached(_ request: DerivedImageRequest) async throws -> DerivedImagePayload? {
        let isCached = lock.withLock {
            request.variant == .gridOriginal
                && cachedOriginalAspectAssetIDs.contains(request.assetID)
        }
        guard isCached else { return nil }
        return DerivedImagePayload(
            entryID: UUID(),
            assetID: request.assetID,
            contentRevision: 1,
            representationVersion: DerivedImageRepresentationVersion.production,
            variant: request.variant,
            storageFormat: .jpeg,
            pixelWidth: 2,
            pixelHeight: 1,
            encodedBytes: data,
            origin: .cacheHit
        )
    }

    func performMaintenance() async throws -> DerivedImageMaintenanceResult {
        DerivedImageMaintenanceResult(
            removedEntries: 0,
            removedObjects: 0,
            removedBytes: 0,
            unsafeObjects: 0
        )
    }

    func cacheUsage() throws -> DerivedImageCacheUsage { .zero }

    func clearCache() async throws -> DerivedImageCacheClearResult {
        DerivedImageCacheClearResult(
            removedEntries: 0,
            registeredBytesInvalidated: 0,
            removedObjects: 0,
            removedBytes: 0,
            partialReclaim: false
        )
    }

    var requestedVariants: [DerivedImageVariant] {
        lock.withLock { variants }
    }
}

private struct ConcurrencyProbingFakeDerivedImageCache: DerivedImageCachePort, Sendable {
    let probe: ConcurrentLoadProbe
    var delayNanoseconds: UInt64 = 30_000_000

    func loadOrGenerate(_ request: DerivedImageRequest) async throws -> DerivedImagePayload {
        await probe.begin()
        do {
            try await Task.sleep(nanoseconds: delayNanoseconds)
            await probe.end()
            return DerivedImagePayload(
                entryID: UUID(),
                assetID: request.assetID,
                contentRevision: 1,
                representationVersion: DerivedImageRepresentationVersion.production,
                variant: request.variant,
                storageFormat: .jpeg,
                pixelWidth: 1,
                pixelHeight: 1,
                encodedBytes: Data([1]),
                origin: .cacheHit
            )
        } catch {
            await probe.end()
            throw error
        }
    }

    func performMaintenance() async throws -> DerivedImageMaintenanceResult {
        DerivedImageMaintenanceResult(
            removedEntries: 0,
            removedObjects: 0,
            removedBytes: 0,
            unsafeObjects: 0
        )
    }

    func cacheUsage() throws -> DerivedImageCacheUsage { .zero }

    func clearCache() async throws -> DerivedImageCacheClearResult {
        DerivedImageCacheClearResult(
            removedEntries: 0,
            registeredBytesInvalidated: 0,
            removedObjects: 0,
            removedBytes: 0,
            partialReclaim: false
        )
    }
}

private final class GateableConcurrencyProbingFakeDerivedImageCache: DerivedImageCachePort, @unchecked Sendable {
    let probe: ConcurrentLoadProbe
    private let lock = NSLock()
    private var hold = true
    private var activeCount = 0
    private(set) var startedCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(probe: ConcurrentLoadProbe) {
        self.probe = probe
    }

    func waitUntilActiveCount(_ count: Int) async {
        while true {
            let ready = lock.withLock { activeCount >= count }
            if ready { return }
            await Task.yield()
        }
    }

    func releaseAll() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            hold = false
            let pending = waiters
            waiters.removeAll()
            return pending
        }
        for waiter in pending {
            waiter.resume()
        }
    }

    var currentStartedCount: Int {
        lock.withLock { startedCount }
    }

    func loadOrGenerate(_ request: DerivedImageRequest) async throws -> DerivedImagePayload {
        let shouldHold = lock.withLock { () -> Bool in
            startedCount += 1
            activeCount += 1
            return hold
        }
        await probe.begin()
        if shouldHold {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    if hold {
                        waiters.append(continuation)
                    } else {
                        continuation.resume()
                    }
                }
            }
        }
        lock.withLock { activeCount -= 1 }
        await probe.end()
        return DerivedImagePayload(
            entryID: UUID(),
            assetID: request.assetID,
            contentRevision: 1,
            representationVersion: DerivedImageRepresentationVersion.production,
            variant: request.variant,
            storageFormat: .jpeg,
            pixelWidth: 1,
            pixelHeight: 1,
            encodedBytes: Data([1]),
            origin: .cacheHit
        )
    }

    func performMaintenance() async throws -> DerivedImageMaintenanceResult {
        DerivedImageMaintenanceResult(
            removedEntries: 0,
            removedObjects: 0,
            removedBytes: 0,
            unsafeObjects: 0
        )
    }

    func cacheUsage() throws -> DerivedImageCacheUsage { .zero }

    func clearCache() async throws -> DerivedImageCacheClearResult {
        DerivedImageCacheClearResult(
            removedEntries: 0,
            registeredBytesInvalidated: 0,
            removedObjects: 0,
            removedBytes: 0,
            partialReclaim: false
        )
    }
}

private actor RestartableInFlightProbe {
    private(set) var startedCount = 0
    private var continuations: [Int: CheckedContinuation<Data, Never>] = [:]

    func suspend() async -> Data {
        startedCount += 1
        let invocation = startedCount
        return await withCheckedContinuation { continuation in
            continuations[invocation] = continuation
        }
    }

    func waitUntilStarted(_ expectedCount: Int) async {
        while startedCount < expectedCount {
            await Task.yield()
        }
    }

    func release(invocation: Int, payload: Data) {
        continuations.removeValue(forKey: invocation)?.resume(returning: payload)
    }

    func releaseAll(payload: Data) {
        let pending = Array(continuations.values)
        continuations.removeAll()
        for continuation in pending {
            continuation.resume(returning: payload)
        }
    }
}

private actor ConcurrentLoadProbe {
    private var activeLoads = 0
    private(set) var peakConcurrentLoads = 0

    func begin() {
        activeLoads += 1
        peakConcurrentLoads = max(peakConcurrentLoads, activeLoads)
    }

    func end() {
        activeLoads -= 1
    }
}

private final class IDSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [UUID]

    init(_ ids: [UUID]) {
        self.ids = ids
    }

    func next() -> UUID {
        lock.withLock { ids.removeFirst() }
    }
}
