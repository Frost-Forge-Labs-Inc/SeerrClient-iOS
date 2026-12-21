// ServerRepository.swift
// SeerrClient
//
// Repository responsible for detecting a Seerr-compatible server at a given
// URL. Calls GET /status to detect the backend type and version, then calls
// GET /settings/public to obtain available authentication methods and the
// application title. All network calls are routed through SeerrAPIClient —
// URLs are never constructed inside this file.

import Foundation

// MARK: - ServerDetectionResult

/// The result of a successful server detection sequence.
///
/// Produced by `ServerRepository.detectServer()` after both
/// `GET /status` and `GET /settings/public` succeed.
///
/// Usage:
/// ```swift
/// let repo = ServerRepository(baseURL: normalizedURL, serverStore: store)
/// let result = try await repo.detectServer()
/// print(result.backendType.displayName)   // "Jellyseerr"
/// print(result.availableAuthMethods)      // [.local, .plex]
/// ```
public struct ServerDetectionResult: Sendable {

    /// The normalised base URL that was successfully contacted.
    public let baseURL: String

    /// The server's version string (e.g. `"1.33.2"`).
    public let version: String

    /// Cached runtime capability snapshot for the detected server.
    public let capabilities: ServerCapabilities

    /// The auto-detected backend flavour.
    public var backendType: BackendType { capabilities.backendType }

    /// Whether local email/password login is available.
    public var localLoginEnabled: Bool { capabilities.supportsLocalLogin }

    /// Whether Plex OAuth login is available.
    public var plexLoginEnabled: Bool { capabilities.supportsPlexLogin }

    /// Whether Jellyfin credential login is available.
    public var jellyfinLoginEnabled: Bool { capabilities.supportsJellyfinLogin }

    /// The application title configured on the server (e.g. `"My Media Server"`).
    public var applicationTitle: String { capabilities.applicationTitle }

    /// Whether the server has completed its first-time setup wizard.
    public var isInitialized: Bool { capabilities.isInitialized }

    /// The auth methods that are currently enabled on the server, in display order.
    public var availableAuthMethods: [AuthMethod] { capabilities.availableAuthMethods }
}

// MARK: - ServerDetectionPublicSettings (private decoding model)

/// Extended public settings response that includes login-method flags.
///
/// `SeerrModels.PublicSettings` only models `initialized`. Different backends
/// (Overseerr, Jellyseerr) expose additional fields. We decode them all here
/// with optional values and fall back gracefully when fields are absent.
private struct ServerDetectionPublicSettings: Decodable {
    let initialized: Bool?
    let localLogin: Bool?
    let newPlexLogin: Bool?
    /// Whether any media-server (Jellyfin/Plex) login is enabled.
    /// Field name confirmed from Jellyseerr source: `mediaServerLogin`.
    let mediaServerLogin: Bool?
    /// Which media server is configured: 1 = Plex, 2 = Jellyfin, 3 = Emby.
    let mediaServerType: Int?
    /// Some backends expose the application display title in public settings.
    let applicationTitle: String?
    let hideAvailable: Bool?
    let hideBlacklisted: Bool?
    let partialRequestsEnabled: Bool?
    let discoverRegion: String?
    let streamingRegion: String?
    let region: String?
    let originalLanguage: String?
    let locale: String?
    let jellyfinExternalHost: String?
    let jellyfinForgotPasswordUrl: String?
    let userEmailRequired: Bool?
    let youtubeUrl: String?
}

// MARK: - ServerRepository

/// Repository that coordinates the two-step server detection handshake.
///
/// Detection sequence:
/// 1. `GET /api/v1/status`          — extract version, derive backend type
/// 2. `GET /api/v1/settings/public` — extract available auth methods, app title
///
/// Repositories never construct URLs. Paths are taken from `APIEndpoints` and
/// passed to `SeerrAPIClient`, which handles all URL construction.
///
/// Usage:
/// ```swift
/// let repo = ServerRepository(baseURL: "http://192.168.1.50:5055", serverStore: store)
/// let result = try await repo.detectServer()
/// ```
public struct ServerRepository {

    // MARK: - Properties

    /// The normalised base URL of the target server.
    private let baseURL: String

    /// The shared server store used to persist TOFU certificate fingerprints.
    private let serverStore: ServerStore

    // MARK: - Init

    /// Creates a `ServerRepository` for the given server address.
    ///
    /// - Parameters:
    ///   - baseURL: The normalised base URL (use `URLNormalizer.normalize(_:)` first).
    ///   - serverStore: The store where cert fingerprints are persisted.
    public init(baseURL: String, serverStore: ServerStore) {
        self.baseURL = baseURL
        self.serverStore = serverStore
    }

    // MARK: - Detection

    /// Runs the full server detection sequence against `baseURL`.
    ///
    /// Calls `GET /status` then `GET /settings/public` using a short-lived
    /// `SeerrAPIClient` constructed from the provided base URL. Both calls
    /// must succeed for a result to be returned.
    ///
    /// - Returns: A populated `ServerDetectionResult`.
    /// - Throws: `SeerrAPIError` on network failure, SSL error, timeout, or
    ///   HTTP error status.
    public func detectServer() async throws -> ServerDetectionResult {
        let client = makeDetectionClient()
        return try await runDetection(client: client)
    }

    // MARK: - Self-Signed Certificate Trust

    /// Retries server detection after the user has agreed to trust a self-signed
    /// certificate at `baseURL`.
    ///
    /// Sets `allowAllForCurrentChallenge` on the client's trust manager before
    /// issuing the first request, allowing the TOFU fingerprint to be recorded.
    ///
    /// - Returns: A populated `ServerDetectionResult`.
    /// - Throws: `SeerrAPIError` if the connection still fails after trust is granted.
    public func detectServerTrustingCertificate() async throws -> ServerDetectionResult {
        let client = makeDetectionClient()
        // Allow the next cert challenge to succeed unconditionally (TOFU).
        await client.allowNextCertificateChallenge()
        return try await runDetection(client: client)
    }

    // MARK: - Private Helpers

    /// Creates a minimal, unauthenticated `SeerrAPIClient` for detection.
    private func makeDetectionClient() -> SeerrAPIClient {
        let tempConfig = ServerConfiguration(
            displayName: "Detection",
            baseURL: baseURL
        )
        return SeerrAPIClient(server: tempConfig, serverStore: serverStore)
    }

    /// Shared detection sequence: query /status then /settings/public.
    private func runDetection(client: SeerrAPIClient) async throws -> ServerDetectionResult {
        let endpoints = client.endpoints

        // Step 1: Query /status — version and implicit backend type.
        let status: ServerStatus = try await client.get(
            endpoints.status,
            timeout: SeerrAPIClient.defaultTimeout
        )

        // Step 2: Query /settings/public — auth methods and application title.
        let publicSettings: ServerDetectionPublicSettings = try await client.get(
            endpoints.settingsPublic
        )

        // Backend product: explicit name first, then mediaServerType + major
        // version (see ServerRepository.resolveBackendType).
        let backendType = Self.resolveBackendType(
            status: status,
            mediaServerType: publicSettings.mediaServerType
        )
        let detectedMediaServerKind = mediaServerKind(from: publicSettings.mediaServerType)

        let normalizedSettings = PublicSettingsNormalized(
            initialized: publicSettings.initialized ?? true,
            applicationTitle: publicSettings.applicationTitle,
            localLoginEnabled: publicSettings.localLogin,
            newPlexLoginEnabled: publicSettings.newPlexLogin,
            mediaServerLoginEnabled: publicSettings.mediaServerLogin,
            mediaServerKind: resolvedMediaServerKind(
                detectedKind: detectedMediaServerKind,
                backendType: backendType
            ),
            hideAvailable: publicSettings.hideAvailable,
            hideBlacklisted: publicSettings.hideBlacklisted,
            partialRequestsEnabled: publicSettings.partialRequestsEnabled,
            discoverRegion: publicSettings.discoverRegion,
            streamingRegion: publicSettings.streamingRegion,
            region: publicSettings.region,
            originalLanguage: publicSettings.originalLanguage,
            locale: publicSettings.locale,
            jellyfinExternalHost: publicSettings.jellyfinExternalHost,
            jellyfinForgotPasswordURL: publicSettings.jellyfinForgotPasswordUrl,
            userEmailRequired: publicSettings.userEmailRequired,
            youtubeURL: publicSettings.youtubeUrl
        )
        let capabilities = ServerCapabilities(
            backendType: backendType,
            publicSettings: normalizedSettings
        )

        return ServerDetectionResult(
            baseURL: baseURL,
            version: status.version,
            capabilities: capabilities
        )
    }

    /// Resolves the backend product, following
    /// `docs/research/backend-compatibility.md`.
    ///
    /// 1. An explicit product name in the version or commit tag wins
    ///    (`jellyseerr`, `overseerr`, then `seerr`).
    /// 2. Otherwise `mediaServerType` in `/settings/public` marks the
    ///    Jellyseerr/Seerr line (Overseerr never sends it). Seerr is v3+ and
    ///    reports a bare version such as `"3.3.0"`; anything older is Jellyseerr.
    /// 3. With neither, the server is Overseerr.
    ///
    /// Example:
    /// ```swift
    /// ServerRepository.resolveBackendType(status: status, mediaServerType: 2) // .seerr for "3.3.0"
    /// ```
    ///
    /// - Parameters:
    ///   - status: The decoded `GET /status` response.
    ///   - mediaServerType: `mediaServerType` from `GET /settings/public`, if present.
    /// - Returns: The best matching `BackendType`.
    static func resolveBackendType(status: ServerStatus, mediaServerType: Int?) -> BackendType {
        let combined = (status.version + " " + (status.commitTag ?? "")).lowercased()
        if combined.contains("jellyseerr") { return .jellyseerr }
        if combined.contains("overseerr") { return .overseerr }
        if combined.contains("seerr") { return .seerr }
        guard mediaServerType != nil else { return .overseerr }
        let trimmed = status.version.trimmingCharacters(in: .whitespaces).lowercased()
        let digits = (trimmed.hasPrefix("v") ? trimmed.dropFirst() : Substring(trimmed)).prefix(while: \.isNumber)
        if let major = Int(digits), major >= 3 { return .seerr }
        return .jellyseerr
    }

    /// Maps the backend's integer media-server type into a stable client enum.
    private func mediaServerKind(from rawValue: Int?) -> MediaServerKind {
        switch rawValue {
        case 1: return .plex
        case 2: return .jellyfin
        case 3: return .emby
        default: return .unknown
        }
    }

    /// Resolves the media-server family when the public-settings payload omits
    /// `mediaServerType`.
    private func resolvedMediaServerKind(
        detectedKind: MediaServerKind,
        backendType: BackendType
    ) -> MediaServerKind {
        guard detectedKind == .unknown else { return detectedKind }

        switch backendType {
        case .overseerr:
            return .plex
        case .jellyseerr, .seerr:
            return .jellyfin
        case .unknown:
            return .unknown
        }
    }
}
