#if os(macOS)
@testable import SeerrClientMac
#else
@testable import SeerrClient
#endif
import XCTest

@MainActor
final class AppStateNavigationTests: XCTestCase {
    private let serversKey = "SeerrClient.servers"
    private let defaultServerKey = "SeerrClient.defaultServerID"

    override func setUpWithError() throws {
        clearPersistence()
    }

    override func tearDownWithError() throws {
        clearPersistence()
    }

    func testSelectServerMarksItAsLastUsedDefault() {
        let serverStore = ServerStore()
        let primary = makeServer(name: "Primary", url: "http://unit-primary:5055")
        let secondary = makeServer(name: "Secondary", url: "http://unit-secondary:5055")

        serverStore.add(primary)
        serverStore.add(secondary)

        let appState = AppState(serverStore: serverStore)
        appState.selectServer(secondary, capabilities: secondary.resolvedCapabilities)

        XCTAssertEqual(appState.activeServer?.id, secondary.id)
        XCTAssertEqual(serverStore.defaultServer?.id, secondary.id)
        XCTAssertNotNil(appState.apiClient)
    }

    func testReturnToServerListClearsActiveSessionButPreservesLastUsedServer() {
        let serverStore = ServerStore()
        let server = makeServer(name: "Remembered", url: "http://unit-return:5055")
        serverStore.add(server)

        let appState = AppState(serverStore: serverStore)
        appState.selectServer(server, capabilities: server.resolvedCapabilities)
        appState.setAuthenticatedUser(makeUser())

        appState.returnToServerList()

        XCTAssertNil(appState.activeServer)
        XCTAssertNil(appState.currentUser)
        XCTAssertNil(appState.apiClient)
        XCTAssertEqual(serverStore.defaultServer?.id, server.id)
        XCTAssertTrue(appState.showServerSetup)
        XCTAssertFalse(appState.showMainInterface)
    }

    func testForgetSavedSignInClearsRememberedSessionButPreservesAPIKey() throws {
        let serverStore = ServerStore()
        let server = makeServer(name: "Stored", url: "http://unit-keychain:5055")
        serverStore.add(server)

        try KeychainManager.shared.save("api-key", for: .apiKey, server: server.baseURL)
        try KeychainManager.shared.save("local", for: .authMethod, server: server.baseURL)
        try KeychainManager.shared.save("session-token", for: .sessionToken, server: server.baseURL)
        try KeychainManager.shared.save("user@example.com", for: .username, server: server.baseURL)
        try KeychainManager.shared.save("secret", for: .password, server: server.baseURL)

        XCTAssertTrue(serverStore.hasSavedSignIn(for: server))

        serverStore.forgetSavedSignIn(for: server)

        XCTAssertFalse(serverStore.hasSavedSignIn(for: server))
        XCTAssertEqual(KeychainManager.shared.read(.apiKey, server: server.baseURL), "api-key")
        XCTAssertNil(KeychainManager.shared.read(.authMethod, server: server.baseURL))
        XCTAssertNil(KeychainManager.shared.read(.sessionToken, server: server.baseURL))
        XCTAssertNil(KeychainManager.shared.read(.username, server: server.baseURL))
        XCTAssertNil(KeychainManager.shared.read(.password, server: server.baseURL))
    }

    func testSelectSavedServerRedetectsAndPersistsCorrectedBackend() async throws {
        let serverStore = ServerStore()
        let server = makeServer(name: "Saved", url: "http://unit-redetect-a:5055")
        serverStore.add(server)
        let result = makeDetectionResult(for: server)
        let appState = AppState(serverStore: serverStore, serverDetector: { _ in result })

        appState.selectServer(server)
        let originalClient = try XCTUnwrap(appState.apiClient)
        XCTAssertEqual(appState.activeServer?.backendType, .jellyseerr)
        XCTAssertTrue(appState.showLogin)
        XCTAssertNotNil(appState.serverRedetectionTask)

        // Simulate metadata written by authentication/TOFU while detection is pending.
        var currentRecord = server
        currentRecord.certFingerprint = "unit-fingerprint"
        currentRecord.authMethod = .jellyfin
        currentRecord.lastConnected = Date(timeIntervalSince1970: 123)
        serverStore.update(currentRecord)

        await appState.serverRedetectionTask?.value

        XCTAssertEqual(appState.activeServer?.backendType, .seerr)
        XCTAssertEqual(appState.activeServerCapabilities, result.capabilities)
        XCTAssertEqual(appState.activeServer?.capabilities, result.capabilities)
        XCTAssertEqual(appState.activeServer?.availableAuthMethods, result.availableAuthMethods)
        let saved = try XCTUnwrap(serverStore.servers.first { $0.id == server.id })
        XCTAssertEqual(saved.backendType, .seerr)
        XCTAssertEqual(saved.capabilities?.backendType, .seerr)
        XCTAssertEqual(saved.availableAuthMethods, result.availableAuthMethods)
        XCTAssertEqual(saved.certFingerprint, currentRecord.certFingerprint)
        XCTAssertEqual(saved.authMethod, currentRecord.authMethod)
        XCTAssertEqual(saved.lastConnected, currentRecord.lastConnected)
        XCTAssertTrue(appState.apiClient === originalClient)
    }

    func testSelectSavedServerKeepsStoredValuesWhenDetectionFails() async {
        let serverStore = ServerStore()
        let server = makeServer(name: "Offline", url: "http://unit-redetect-failure:5055")
        serverStore.add(server)
        let appState = AppState(serverStore: serverStore, serverDetector: { _ in
            throw URLError(.notConnectedToInternet)
        })

        appState.selectServer(server)
        await appState.serverRedetectionTask?.value

        XCTAssertEqual(appState.activeServer, server)
        XCTAssertEqual(appState.activeServer?.backendType, .jellyseerr)
        XCTAssertEqual(appState.activeServerCapabilities, server.capabilities)
        XCTAssertEqual(serverStore.servers, [server])
        XCTAssertNotNil(appState.apiClient)
        XCTAssertTrue(appState.showLogin)
    }

    func testRedetectionIsIgnoredAfterSwitchingServers() async {
        let serverStore = ServerStore()
        let serverA = makeServer(name: "A", url: "http://unit-redetect-a:5055")
        let serverB = makeServer(name: "B", url: "http://unit-redetect-b:5055")
        serverStore.add(serverA)
        serverStore.add(serverB)
        let resultA = makeDetectionResult(for: serverA)
        let appState = AppState(serverStore: serverStore, serverDetector: { server in
            server.id == serverA.id ? resultA : ServerDetectionResult(
                baseURL: server.baseURL, version: "2.0.0", capabilities: server.resolvedCapabilities
            )
        })

        appState.selectServer(serverA)
        let taskA = appState.serverRedetectionTask
        appState.selectServer(serverB)
        let taskB = appState.serverRedetectionTask
        await taskA?.value
        await taskB?.value

        XCTAssertEqual(taskA?.isCancelled, true)
        XCTAssertEqual(appState.activeServer, serverB)
        XCTAssertEqual(appState.activeServerCapabilities, serverB.capabilities)
        XCTAssertEqual(serverStore.servers, [serverA, serverB])
    }

    func testSelectServerWithExplicitCapabilitiesSkipsRedetection() async {
        let serverStore = ServerStore()
        let server = makeServer(name: "Fresh", url: "http://unit-redetect-explicit:5055")
        serverStore.add(server)
        let result = makeDetectionResult(for: server)
        let counter = DetectorCallCounter()
        let appState = AppState(serverStore: serverStore, serverDetector: { _ in
            counter.count += 1
            return result
        })

        appState.selectServer(server, capabilities: result.capabilities)
        await appState.serverRedetectionTask?.value

        XCTAssertEqual(counter.count, 0)
        XCTAssertNil(appState.serverRedetectionTask)
        XCTAssertEqual(appState.activeServer?.backendType, .seerr)
        XCTAssertEqual(appState.activeServerCapabilities, result.capabilities)
        XCTAssertEqual(serverStore.servers.first?.backendType, .seerr)
    }

    func testInFlightRedetectionIsIgnoredAfterSwitchingServers() async throws {
        let serverStore = ServerStore()
        let serverA = makeServer(name: "A", url: "http://unit-redetect-a:5055")
        let serverB = makeServer(name: "B", url: "http://unit-redetect-b:5055")
        serverStore.add(serverA)
        serverStore.add(serverB)
        let resultA = makeDetectionResult(for: serverA)
        let started = expectation(description: "Detection suspended")
        let pending = PendingDetection()
        let appState = AppState(serverStore: serverStore, serverDetector: { _ in
            await withCheckedContinuation { continuation in
                pending.continuation = continuation
                started.fulfill()
            }
        })

        appState.selectServer(serverA)
        let taskA = appState.serverRedetectionTask
        await fulfillment(of: [started], timeout: 2)
        let continuation = try XCTUnwrap(pending.continuation)
        appState.selectServer(serverB, capabilities: serverB.resolvedCapabilities)
        // Simulate a detector that completes despite cancellation.
        continuation.resume(returning: resultA)
        await taskA?.value

        XCTAssertEqual(taskA?.isCancelled, true)
        XCTAssertNil(appState.serverRedetectionTask)
        XCTAssertEqual(appState.activeServer, serverB)
        XCTAssertEqual(appState.activeServerCapabilities, serverB.capabilities)
        XCTAssertEqual(serverStore.servers, [serverA, serverB])
    }

    func testRedetectionPreservesAuthenticatedUser() async {
        let serverStore = ServerStore()
        // A malformed port makes the unrelated watchlist warmup fail during
        // request construction, before any network access. Detection is stubbed.
        let server = makeServer(name: "Authenticated", url: "http://unit-redetect-user:invalid")
        XCTAssertNil(URLComponents(string: server.baseURL + APIEndpoints.v1.discoverWatchlist))
        serverStore.add(server)
        let result = makeDetectionResult(for: server)
        let appState = AppState(serverStore: serverStore, serverDetector: { _ in result })
        let user = makeUser()

        appState.selectServer(server)
        appState.setAuthenticatedUser(user)
        appState.authError = "Existing error"
        appState.isAuthenticating = true
        appState.recordWatchlistMembershipChange(tmdbId: 42, isOnWatchlist: true)
        await appState.serverRedetectionTask?.value

        XCTAssertEqual(appState.activeServer?.backendType, .seerr)
        XCTAssertEqual(appState.currentUser?.id, user.id)
        XCTAssertEqual(appState.currentUser?.email, user.email)
        XCTAssertEqual(appState.authError, "Existing error")
        XCTAssertTrue(appState.isAuthenticating)
        XCTAssertEqual(appState.watchlistedTmdbIds, [42])
        XCTAssertTrue(appState.watchlistNeedsRefresh)
        XCTAssertTrue(appState.showMainInterface)
    }

    private final class DetectorCallCounter {
        var count = 0
    }

    private final class PendingDetection {
        var continuation: CheckedContinuation<ServerDetectionResult, Never>?
    }

    private func makeDetectionResult(for server: ServerConfiguration) -> ServerDetectionResult {
        var capabilities = server.resolvedCapabilities
        capabilities.backendType = .seerr
        capabilities.publicSettings.localLoginEnabled = false
        return ServerDetectionResult(baseURL: server.baseURL, version: "3.3.0", capabilities: capabilities)
    }

    private func makeServer(name: String, url: String) -> ServerConfiguration {
        let capabilities = ServerCapabilities(
            backendType: .jellyseerr,
            publicSettings: PublicSettingsNormalized(
                initialized: true,
                applicationTitle: name,
                localLoginEnabled: true,
                mediaServerLoginEnabled: true,
                mediaServerKind: .jellyfin
            )
        )

        return ServerConfiguration(
            displayName: name,
            baseURL: url,
            backendType: .jellyseerr,
            authMethod: .local,
            availableAuthMethods: capabilities.availableAuthMethods,
            capabilities: capabilities
        )
    }

    private func makeUser() -> User {
        User(
            id: 1,
            email: "user@example.com",
            displayName: "Unit Tester",
            username: "tester",
            plexToken: nil,
            plexUsername: nil,
            userType: 2,
            permissions: 2,
            avatar: nil,
            createdAt: "2026-04-09T00:00:00.000Z",
            updatedAt: "2026-04-09T00:00:00.000Z",
            requestCount: 0
        )
    }

    private func clearPersistence() {
        UserDefaults.standard.removeObject(forKey: serversKey)
        UserDefaults.standard.removeObject(forKey: defaultServerKey)

        let urls = [
            "http://unit-primary:5055",
            "http://unit-secondary:5055",
            "http://unit-return:5055",
            "http://unit-keychain:5055",
            "http://unit-redetect-a:5055",
            "http://unit-redetect-b:5055",
            "http://unit-redetect-failure:5055",
            "http://unit-redetect-explicit:5055",
            "http://unit-redetect-user:invalid"
        ]

        for url in urls {
            KeychainManager.shared.deleteAll(server: url)
        }
    }
}
