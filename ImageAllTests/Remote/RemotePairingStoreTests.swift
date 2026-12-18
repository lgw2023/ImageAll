import Foundation
import ImageAllRemoteProtocol
import XCTest
@testable import ImageAll

final class RemotePairingStoreTests: XCTestCase {
    private func tempStorageURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("RemotePairingStoreTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("pairing.json")
    }

    private func makeContext(
        hostID: UUID = UUID(),
        publicBaseURL: String? = nil
    ) -> RemotePairingStore.HostContext {
        RemotePairingStore.HostContext(
            hostID: hostID,
            hostDisplayName: "Test Host",
            listenPort: 8787,
            usesTLS: true,
            certificateFingerprintSHA256: "fingerprint",
            publicBaseURL: publicBaseURL
        )
    }

    func testAccessAccountWhitelistAuthenticatesOnlyPersistedCorrectCredentials() async throws {
        let storageURL = tempStorageURL()
            .deletingLastPathComponent()
            .appendingPathComponent("access-accounts.json")
        let firstStore = RemoteAccessAccountStore(
            storageURL: storageURL,
            passwordHashIterations: 100
        )

        let account = try await firstStore.upsert(
            username: "photo-owner",
            password: "correct horse battery staple"
        )

        XCTAssertEqual(account.username, "photo-owner")
        let accountNames = await firstStore.listAccounts().map(\.username)
        let correctCredentials = await firstStore.authenticate(
            username: "photo-owner",
            password: "correct horse battery staple"
        )
        let wrongPassword = await firstStore.authenticate(
            username: "photo-owner",
            password: "wrong-password"
        )
        let unknownAccount = await firstStore.authenticate(
            username: "not-whitelisted",
            password: "correct horse battery staple"
        )
        XCTAssertEqual(accountNames, ["photo-owner"])
        XCTAssertTrue(correctCredentials)
        XCTAssertFalse(wrongPassword)
        XCTAssertFalse(unknownAccount)

        let restartedStore = RemoteAccessAccountStore(
            storageURL: storageURL,
            passwordHashIterations: 100
        )
        let persistedCredentials = await restartedStore.authenticate(
            username: "photo-owner",
            password: "correct horse battery staple"
        )
        XCTAssertTrue(persistedCredentials)
    }

    func testAccessAccountPasswordUpdateAndRemovalTakeEffectImmediately() async throws {
        let store = RemoteAccessAccountStore(
            storageURL: tempStorageURL()
                .deletingLastPathComponent()
                .appendingPathComponent("access-accounts.json"),
            passwordHashIterations: 100
        )
        _ = try await store.upsert(username: "web-owner", password: "first-password")
        let initiallyAuthorized = await store.authenticate(
            username: "web-owner",
            password: "first-password"
        )
        XCTAssertTrue(initiallyAuthorized)

        _ = try await store.upsert(username: "web-owner", password: "second-password")
        let oldPasswordAuthorized = await store.authenticate(
            username: "web-owner",
            password: "first-password"
        )
        let newPasswordAuthorized = await store.authenticate(
            username: "web-owner",
            password: "second-password"
        )
        XCTAssertFalse(oldPasswordAuthorized)
        XCTAssertTrue(newPasswordAuthorized)

        try await store.remove(username: "web-owner")
        let removedAccountAuthorized = await store.authenticate(
            username: "web-owner",
            password: "second-password"
        )
        XCTAssertFalse(removedAccountAuthorized)
        let accounts = await store.listAccounts()
        XCTAssertTrue(accounts.isEmpty)
    }

    @MainActor
    func testStalePairingCardCannotCancelTheReplacementCode() async throws {
        let store = RemotePairingStore(hostContext: makeContext(), storageURL: tempStorageURL())
        let model = RemoteHostSettingsModel(isolatedPairingStore: store)
        await model.startPairing()
        let old = try XCTUnwrap(model.offer)
        let replacement = await store.issueOffer()
        await model.cancelPairing()
        let current = await store.currentOffer()
        XCTAssertTrue(current?.pairingToken == replacement.pairingToken)
        XCTAssertTrue(model.offer?.pairingToken == replacement.pairingToken)
        XCTAssertNil(model.pairingMessage)

        _ = try await store.completePairing(.init(pairingToken: replacement.pairingToken,
                                                 deviceName: "Synthetic phone", devicePublicKeySPKI_SHA256: "fixture"))
        let staleDevice = await store.pairedDeviceID(forOfferToken: old.pairingToken)
        XCTAssertNil(staleDevice)
        await model.cancelPairing()
        XCTAssertNil(model.offer)
        XCTAssertTrue(model.pairingMessage?.contains("Synthetic phone") == true)
    }

    func testCompletePairingConsumesOfferAndIssuesTokens() async throws {
        let store = RemotePairingStore(hostContext: makeContext(), storageURL: tempStorageURL())
        let offer = await store.issueOffer()

        let tokens = try await store.completePairing(
            RemotePairingCompleteRequest(
                pairingToken: offer.pairingToken,
                deviceName: "iPhone 15",
                devicePublicKeySPKI_SHA256: "pubkey-hash"
            )
        )

        XCTAssertFalse(tokens.accessToken.isEmpty)
        XCTAssertFalse(tokens.refreshToken.isEmpty)
        XCTAssertEqual(tokens.certificateFingerprintSHA256, "fingerprint")

        // Single-use: the same offer cannot be completed twice.
        let currentOffer = await store.currentOffer()
        XCTAssertNil(currentOffer)

        let devices = await store.listDevices()
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices.first?.deviceName, "iPhone 15")

        let outcome = await store.authenticate(bearer: tokens.accessToken)
        XCTAssertEqual(outcome, .device(tokens.deviceID))
    }

    func testPrivateUSBRecoveryKeepsPublishedDeviceAcrossRestart() async throws {
        let storage = tempStorageURL()
        let context = makeContext()
        let store = RemotePairingStore(hostContext: context, storageURL: storage)
        func request(_ offer: RemotePairingOffer, recoveryID: UUID? = nil) -> RemotePairingCompleteRequest {
            .init(pairingToken: offer.pairingToken, deviceName: "Synthetic phone",
                  devicePublicKeySPKI_SHA256: "test-key", restoringDeviceID: recoveryID)
        }
        let first = try await store.completePairing(request(await store.issueOffer()))
        let unrelated = try await store.completePairing(request(await store.issueOffer()))
        let general = await store.issueOffer()
        let recovery = try await store.issueSourceRecovery(deviceID: first.deviceID)
        let advertised = await store.currentOffer()
        XCTAssertEqual(advertised, general)
        XCTAssertNotEqual(advertised?.pairingToken, recovery.pairingToken)
        for invalid in [request(general, recoveryID: first.deviceID), request(recovery),
                        request(recovery, recoveryID: unrelated.deviceID)] {
            do {
                _ = try await store.completePairing(invalid)
                XCTFail("A private grant and its independent original identity are both required")
            } catch let error as RemotePairingStore.PairingError {
                XCTAssertEqual(error, .invalidToken)
            }
        }
        let before = await store.listDevices()
        let repaired = try await store.completePairing(request(recovery, recoveryID: first.deviceID))
        XCTAssertEqual(repaired.deviceID, first.deviceID)
        let oldAccess = await store.authenticate(bearer: first.accessToken)
        let otherAccess = await store.authenticate(bearer: unrelated.accessToken)
        XCTAssertEqual(oldAccess, .unauthorized)
        XCTAssertEqual(otherAccess, .device(unrelated.deviceID))
        do {
            _ = try await store.completePairing(request(recovery, recoveryID: first.deviceID))
            XCTFail("Consumed grant accepted twice")
        } catch let error as RemotePairingStore.PairingError { XCTAssertEqual(error, .invalidToken) }
        let restarted = RemotePairingStore(hostContext: context, storageURL: storage)
        let after = await restarted.listDevices()
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: before.map { ($0.deviceID, $0.pairedAtMs) }),
                       Dictionary(uniqueKeysWithValues: after.map { ($0.deviceID, $0.pairedAtMs) }))
        let refreshed = try await restarted.refresh(.init(deviceID: first.deviceID, refreshToken: repaired.refreshToken))
        XCTAssertEqual(refreshed.deviceID, first.deviceID)
        let cancelled = try await restarted.issueSourceRecovery(deviceID: first.deviceID)
        await restarted.cancelSourceRecovery(token: cancelled.pairingToken)
        do {
            _ = try await restarted.completePairing(request(cancelled, recoveryID: first.deviceID))
            XCTFail("Cancelled grant accepted")
        } catch let error as RemotePairingStore.PairingError { XCTAssertEqual(error, .invalidToken) }
        let revoked = try await restarted.issueSourceRecovery(deviceID: first.deviceID)
        try await restarted.revoke(deviceID: first.deviceID)
        do {
            _ = try await restarted.completePairing(request(revoked, recoveryID: first.deviceID))
            XCTFail("Revoked identity recovered")
        } catch let error as RemotePairingStore.PairingError { XCTAssertEqual(error, .invalidToken) }
    }

    func testExpiredOfferIsRejected() async throws {
        let store = RemotePairingStore(hostContext: makeContext(), storageURL: tempStorageURL())
        let offer = await store.issueOffer(ttl: -1)

        do {
            _ = try await store.completePairing(
                RemotePairingCompleteRequest(
                    pairingToken: offer.pairingToken,
                    deviceName: "iPhone",
                    devicePublicKeySPKI_SHA256: "pubkey-hash"
                )
            )
            XCTFail("expected noActiveOffer")
        } catch let error as RemotePairingStore.PairingError {
            XCTAssertEqual(error, .noActiveOffer)
        }
    }

    func testMismatchedPairingTokenIsRejected() async throws {
        let store = RemotePairingStore(hostContext: makeContext(), storageURL: tempStorageURL())
        _ = await store.issueOffer()

        do {
            _ = try await store.completePairing(
                RemotePairingCompleteRequest(
                    pairingToken: "wrong-token",
                    deviceName: "iPhone",
                    devicePublicKeySPKI_SHA256: "pubkey-hash"
                )
            )
            XCTFail("expected invalidToken")
        } catch let error as RemotePairingStore.PairingError {
            XCTAssertEqual(error, .invalidToken)
        }

        // The offer is only consumed once a token actually matches.
        let currentOffer = await store.currentOffer()
        XCTAssertNotNil(currentOffer)
    }

    func testRefreshRotatesTokensAndRejectsStaleRefreshToken() async throws {
        let store = RemotePairingStore(hostContext: makeContext(), storageURL: tempStorageURL())
        let offer = await store.issueOffer()
        let initial = try await store.completePairing(
            RemotePairingCompleteRequest(
                pairingToken: offer.pairingToken,
                deviceName: "iPhone",
                devicePublicKeySPKI_SHA256: "pubkey-hash"
            )
        )

        let refreshed = try await store.refresh(
            RemoteTokenRefreshRequest(deviceID: initial.deviceID, refreshToken: initial.refreshToken)
        )
        XCTAssertNotEqual(refreshed.accessToken, initial.accessToken)
        XCTAssertNotEqual(refreshed.refreshToken, initial.refreshToken)

        do {
            _ = try await store.refresh(
                RemoteTokenRefreshRequest(deviceID: initial.deviceID, refreshToken: initial.refreshToken)
            )
            XCTFail("expected invalidRefreshToken after rotation")
        } catch let error as RemotePairingStore.PairingError {
            XCTAssertEqual(error, .invalidRefreshToken)
        }
    }

    func testCommittedRefreshCanBeReplayedAfterRestartWithoutAcceptingTheOldTokenAlone() async throws {
        let storage = tempStorageURL()
        defer { try? FileManager.default.removeItem(at: storage.deletingLastPathComponent()) }
        let context = makeContext()
        let original = RemotePairingStore(hostContext: context, storageURL: storage)
        let offer = await original.issueOffer()
        let paired = try await original.completePairing(.init(pairingToken: offer.pairingToken,
            deviceName: "Synthetic iPhone", devicePublicKeySPKI_SHA256: "synthetic"))
        let successor = String(repeating: "a", count: 64)
        let request = RemoteTokenRefreshRequest(deviceID: paired.deviceID, refreshToken: paired.refreshToken,
                                                replacementRefreshToken: successor)
        _ = try await original.refresh(request) // The first response never reaches the phone's credential store.

        let restarted = RemotePairingStore(hostContext: context, storageURL: storage)
        let replay = try await restarted.refresh(request)
        XCTAssertEqual(replay.deviceID, paired.deviceID)
        XCTAssertEqual(replay.hostID, paired.hostID)
        XCTAssertEqual(replay.refreshToken, successor)
        XCTAssertNotEqual(replay.accessToken, paired.accessToken)

        for rejected in [
            RemoteTokenRefreshRequest(deviceID: paired.deviceID, refreshToken: paired.refreshToken),
            .init(deviceID: paired.deviceID, refreshToken: paired.refreshToken, replacementRefreshToken: String(repeating: "b", count: 64)),
            .init(deviceID: paired.deviceID, refreshToken: "unrelated-predecessor", replacementRefreshToken: successor),
        ] {
            do { _ = try await restarted.refresh(rejected); XCTFail("expected an invalid refresh") }
            catch let error as RemotePairingStore.PairingError { XCTAssertEqual(error, .invalidRefreshToken) }
        }
        let later = RemoteTokenRefreshRequest(deviceID: paired.deviceID, refreshToken: successor,
                                              replacementRefreshToken: String(repeating: "c", count: 64))
        _ = try await restarted.refresh(later)
        do { _ = try await restarted.refresh(request); XCTFail("previous rotation remained replayable") }
        catch let error as RemotePairingStore.PairingError { XCTAssertEqual(error, .invalidRefreshToken) }
        try await restarted.revoke(deviceID: paired.deviceID)
        let afterRevocation = RemotePairingStore(hostContext: context, storageURL: storage)
        do { _ = try await afterRevocation.refresh(later); XCTFail("revoked device refreshed") }
        catch let error as RemotePairingStore.PairingError { XCTAssertEqual(error, .unknownDevice) }
    }

    func testRefreshPersistenceFailureKeepsThePriorCredentialCurrent() async throws {
        let storage = tempStorageURL()
        defer { try? FileManager.default.removeItem(at: storage.deletingLastPathComponent()) }
        let store = RemotePairingStore(hostContext: makeContext(), storageURL: storage)
        let offer = await store.issueOffer()
        let paired = try await store.completePairing(.init(pairingToken: offer.pairingToken,
            deviceName: "Synthetic iPhone", devicePublicKeySPKI_SHA256: "synthetic"))
        let backup = storage.deletingLastPathComponent().appendingPathComponent("saved.json")
        try FileManager.default.moveItem(at: storage, to: backup)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false)
        let first = RemoteTokenRefreshRequest(deviceID: paired.deviceID, refreshToken: paired.refreshToken,
                                               replacementRefreshToken: String(repeating: "a", count: 64))
        do {
            _ = try await store.refresh(first)
            XCTFail("refresh succeeded without durable storage")
        } catch is RemotePairingStore.PairingError {
            XCTFail("persistence failure must not reject the current credential")
        } catch { }
        try FileManager.default.removeItem(at: storage)
        try FileManager.default.moveItem(at: backup, to: storage)
        let next = String(repeating: "b", count: 64)
        let result = try await store.refresh(.init(deviceID: paired.deviceID, refreshToken: paired.refreshToken,
                                                   replacementRefreshToken: next))
        XCTAssertEqual(result.refreshToken, next)
    }

    func testPublicEndpointIsBoundIntoOfferAndRotatedSession() async throws {
        let publicURL = "https://imageall.ultrahardcore.net"
        let store = RemotePairingStore(
            hostContext: makeContext(publicBaseURL: publicURL),
            storageURL: tempStorageURL()
        )
        let offer = await store.issueOffer()
        XCTAssertEqual(offer.publicBaseURL, publicURL)

        let initial = try await store.completePairing(
            RemotePairingCompleteRequest(
                pairingToken: offer.pairingToken,
                deviceName: "iPhone",
                devicePublicKeySPKI_SHA256: "pubkey-hash"
            )
        )
        XCTAssertEqual(initial.publicBaseURL, publicURL)

        let refreshed = try await store.refresh(
            RemoteTokenRefreshRequest(
                deviceID: initial.deviceID,
                refreshToken: initial.refreshToken
            )
        )
        XCTAssertEqual(refreshed.publicBaseURL, publicURL)
    }

    func testRevokeInvalidatesAccessTokenAndRemovesDevice() async throws {
        let store = RemotePairingStore(hostContext: makeContext(), storageURL: tempStorageURL())
        let offer = await store.issueOffer()
        let tokens = try await store.completePairing(
            RemotePairingCompleteRequest(
                pairingToken: offer.pairingToken,
                deviceName: "iPhone",
                devicePublicKeySPKI_SHA256: "pubkey-hash"
            )
        )

        try await store.revoke(deviceID: tokens.deviceID)

        let outcome = await store.authenticate(bearer: tokens.accessToken)
        XCTAssertEqual(outcome, .unauthorized)
        let devices = await store.listDevices()
        XCTAssertTrue(devices.isEmpty)
    }

    func testRevocationWriteFailureDoesNotCompleteAndRetrySurvivesRestart() async throws {
        let storage = tempStorageURL()
        let directory = storage.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let context = makeContext()
        let store = RemotePairingStore(hostContext: context, storageURL: storage)
        let offer = await store.issueOffer()
        let target = try await store.completePairing(.init(
            pairingToken: offer.pairingToken, deviceName: "Synthetic iPhone",
            devicePublicKeySPKI_SHA256: "synthetic-target"
        ))
        let nextOffer = await store.issueOffer()
        let other = try await store.completePairing(.init(
            pairingToken: nextOffer.pairingToken, deviceName: "Synthetic iPad",
            devicePublicKeySPKI_SHA256: "synthetic-unrelated"
        ))

        let backup = directory.appendingPathComponent("saved.json")
        try FileManager.default.moveItem(at: storage, to: backup)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false)
        do {
            try await store.revoke(deviceID: target.deviceID)
            XCTFail("revocation succeeded without writing the pairing file")
        } catch {
            XCTAssertTrue(error is CocoaError, "synthetic file replacement should fail")
        }
        let devicesAfterFailure = await store.listDevices()
        XCTAssertEqual(Set(devicesAfterFailure.map(\.deviceID)), [target.deviceID, other.deviceID])
        let targetAfterFailure = await store.authenticate(bearer: target.accessToken)
        XCTAssertEqual(targetAfterFailure, .device(target.deviceID))

        try FileManager.default.removeItem(at: storage)
        try FileManager.default.moveItem(at: backup, to: storage)

        let result = try await store.revoke(deviceID: target.deviceID)
        XCTAssertEqual(result, .revoked)
        let repeated = try await store.revoke(deviceID: target.deviceID)
        XCTAssertEqual(repeated, .alreadyAbsent)
        let targetAfterCommit = await store.authenticate(bearer: target.accessToken)
        XCTAssertEqual(targetAfterCommit, .unauthorized)
        let otherAfterCommit = await store.authenticate(bearer: other.accessToken)
        XCTAssertEqual(otherAfterCommit, .device(other.deviceID))

        let restarted = RemotePairingStore(hostContext: context, storageURL: storage)
        let persistedIDs = await restarted.listDevices().map(\.deviceID)
        XCTAssertEqual(persistedIDs, [other.deviceID])
        do {
            _ = try await restarted.refresh(.init(deviceID: target.deviceID, refreshToken: target.refreshToken))
            XCTFail("revoked device remained in the persisted directory")
        } catch let error as RemotePairingStore.PairingError {
            XCTAssertEqual(error, .unknownDevice)
        }
    }

    func testLegacyDebugTokenAuthenticatesWithoutPairing() async throws {
        let store = RemotePairingStore(
            hostContext: makeContext(),
            storageURL: tempStorageURL(),
            legacyDebugToken: "debug-secret"
        )

        let outcome = await store.authenticate(bearer: "debug-secret")
        XCTAssertEqual(outcome, .legacyDebugToken)

        let wrongOutcome = await store.authenticate(bearer: "not-the-secret")
        XCTAssertEqual(wrongOutcome, .unauthorized)
    }

    func testPairedDevicesSurviveAcrossStoreInstancesViaDiskPersistence() async throws {
        let storageURL = tempStorageURL()
        let hostID = UUID()
        let firstStore = RemotePairingStore(hostContext: makeContext(hostID: hostID), storageURL: storageURL)
        let offer = await firstStore.issueOffer()
        let tokens = try await firstStore.completePairing(
            RemotePairingCompleteRequest(
                pairingToken: offer.pairingToken,
                deviceName: "iPad",
                devicePublicKeySPKI_SHA256: "pubkey-hash"
            )
        )

        // Simulates a Mac Host process restart: a fresh store instance reloads persisted devices.
        let secondStore = RemotePairingStore(hostContext: makeContext(hostID: hostID), storageURL: storageURL)
        let devices = await secondStore.listDevices()
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices.first?.deviceID, tokens.deviceID)

        // The prior access token does not survive (process-scoped only); refresh still works.
        let refreshed = try await secondStore.refresh(
            RemoteTokenRefreshRequest(deviceID: tokens.deviceID, refreshToken: tokens.refreshToken)
        )
        XCTAssertFalse(refreshed.accessToken.isEmpty)
    }
}
