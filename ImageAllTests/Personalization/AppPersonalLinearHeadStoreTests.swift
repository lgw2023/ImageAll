import CryptoKit
import GRDB
import XCTest
@testable import ImageAll

final class AppPersonalLinearHeadStoreTests: XCTestCase {
    func testPhotoAndVideoStoresKeepIndependentPublishedPointers() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: applicationSupportDirectory) }
        let encoderIdentity = makeEncoderIdentity()
        let snapshot = makeSnapshot(encoderIdentity: encoderIdentity)
        let artifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: snapshot,
            encoderIdentity: encoderIdentity
        )
        let identity = try AppPersonalLinearHeadModel(artifact: artifact).identity
        let photoStore = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: snapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity,
            mediaKind: .image
        )
        let videoStore = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: snapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity,
            mediaKind: .video
        )

        let photoCapability = try await photoStore.publish(artifact)
        let videoCapability = try await videoStore.publish(artifact)
        XCTAssertEqual(photoCapability, .ready(identity))
        XCTAssertEqual(videoCapability, .ready(identity))
        _ = await videoStore.start(publishedArtifacts: [:])

        let restartedPhotoStore = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: snapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity,
            mediaKind: .image
        )
        let restartedVideoStore = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: snapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity,
            mediaKind: .video
        )
        let restartedPhotoCapability = await restartedPhotoStore.start()
        let restartedVideoCapability = await restartedVideoStore.start()
        XCTAssertEqual(restartedPhotoCapability, .ready(identity))
        XCTAssertEqual(
            restartedVideoCapability,
            .unavailable(.artifactMissing)
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: applicationSupportDirectory
                    .appendingPathComponent("PersonalModels/LinearHead/v1")
                    .path
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: applicationSupportDirectory
                    .appendingPathComponent("PersonalModels/LinearHead-Video/v1")
                    .path
            )
        )
    }

    func testValidCandidateBecomesReadyAndRestartsFromTheActiveArtifact() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: applicationSupportDirectory) }
        let encoderIdentity = makeEncoderIdentity()
        let snapshot = makeSnapshot(encoderIdentity: encoderIdentity)
        let artifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: snapshot,
            encoderIdentity: encoderIdentity
        )
        let identity = try AppPersonalLinearHeadModel(artifact: artifact).identity
        let store = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: snapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )

        let initialCapability = await store.start()
        let publishedCapability = try await store.publish(artifact)
        XCTAssertEqual(initialCapability, .unavailable(.artifactMissing))
        XCTAssertEqual(publishedCapability, .ready(identity))

        let restarted = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: snapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )
        let restartedCapability = await restarted.start()
        XCTAssertEqual(restartedCapability, .ready(identity))
    }

    func testDatabasePublishedArtifactReconcilesActivePointerAfterStaging() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: applicationSupportDirectory) }
        let encoderIdentity = makeEncoderIdentity()
        let firstSnapshot = makeSnapshot(encoderIdentity: encoderIdentity)
        let secondSnapshot = makeSnapshot(
            encoderIdentity: encoderIdentity,
            decisionSnapshotRevision: String(repeating: "c", count: 64)
        )
        let firstArtifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: firstSnapshot,
            encoderIdentity: encoderIdentity
        )
        let secondArtifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: secondSnapshot,
            encoderIdentity: encoderIdentity
        )
        let firstIdentity = try AppPersonalLinearHeadModel(artifact: firstArtifact).identity
        let secondIdentity = try AppPersonalLinearHeadModel(artifact: secondArtifact).identity
        let store = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: firstSnapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )
        _ = try await store.publish(firstArtifact)

        let staged = try await store.stage(secondArtifact)

        let stagedCapability = await store.capability()
        XCTAssertEqual(stagedCapability, .ready(firstIdentity))
        XCTAssertEqual(staged.identity, secondIdentity)
        let reconciledCapability = await store.start(
            publishedArtifactSHA256: staged.artifactSHA256
        )
        XCTAssertEqual(reconciledCapability, .ready(secondIdentity))
        let restarted = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: firstSnapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )
        let restartedCapability = await restarted.start()
        XCTAssertEqual(restartedCapability, .ready(secondIdentity))
    }

    func testLibrarySuggestionsReadPublishedArtifactWithoutChangingActivePointers() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try CatalogDatabase.open(at: root.appendingPathComponent("catalog.sqlite"))
        let scope = try database.catalogScopeID()
        let artifactDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ImageAll/Resources/Models/DINOv2Small")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let activation = AppModelActivationCoordinator(
            preferenceStore: UserDefaultsModelEnablementPreferenceStore(defaults: defaults),
            serviceFactory: {
                AppCoreMLEmbeddingService(isEnabled: true, artifactDirectory: artifactDirectory)
            }
        )
        guard case let .ready(identity) = await activation.setEnabled(true) else {
            return XCTFail("Expected the fixed Core ML artifact")
        }
        let store = AppPersonalLinearHeadStore(
            applicationSupportDirectory: root,
            expectedCatalogScopeID: scope,
            expectedEncoderIdentity: identity
        )
        let now = DatabaseTestSupport.timestampMs
        let tags = GRDBTagCatalogRepository(database: database)
        let target = try tags.createTag(rawName: "Target", timestampMs: now).id
        let sibling = try tags.createTag(rawName: "Sibling", timestampMs: now).id
        for tagID in [target, sibling] {
            let artifact = try AppPersonalLinearHeadTrainer.train(
                snapshot: makeSnapshot(encoderIdentity: identity, catalogScopeID: scope, tagID: tagID),
                encoderIdentity: identity
            )
            _ = try await store.publish(artifact)
        }
        let stagedArtifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: makeSnapshot(
                encoderIdentity: identity,
                decisionSnapshotRevision: String(repeating: "c", count: 64),
                catalogScopeID: scope,
                tagID: target
            ),
            encoderIdentity: identity
        )
        let staged = try await store.stage(stagedArtifact)
        let capability = AppPersonalSuggestionCapabilityMapper.capability(from: staged.identity, family: .centroid)
        let runID = UUID()
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO training_run (id, method, state, created_at_ms, finished_at_ms,
                    catalog_scope_id, artifact_sha256)
                VALUES (?, 'personalCentroid', 'succeeded', ?, ?, ?, ?)
                """,
                arguments: [runID.uuidString.lowercased(), now, now, scope, staged.artifactSHA256]
            )
        }
        try GRDBPersonalizationReviewRepository(database: database).activatePersonalSuggestionBundle(
            capability,
            activatedAtMs: now,
            publishedRunID: runID
        )
        let storeRoot = root.appendingPathComponent("PersonalModels/LinearHead/v1")
        let pointerURLs = [target, sibling].map {
            storeRoot.appendingPathComponent("tags/\($0.uuidString.lowercased())/active.json")
        }
        let before = try pointerURLs.map { try Data(contentsOf: $0) }
        let runtime = AppPersonalTagLibrarySuggestionRuntime(
            expectedCatalogScopeID: scope,
            activationCoordinator: activation,
            applicationSupportDirectory: root,
            database: database
        )
        let candidate = PersonalSuggestionCandidate(assetID: UUID(), contentRevision: 1)
        let value = AppCoreMLEmbedding(identity: identity, values: embedding(first: 2))
        let batch = try await runtime.suggest(
            tagID: target, candidates: [candidate], maximumPendingCount: 1, minimumScore: 0,
            embedding: { _ in value }, progress: nil
        )
        XCTAssertEqual(batch.capability, capability)
        XCTAssertEqual(batch.hits.map(\.candidate), [candidate])
        XCTAssertEqual(try pointerURLs.map { try Data(contentsOf: $0) }, before)

        let object = storeRoot.appendingPathComponent("objects/\(staged.artifactSHA256).personal-head")
        try Data("corrupt".utf8).write(to: object)
        do {
            _ = try await runtime.capability(mediaKind: .image, tagID: target)
            XCTFail("Expected the published object to be revalidated")
        } catch {
            XCTAssertEqual(error as? AppPersonalTagLibrarySuggestionError, .personalUnavailable)
        }
        XCTAssertEqual(try pointerURLs.map { try Data(contentsOf: $0) }, before)
    }

    func testPublicationFailureKeepsThePreviousActiveCapability() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: applicationSupportDirectory) }
        let encoderIdentity = makeEncoderIdentity()
        let firstSnapshot = makeSnapshot(encoderIdentity: encoderIdentity)
        let secondSnapshot = makeSnapshot(
            encoderIdentity: encoderIdentity,
            decisionSnapshotRevision: String(repeating: "c", count: 64)
        )
        let firstArtifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: firstSnapshot,
            encoderIdentity: encoderIdentity
        )
        let secondArtifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: secondSnapshot,
            encoderIdentity: encoderIdentity
        )
        let firstIdentity = try AppPersonalLinearHeadModel(artifact: firstArtifact).identity
        let store = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: firstSnapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )
        _ = try await store.publish(firstArtifact)
        let storeRoot = applicationSupportDirectory.appendingPathComponent(
            "PersonalModels/LinearHead/v1",
            isDirectory: true
        )
        let tagDirectory = storeRoot
            .appendingPathComponent("tags", isDirectory: true)
            .appendingPathComponent(
                firstIdentity.personalTagIDs[0].uuidString.lowercased(),
                isDirectory: true
            )
        let readOnlyPaths = [
            storeRoot,
            storeRoot.appendingPathComponent("objects", isDirectory: true),
            storeRoot.appendingPathComponent("tags", isDirectory: true),
            tagDirectory,
        ]
        for path in readOnlyPaths {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o500],
                ofItemAtPath: path.path
            )
        }
        defer {
            for path in readOnlyPaths {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o700],
                    ofItemAtPath: path.path
                )
            }
        }

        do {
            _ = try await store.publish(secondArtifact)
            XCTFail("expected publication to fail")
        } catch {
            XCTAssertEqual(error as? AppPersonalLinearHeadStoreError, .persistenceFailed)
        }
        let capability = await store.capability()
        XCTAssertEqual(capability, .ready(firstIdentity))
    }

    func testCorruptPointerForOneTagDoesNotDisableHealthySiblingTag() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: applicationSupportDirectory) }
        let encoderIdentity = makeEncoderIdentity()
        let healthyTagID = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
        let brokenTagID = UUID(uuidString: "10000000-0000-0000-0000-000000000099")!
        let healthySnapshot = makeSnapshot(
            encoderIdentity: encoderIdentity,
            tagID: healthyTagID
        )
        let healthyArtifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: healthySnapshot,
            encoderIdentity: encoderIdentity
        )
        let healthyIdentity = try AppPersonalLinearHeadModel(artifact: healthyArtifact).identity
        let store = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: healthySnapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )
        _ = try await store.publish(healthyArtifact)

        let brokenPointerDirectory = applicationSupportDirectory.appendingPathComponent(
            "PersonalModels/LinearHead/v1/tags/\(brokenTagID.uuidString.lowercased())",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: brokenPointerDirectory,
            withIntermediateDirectories: true
        )
        try Data("{}".utf8).write(
            to: brokenPointerDirectory.appendingPathComponent("active.json"),
            options: .atomic
        )

        let restarted = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: healthySnapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )
        let capability = await restarted.start()
        XCTAssertEqual(capability, .ready(healthyIdentity))
        let identities = await restarted.identities()
        XCTAssertEqual(identities.map(\.personalTagIDs), [[healthyTagID]])
        let suggestions = try await restarted.suggestions(
            for: AppCoreMLEmbedding(identity: encoderIdentity, values: embedding(first: 3)),
            maximumCount: 1
        )
        XCTAssertEqual(suggestions.map(\.tagID), [healthyTagID])
    }

    func testCorruptActivePointerDegradesAndCannotInfer() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: applicationSupportDirectory) }
        let encoderIdentity = makeEncoderIdentity()
        let snapshot = makeSnapshot(encoderIdentity: encoderIdentity)
        let artifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: snapshot,
            encoderIdentity: encoderIdentity
        )
        let store = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: snapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )
        _ = try await store.publish(artifact)
        let tagID = try AppPersonalLinearHeadModel(artifact: artifact).identity.personalTagIDs[0]
        let activePointer = applicationSupportDirectory.appendingPathComponent(
            "PersonalModels/LinearHead/v1/tags/\(tagID.uuidString.lowercased())/active.json"
        )
        try Data("{}".utf8).write(to: activePointer, options: .atomic)

        let restarted = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: snapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )
        let capability = await restarted.start()
        XCTAssertEqual(capability, .unavailable(.artifactInvalid))
        do {
            _ = try await restarted.suggestions(
                for: AppCoreMLEmbedding(
                    identity: encoderIdentity,
                    values: embedding(first: 3)
                ),
                maximumCount: 1
            )
            XCTFail("expected inference to remain unavailable")
        } catch {
            XCTAssertEqual(error as? AppPersonalLinearHeadStoreError, .unavailable)
        }
    }

    func testUnsafeCandidateObjectDoesNotReplaceThePreviousActiveArtifact() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: applicationSupportDirectory) }
        let encoderIdentity = makeEncoderIdentity()
        let firstSnapshot = makeSnapshot(encoderIdentity: encoderIdentity)
        let secondSnapshot = makeSnapshot(
            encoderIdentity: encoderIdentity,
            decisionSnapshotRevision: String(repeating: "c", count: 64)
        )
        let firstArtifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: firstSnapshot,
            encoderIdentity: encoderIdentity
        )
        let secondArtifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: secondSnapshot,
            encoderIdentity: encoderIdentity
        )
        let firstIdentity = try AppPersonalLinearHeadModel(artifact: firstArtifact).identity
        let store = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: firstSnapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )
        _ = try await store.publish(firstArtifact)
        let sentinel = applicationSupportDirectory.appendingPathComponent("sentinel.txt")
        let sentinelBytes = Data("unchanged".utf8)
        try sentinelBytes.write(to: sentinel)
        let artifactSHA256 = SHA256.hash(data: secondArtifact.encodedData)
            .map { String(format: "%02x", $0) }
            .joined()
        let candidateObject = applicationSupportDirectory.appendingPathComponent(
            "PersonalModels/LinearHead/v1/objects/\(artifactSHA256).personal-head"
        )
        try FileManager.default.createSymbolicLink(
            at: candidateObject,
            withDestinationURL: sentinel
        )

        do {
            _ = try await store.publish(secondArtifact)
            XCTFail("expected unsafe candidate object to be rejected")
        } catch {
            XCTAssertEqual(error as? AppPersonalLinearHeadStoreError, .persistenceFailed)
        }
        let capability = await store.capability()
        XCTAssertEqual(capability, .ready(firstIdentity))
        XCTAssertEqual(try Data(contentsOf: sentinel), sentinelBytes)
        XCTAssertTrue(DerivedImageSecureIO.isSymlink(at: candidateObject))
    }

    func testCatalogAndEncoderIdentityMismatchesPreserveTheActiveCapability() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: applicationSupportDirectory) }
        let encoderIdentity = makeEncoderIdentity()
        let matchingSnapshot = makeSnapshot(encoderIdentity: encoderIdentity)
        let matchingArtifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: matchingSnapshot,
            encoderIdentity: encoderIdentity
        )
        let matchingIdentity = try AppPersonalLinearHeadModel(
            artifact: matchingArtifact
        ).identity
        let store = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: matchingSnapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )
        _ = try await store.publish(matchingArtifact)

        let otherCatalogSnapshot = makeSnapshot(
            encoderIdentity: encoderIdentity,
            catalogScopeID: "70000000-0000-0000-0000-000000000007"
        )
        let otherCatalogArtifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: otherCatalogSnapshot,
            encoderIdentity: encoderIdentity
        )
        do {
            _ = try await store.publish(otherCatalogArtifact)
            XCTFail("expected catalog mismatch")
        } catch {
            XCTAssertEqual(error as? AppPersonalLinearHeadStoreError, .identityMismatch)
        }

        let otherEncoder = AppCoreMLModelIdentity(
            provider: encoderIdentity.provider,
            modelID: encoderIdentity.modelID,
            modelRevision: encoderIdentity.modelRevision,
            preprocessingRevision: encoderIdentity.preprocessingRevision,
            embeddingSemantics: encoderIdentity.embeddingSemantics,
            postprocessingRevision: encoderIdentity.postprocessingRevision,
            elementType: encoderIdentity.elementType,
            elementCount: encoderIdentity.elementCount,
            sourceModelSHA256: encoderIdentity.sourceModelSHA256,
            artifactSHA256: String(repeating: "9", count: 64),
            manifestSHA256: encoderIdentity.manifestSHA256,
            licenseID: encoderIdentity.licenseID,
            licenseSHA256: encoderIdentity.licenseSHA256
        )
        let otherEncoderSnapshot = makeSnapshot(encoderIdentity: otherEncoder)
        let otherEncoderArtifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: otherEncoderSnapshot,
            encoderIdentity: otherEncoder
        )
        do {
            _ = try await store.publish(otherEncoderArtifact)
            XCTFail("expected encoder mismatch")
        } catch {
            XCTAssertEqual(error as? AppPersonalLinearHeadStoreError, .identityMismatch)
        }
        let retainedCapability = await store.capability()
        XCTAssertEqual(retainedCapability, .ready(matchingIdentity))

        let mismatchedRestart = AppPersonalLinearHeadStore(
            applicationSupportDirectory: applicationSupportDirectory,
            expectedCatalogScopeID: matchingSnapshot.catalogScopeID,
            expectedEncoderIdentity: otherEncoder
        )
        let restartCapability = await mismatchedRestart.start()
        XCTAssertEqual(restartCapability, .unavailable(.identityMismatch))
    }

    func testSymlinkedStoreParentCannotExposeAnExternalActiveArtifact() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        let externalSupport = temporaryRoot.appendingPathComponent(
            "external",
            isDirectory: true
        )
        let attackedSupport = temporaryRoot.appendingPathComponent(
            "attacked",
            isDirectory: true
        )
        let encoderIdentity = makeEncoderIdentity()
        let snapshot = makeSnapshot(encoderIdentity: encoderIdentity)
        let artifact = try AppPersonalLinearHeadTrainer.train(
            snapshot: snapshot,
            encoderIdentity: encoderIdentity
        )
        let externalStore = AppPersonalLinearHeadStore(
            applicationSupportDirectory: externalSupport,
            expectedCatalogScopeID: snapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )
        _ = try await externalStore.publish(artifact)
        try FileManager.default.createDirectory(
            at: attackedSupport,
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: attackedSupport.appendingPathComponent("PersonalModels"),
            withDestinationURL: externalSupport.appendingPathComponent("PersonalModels")
        )

        let attackedStore = AppPersonalLinearHeadStore(
            applicationSupportDirectory: attackedSupport,
            expectedCatalogScopeID: snapshot.catalogScopeID,
            expectedEncoderIdentity: encoderIdentity
        )
        let capability = await attackedStore.start()
        XCTAssertEqual(capability, .unavailable(.artifactInvalid))
    }

    private func makeEncoderIdentity() -> AppCoreMLModelIdentity {
        AppCoreMLModelIdentity(
            provider: "facebook",
            modelID: "dinov2-small",
            modelRevision: "pinned-revision",
            preprocessingRevision: "resize256-center224-imagenet-v1",
            embeddingSemantics: "dinov2-cls-token",
            postprocessingRevision: "raw-float32-v1",
            elementType: "float32",
            elementCount: 384,
            sourceModelSHA256: String(repeating: "1", count: 64),
            artifactSHA256: String(repeating: "2", count: 64),
            manifestSHA256: String(repeating: "3", count: 64),
            licenseID: "Apache-2.0",
            licenseSHA256: String(repeating: "4", count: 64)
        )
    }

    private func makeSnapshot(
        encoderIdentity: AppCoreMLModelIdentity,
        decisionSnapshotRevision: String = String(repeating: "a", count: 64),
        catalogScopeID: String = "60000000-0000-0000-0000-000000000006",
        tagID: UUID = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
    ) -> PersonalModelRebuildSnapshot {
        let assetIDs = [
            UUID(uuidString: "20000000-0000-0000-0000-000000000002")!,
            UUID(uuidString: "30000000-0000-0000-0000-000000000003")!,
            UUID(uuidString: "40000000-0000-0000-0000-000000000004")!,
            UUID(uuidString: "50000000-0000-0000-0000-000000000005")!,
        ]
        let values = [
            embedding(first: 2),
            embedding(first: 1),
            embedding(first: -1),
            embedding(first: -2),
        ]
        return PersonalModelRebuildSnapshot(
            catalogScopeID: catalogScopeID,
            decisionSnapshotRevision: decisionSnapshotRevision,
            encoder: PersonalTrainingEncoderIdentity(
                provider: encoderIdentity.provider,
                modelID: encoderIdentity.modelID,
                modelRevision: encoderIdentity.modelRevision,
                preprocessingRevision: encoderIdentity.preprocessingRevision,
                elementCount: encoderIdentity.elementCount
            ),
            personalTagIDs: [tagID],
            labelVocabularyRevision: String(repeating: "b", count: 64),
            embeddings: zip(assetIDs, values).map { assetID, values in
                PersonalTrainingEmbeddingRow(
                    assetID: assetID,
                    contentRevision: 1,
                    values: values
                )
            },
            decisions: assetIDs.enumerated().map { index, assetID in
                PersonalTrainingDecision(
                    assetID: assetID,
                    contentRevision: 1,
                    tagID: tagID,
                    state: index < 2 ? .manualAccepted : .manualRejected
                )
            }
        )
    }

    private func embedding(first: Float) -> [Float] {
        [first] + [Float](repeating: 0, count: 383)
    }
}
