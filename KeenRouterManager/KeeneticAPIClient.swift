import CryptoKit
import Foundation

/**
 * Errors returned by the Keenetic HTTP API integration.
 */
enum RouterAPIError: LocalizedError {
    case invalidAddress
    case invalidResponse
    case server(statusCode: Int, path: String)
    case authenticationFailed(String)
    case transport(String)
    case unsupportedAuthChallenge

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return LocalizationManager.shared.text("error.router.invalidAddress")
        case .invalidResponse:
            return LocalizationManager.shared.text("error.router.invalidResponse")
        case let .server(statusCode, path):
            return LocalizationManager.shared.text("error.router.serverStatusPath", args: [statusCode, path])
        case let .authenticationFailed(reason):
            return reason
        case let .transport(message):
            return LocalizationManager.shared.text("error.router.transport", args: [message])
        case .unsupportedAuthChallenge:
            return LocalizationManager.shared.text("error.router.unsupportedAuthChallenge")
        }
    }
}

/**
 * Low-level Keenetic API client.
 *
 * Handles:
 * - router address normalization with scheme/port fallback;
 * - authentication via `/auth`;
 * - policy, schedule, and client loading;
 * - policy and schedule application and client blocking.
 */
final class KeeneticAPIClient {
    private let username: String
    private let password: String
    private let host: String
    private let port: Int?
    private let preferredScheme: String
    private let hasExplicitScheme: Bool
    private let requestedAddress: String
    private let allowsSelfSignedCertificates: Bool

    private var baseAddress: String
    private var session: URLSession
    private var sessionDelegate: InsecureRouterTLSDelegate?
    private var sessionCookie: String?

    private static var localization: LocalizationManager {
        LocalizationManager.shared
    }

    /**
     * Initializes an API client for a specific router.
     * - Parameters:
     *   - address: Router address (scheme may be omitted).
     *   - username: Login username.
     *   - password: Login password.
     * - Throws: `RouterAPIError.invalidAddress` when the address is invalid.
     */
    init(
        address: String,
        username: String,
        password: String,
        allowsSelfSignedCertificates: Bool = AppDefaults.allowsSelfSignedRouterCertificates
    ) throws {
        let rawAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOriginal = rawAddress.lowercased()
        self.hasExplicitScheme = trimmedOriginal.hasPrefix("http://") || trimmedOriginal.hasPrefix("https://")
        self.requestedAddress = rawAddress

        let normalized = try Self.normalizedBaseAddress(from: address)
        guard let components = URLComponents(string: normalized),
              let host = components.host,
              !host.isEmpty
        else {
            throw RouterAPIError.invalidAddress
        }

        self.username = username
        self.password = password
        self.allowsSelfSignedCertificates = allowsSelfSignedCertificates

        let scheme = (components.scheme ?? "http").lowercased()
        self.preferredScheme = (scheme == "https") ? "https" : "http"

        self.host = host
        self.port = components.port

        self.baseAddress = normalized
        self.session = URLSession(configuration: Self.makeSessionConfiguration())
    }

    /**
     * Actual address used by the active connection.
     */
    var connectionAddress: String {
        baseAddress
    }

    /**
     * Normalizes a user-provided base router address.
     * - Parameter rawAddress: Raw address string.
     * - Returns: Canonical `http(s)://host[:port]` address.
     * - Throws: `RouterAPIError.invalidAddress` when parsing fails.
     */
    static func normalizedBaseAddress(from rawAddress: String) throws -> String {
        var trimmed = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }

        guard !trimmed.isEmpty else {
            throw RouterAPIError.invalidAddress
        }

        let withScheme: String
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            withScheme = trimmed
        } else {
            withScheme = "http://\(trimmed)"
        }

        guard var components = URLComponents(string: withScheme),
              let host = components.host,
              !host.isEmpty
        else {
            throw RouterAPIError.invalidAddress
        }

        let scheme = (components.scheme ?? "http").lowercased()
        guard scheme == "http" || scheme == "https" else {
            throw RouterAPIError.invalidAddress
        }

        components.scheme = scheme
        components.path = ""
        components.query = nil
        components.fragment = nil

        guard var normalized = components.url?.absoluteString else {
            throw RouterAPIError.invalidAddress
        }
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    /**
     * Authenticates against the router and selects a working fallback endpoint.
     * - Throws: `RouterAPIError` when authentication or transport fails.
     */
    func authenticate() async throws {
        sessionCookie = nil
        let candidates = baseCandidates()
        var lastError: Error = RouterAPIError.authenticationFailed(Self.localization.text("error.auth.default"))
        var attemptedErrors: [String] = []
        var firstAuthError: RouterAPIError?

        for candidate in candidates {
            let delegate = InsecureRouterTLSDelegate(
                username: username,
                password: password,
                allowsSelfSignedCertificates: allowsSelfSignedCertificates
            )
            let candidateSession = URLSession(
                configuration: Self.makeSessionConfiguration(),
                delegate: delegate,
                delegateQueue: nil
            )

            do {
                let candidateCookie = try await authenticate(baseAddress: candidate, session: candidateSession)
                baseAddress = candidate
                session = candidateSession
                sessionDelegate = delegate
                sessionCookie = candidateCookie
                return
            } catch let apiError as RouterAPIError {
                let reason = apiError.errorDescription ?? String(describing: apiError)
                attemptedErrors.append("\(candidate) -> \(reason)")
                if firstAuthError == nil {
                    switch apiError {
                    case .authenticationFailed, .unsupportedAuthChallenge:
                        firstAuthError = apiError
                    case let .server(statusCode, _):
                        if statusCode == 401 || statusCode == 403 {
                            firstAuthError = apiError
                        }
                    default:
                        break
                    }
                }
                lastError = apiError
                candidateSession.invalidateAndCancel()
            } catch {
                attemptedErrors.append("\(candidate) -> \(error.localizedDescription)")
                lastError = error
                candidateSession.invalidateAndCancel()
            }
        }

        if let firstAuthError {
            let baseReason = firstAuthError.errorDescription ?? Self.localization.text("error.auth.default")
            let attempts = attemptedErrors.joined(separator: " | ")
            throw RouterAPIError.authenticationFailed(
                Self.localization.text("error.auth.withAttempts", args: [baseReason, attempts])
            )
        }

        if let apiError = lastError as? RouterAPIError {
            switch apiError {
            case let .transport(message):
                let tlsHint = (message.contains("TLS") || message.contains("secure connection"))
                    ? Self.localization.text("error.auth.hintTLS")
                    : Self.localization.text("error.auth.hintPort")
                throw RouterAPIError.authenticationFailed(
                    Self.localization.text(
                        "error.auth.cannotConnectWithHint",
                        args: [message, tlsHint, attemptedErrors.joined(separator: " | ")]
                    )
                )
            default:
                throw lastError
            }
        }

        throw lastError
    }

    /**
     * Runs a non-destructive connectivity and authentication diagnostic against
     * all candidate router endpoints.
     * - Returns: Structured diagnostic report for UI presentation.
     */
    func diagnoseConnection() async -> ConnectionDiagnosticReport {
        var attempts: [ConnectionDiagnosticAttempt] = []
        var lastError: RouterAPIError?

        for candidate in baseCandidates() {
            let delegate = InsecureRouterTLSDelegate(
                username: username,
                password: password,
                allowsSelfSignedCertificates: allowsSelfSignedCertificates
            )
            let candidateSession = URLSession(
                configuration: Self.makeSessionConfiguration(),
                delegate: delegate,
                delegateQueue: nil
            )

            do {
                _ = try await authenticate(baseAddress: candidate, session: candidateSession)
                attempts.append(
                    ConnectionDiagnosticAttempt(
                        endpoint: candidate,
                        outcome: .success,
                        message: Self.localization.text("diagnostics.attempt.success")
                    )
                )

                return ConnectionDiagnosticReport(
                    requestedAddress: requestedAddress,
                    normalizedAddress: baseAddress,
                    succeededEndpoint: candidate,
                    guidance: Self.localization.text("diagnostics.guidance.success"),
                    attempts: attempts,
                    completedAt: Date()
                )
            } catch let error as RouterAPIError {
                lastError = error
                attempts.append(
                    ConnectionDiagnosticAttempt(
                        endpoint: candidate,
                        outcome: .failure,
                        message: error.localizedDescription
                    )
                )
            } catch {
                attempts.append(
                    ConnectionDiagnosticAttempt(
                        endpoint: candidate,
                        outcome: .failure,
                        message: error.localizedDescription
                    )
                )
            }

            candidateSession.invalidateAndCancel()
        }

        return ConnectionDiagnosticReport(
            requestedAddress: requestedAddress,
            normalizedAddress: baseAddress,
            succeededEndpoint: nil,
            guidance: diagnosticGuidance(for: lastError),
            attempts: attempts,
            completedAt: Date()
        )
    }

    /**
     * Loads available access policies.
     * - Returns: Sorted list of policies.
     * - Throws: `RouterAPIError` on API or transport failure.
     */
    func fetchPolicies() async throws -> [RouterPolicy] {
        let (json, response) = try await requestJSON(path: "rci/show/rc/ip/policy")
        guard response.statusCode == 200 else {
            throw RouterAPIError.server(statusCode: response.statusCode, path: "rci/show/rc/ip/policy")
        }

        // Keenetic often returns a dictionary: { "Policy0": { "description": "XKeen", ... } }
        if let object = json as? [String: Any] {
            var items: [RouterPolicy] = []
            for (id, raw) in object {
                let displayName: String
                if let details = raw as? [String: Any] {
                    let desc = Self.stringValue(details["description"], fallback: "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !desc.isEmpty {
                        displayName = desc
                    } else {
                        let name = Self.stringValue(details["name"], fallback: "").trimmingCharacters(in: .whitespacesAndNewlines)
                        displayName = name.isEmpty ? id : name
                    }
                } else {
                    displayName = id
                }

                items.append(RouterPolicy(id: id, displayName: displayName))
            }

            return items.sorted {
                $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
        }

        // Compatibility fallback for array-like responses.
        guard let rows = json as? [[String: Any]] else {
            return []
        }

        let items = rows.compactMap { row -> RouterPolicy? in
            let id = Self.stringValue(row["name"], fallback: "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { return nil }
            let desc = Self.stringValue(row["description"], fallback: "").trimmingCharacters(in: .whitespacesAndNewlines)
            return RouterPolicy(id: id, displayName: desc.isEmpty ? id : desc)
        }

        // Deduplicate by id preserving the first pretty name.
        var seen = Set<String>()
        let deduplicated = items.filter {
            seen.insert($0.id).inserted
        }

        return deduplicated.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /**
     * Loads available internet access schedules.
     * - Returns: Sorted list of schedules.
     * - Throws: `RouterAPIError` on API or transport failure.
     */
    func fetchSchedules() async throws -> [RouterSchedule] {
        let (json, response) = try await requestJSON(path: "rci/show/rc/schedule")
        guard response.statusCode == 200 else {
            throw RouterAPIError.server(statusCode: response.statusCode, path: "rci/show/rc/schedule")
        }

        var rows: [[String: Any]] = []
        if let directRows = json as? [[String: Any]] {
            rows = directRows
        } else if let object = json as? [String: Any] {
            if let wrappedRows = object["schedule"] as? [[String: Any]] {
                rows = wrappedRows
            } else if let wrappedRows = object["schedules"] as? [[String: Any]] {
                rows = wrappedRows
            } else {
                rows = object.compactMap { id, raw in
                    guard var details = raw as? [String: Any] else { return nil }
                    if details["name"] == nil {
                        details["name"] = id
                    }
                    return details
                }
            }
        }

        let items = rows.compactMap { row -> RouterSchedule? in
            let id = Self.stringValue(row["name"], fallback: "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { return nil }
            let description = Self.stringValue(row["description"], fallback: "").trimmingCharacters(in: .whitespacesAndNewlines)
            return RouterSchedule(id: id, displayName: description.isEmpty ? id : description)
        }

        var seen = Set<String>()
        let deduplicated = items.filter {
            seen.insert($0.id).inserted
        }

        return deduplicated.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /**
     * Loads and merges clients from multiple Keenetic endpoints.
     * - Returns: Sorted clients (online first, then by name).
     * - Throws: `RouterAPIError` on API or transport failure.
     */
    func fetchClients() async throws -> [RouterClient] {
        let (clientsJSON, clientsResponse) = try await requestJSON(path: "rci/show/ip/hotspot/host")
        guard clientsResponse.statusCode == 200 else {
            throw RouterAPIError.server(statusCode: clientsResponse.statusCode, path: "rci/show/ip/hotspot/host")
        }

        var clientsByMac: [String: RouterClient] = [:]
        if let rows = clientsJSON as? [[String: Any]] {
            for row in rows {
                let mac = Self.stringValue(row["mac"], fallback: "").lowercased()
                guard !mac.isEmpty else { continue }
                let ip = Self.clientIPAddress(row["ip"])
                let isOnline = Self.inferOnline(from: row, fallbackIP: ip)
                let details = Self.extractClientDetails(from: row)

                let client = RouterClient(
                    name: Self.stringValue(row["name"], fallback: Self.localization.text("client.unknown")),
                    ip: ip,
                    mac: mac,
                    policy: nil,
                    schedule: Self.optionalScheduleID(row["schedule"]),
                    access: "deny",
                    isOnline: isOnline,
                    segmentTitle: details.segmentTitle,
                    segmentSubtitle: details.segmentSubtitle,
                    connectionTitle: details.connectionTitle,
                    connectionSubtitle: details.connectionSubtitle,
                    trafficPriority: details.trafficPriority
                )
                clientsByMac[mac] = client
            }
        }

        let (policyJSON, policyResponse) = try await requestJSON(path: "rci/show/rc/ip/hotspot/host")
        if policyResponse.statusCode == 200, let rows = policyJSON as? [[String: Any]] {
            for row in rows {
                let mac = Self.stringValue(row["mac"], fallback: "").lowercased()
                guard !mac.isEmpty else { continue }
                let details = Self.extractClientDetails(from: row)

                var current = clientsByMac[mac] ?? RouterClient(
                    name: Self.localization.text("client.unknown"),
                    ip: Self.localization.text("common.notAvailable"),
                    mac: mac,
                    policy: nil,
                    access: "deny",
                    isOnline: false,
                    segmentTitle: details.segmentTitle,
                    segmentSubtitle: details.segmentSubtitle,
                    connectionTitle: details.connectionTitle,
                    connectionSubtitle: details.connectionSubtitle,
                    trafficPriority: details.trafficPriority
                )
                current.policy = Self.optionalStringValue(row["policy"])
                if row["schedule"] != nil {
                    current.schedule = Self.optionalScheduleID(row["schedule"])
                }
                current.access = Self.stringValue(row["access"], fallback: "deny")
                current.isOnline = current.isOnline || Self.inferOnline(from: row, fallbackIP: current.ip)
                Self.merge(details: details, into: &current)
                clientsByMac[mac] = current
            }
        }

        return clientsByMac.values.sorted {
            if $0.isOnline != $1.isOnline {
                return $0.isOnline && !$1.isOnline
            }

            let byName = $0.name.caseInsensitiveCompare($1.name)
            if byName == .orderedSame {
                return $0.mac < $1.mac
            }
            return byName == .orderedAscending
        }
    }

    /**
     * Applies an access policy to a client by MAC address.
     * - Parameters:
     *   - mac: Client MAC address.
     *   - policy: Policy identifier, or `nil` for the default policy.
     * - Throws: `RouterAPIError` when the API response is not successful.
     */
    func applyPolicy(mac: String, policy: String?) async throws {
        let payload: [String: Any] = [
            "mac": mac,
            "policy": policy ?? false,
            "permit": true,
        ]

        let (_, response) = try await request(path: "rci/ip/hotspot/host", method: "POST", body: payload)
        guard response.statusCode == 200 else {
            throw RouterAPIError.server(statusCode: response.statusCode, path: "rci/ip/hotspot/host")
        }
    }

    /**
     * Applies an internet access schedule to a client by MAC address.
     * - Parameters:
     *   - mac: Client MAC address.
     *   - schedule: Schedule identifier, or `nil` for permanent access.
     * - Throws: `RouterAPIError` when the API response is not successful.
     */
    func applySchedule(mac: String, schedule: String?) async throws {
        let payload: [String: Any] = [
            "mac": mac,
            "schedule": schedule ?? false,
        ]

        let (_, response) = try await request(path: "rci/ip/hotspot/host", method: "POST", body: payload)
        guard response.statusCode == 200 else {
            throw RouterAPIError.server(statusCode: response.statusCode, path: "rci/ip/hotspot/host")
        }
    }

    /**
     * Blocks internet access for a client.
     * - Parameter mac: Client MAC address.
     * - Throws: `RouterAPIError` when the API response is not successful.
     */
    func setClientBlocked(mac: String) async throws {
        let payload: [String: Any] = [
            "mac": mac,
            "schedule": false,
            "deny": true,
        ]

        let (_, response) = try await request(path: "rci/ip/hotspot/host", method: "POST", body: payload)
        guard response.statusCode == 200 else {
            throw RouterAPIError.server(statusCode: response.statusCode, path: "rci/ip/hotspot/host")
        }
    }

    /**
     * Sends a Wake-on-LAN packet to a known hotspot client.
     * - Parameter mac: Client MAC address.
     * - Throws: `RouterAPIError` when the API response is not successful.
     */
    func wakeClient(mac: String) async throws {
        let payload: [String: Any] = [
            "mac": mac,
        ]

        let (_, response) = try await request(path: "rci/ip/hotspot/wake", method: "POST", body: payload)
        guard response.statusCode == 200 else {
            throw RouterAPIError.server(statusCode: response.statusCode, path: "rci/ip/hotspot/wake")
        }
    }

    private struct ClientDetails {
        var segmentTitle: String?
        var segmentSubtitle: String?
        var connectionTitle: String?
        var connectionSubtitle: String?
        var trafficPriority: String?
    }

    private static func extractClientDetails(from row: [String: Any]) -> ClientDetails {
        let mws = (row["mws"] as? [String: Any]) ?? [:]
        let segmentObject = row["segment"] as? [String: Any]
        let interfaceObject = row["interface"] as? [String: Any]
        let qosObject = row["qos"] as? [String: Any]

        var details = ClientDetails()

        let segmentTitle = firstNonEmptyString(
            in: row,
            keys: ["segment-name", "segment_name", "segmentTitle", "segment", "network", "zone", "pool", "realm"]
        ) ?? firstNonEmptyString(
            in: segmentObject ?? [:],
            keys: ["description", "title", "name", "id"]
        )

        let segmentSubtitle = firstNonEmptyString(
            in: row,
            keys: ["segment-type", "segment_type", "media", "medium", "interface", "ifname", "ssid", "band"]
        ) ?? firstNonEmptyString(
            in: interfaceObject ?? [:],
            keys: ["description", "name", "id", "type"]
        ) ?? firstNonEmptyString(
            in: mws,
            keys: ["band", "ssid", "interface", "ifname"]
        )

        details.segmentTitle = segmentTitle
        details.segmentSubtitle = dedupeDetailsText(segmentSubtitle, against: segmentTitle)

        let rawRate = firstNonEmptyString(
            in: row,
            keys: ["speed", "rate", "link-rate", "link_rate", "tx-rate", "tx_rate", "phy-rate", "phy_rate", "throughput"]
        ) ?? firstNonEmptyString(
            in: mws,
            keys: ["speed", "rate", "link-rate", "link_rate", "tx-rate", "tx_rate", "phy-rate", "phy_rate"]
        )

        let security = firstNonEmptyString(
            in: row,
            keys: ["security", "auth", "encryption", "cipher"]
        ) ?? firstNonEmptyString(
            in: mws,
            keys: ["security", "auth", "encryption", "cipher"]
        )

        let linkType = firstNonEmptyString(
            in: row,
            keys: ["connection", "connection-type", "connection_type", "link-type", "link_type", "media", "medium"]
        )

        let port = firstNonEmptyString(
            in: row,
            keys: ["port", "switch-port", "switch_port", "ether-port", "ether_port"]
        )

        var connectionTitleParts: [String] = []
        if let normalizedRate = normalizedRate(rawRate) {
            connectionTitleParts.append(normalizedRate)
        }
        if let security {
            connectionTitleParts.append(security)
        }
        if let linkType {
            connectionTitleParts.append(linkType)
        }
        if connectionTitleParts.isEmpty, let port {
            connectionTitleParts.append(Self.localization.text("router.portLabel", args: [port]))
        }
        details.connectionTitle = joinUnique(connectionTitleParts, separator: " ")

        var connectionSubtitleParts: [String] = []
        connectionSubtitleParts.append(contentsOf: [
            firstNonEmptyString(in: row, keys: ["standard", "mode", "protocol", "phy", "radio"]),
            firstNonEmptyString(in: row, keys: ["channel-width", "channel_width", "width", "bw"]),
            firstNonEmptyString(in: row, keys: ["streams", "nss"]),
            firstNonEmptyString(in: mws, keys: ["standard", "mode", "protocol", "phy"]),
            firstNonEmptyString(in: mws, keys: ["channel-width", "channel_width", "width", "bw"]),
            firstNonEmptyString(in: mws, keys: ["streams", "nss"]),
            firstNonEmptyString(in: mws, keys: ["band", "ssid"]),
        ].compactMap { $0 })

        if let port,
           details.connectionTitle?.localizedCaseInsensitiveContains(port) != true
        {
            connectionSubtitleParts.append(Self.localization.text("router.portLabel", args: [port]))
        }

        details.connectionSubtitle = dedupeDetailsText(
            joinUnique(connectionSubtitleParts, separator: " "),
            against: details.connectionTitle
        )

        details.trafficPriority = firstNonEmptyString(
            in: row,
            keys: ["priority", "traffic-priority", "traffic_priority", "prio", "qos-priority", "qos_priority"]
        ) ?? firstNonEmptyString(
            in: qosObject ?? [:],
            keys: ["priority", "class", "value"]
        ) ?? firstNonEmptyString(
            in: mws,
            keys: ["priority", "prio"]
        )

        return details
    }

    private static func merge(details: ClientDetails, into client: inout RouterClient) {
        if let segmentTitle = details.segmentTitle {
            client.segmentTitle = segmentTitle
        }
        if let segmentSubtitle = details.segmentSubtitle {
            client.segmentSubtitle = segmentSubtitle
        }
        if let connectionTitle = details.connectionTitle {
            client.connectionTitle = connectionTitle
        }
        if let connectionSubtitle = details.connectionSubtitle {
            client.connectionSubtitle = connectionSubtitle
        }
        if let trafficPriority = details.trafficPriority {
            client.trafficPriority = trafficPriority
        }
    }

    private static func firstNonEmptyString(in object: [String: Any], keys: [String]) -> String? {
        guard !object.isEmpty else { return nil }

        for key in keys {
            let value = optionalStringValue(object[key])?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let value, !value.isEmpty {
                return value
            }
        }

        return nil
    }

    private static func joinUnique(_ values: [String], separator: String) -> String? {
        var unique: [String] = []
        for value in values {
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { continue }
            if !unique.contains(where: { $0.caseInsensitiveCompare(normalized) == .orderedSame }) {
                unique.append(normalized)
            }
        }
        return unique.isEmpty ? nil : unique.joined(separator: separator)
    }

    private static func dedupeDetailsText(_ value: String?, against base: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }

        guard let base = base?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty else {
            return value
        }

        if value.caseInsensitiveCompare(base) == .orderedSame {
            return nil
        }
        return value
    }

    private static func normalizedRate(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }

        let lower = raw.lowercased()
        if lower.contains("бит") || lower.contains("bit") {
            return raw
        }

        if let numeric = Double(raw.replacingOccurrences(of: ",", with: ".")) {
            if numeric == floor(numeric) {
                return Self.localization.text("router.rateMbpsInt", args: [Int(numeric)])
            }
            return Self.localization.text("router.rateMbpsFloat", args: [numeric])
        }

        return raw
    }

    private func diagnosticGuidance(for error: RouterAPIError?) -> String {
        guard let error else {
            return Self.localization.text("diagnostics.guidance.generic")
        }

        switch error {
        case .invalidAddress:
            return Self.localization.text("diagnostics.guidance.address")
        case .unsupportedAuthChallenge:
            return Self.localization.text("diagnostics.guidance.challenge")
        case .authenticationFailed:
            return Self.localization.text("diagnostics.guidance.credentials")
        case let .transport(message):
            if message.caseInsensitiveCompare(Self.localization.text("transport.tlsHandshakeFailed")) == .orderedSame {
                return Self.localization.text("diagnostics.guidance.tls")
            }
            return Self.localization.text("diagnostics.guidance.network")
        case .server:
            return Self.localization.text("diagnostics.guidance.server")
        case .invalidResponse:
            return Self.localization.text("diagnostics.guidance.response")
        }
    }

    private func baseCandidates() -> [String] {
        let http = buildBaseAddress(scheme: "http", portOverride: nil)
        let https = buildBaseAddress(scheme: "https", portOverride: nil)
        let httpNoPort = buildBaseAddressWithoutPort(scheme: "http")
        let httpsNoPort = buildBaseAddressWithoutPort(scheme: "https")
        let httpsAlternatePort = buildBaseAddress(scheme: "https", portOverride: 8443)
        let httpAlternatePort = buildBaseAddress(scheme: "http", portOverride: 8080)
        let isLocal = isLikelyLocalAddress(host)

        // HTTPS never falls back to plaintext HTTP, including after a TLS failure.
        if preferredScheme == "https" {
            if port != nil {
                return deduplicated([https, httpsNoPort, httpsAlternatePort])
            }
            return deduplicated([https, httpsAlternatePort])
        }

        // External addresses without an explicit scheme also use HTTPS only.
        if !hasExplicitScheme && !isLocal {
            if port != nil {
                return deduplicated([https, httpsNoPort, httpsAlternatePort])
            }
            return deduplicated([https, httpsAlternatePort])
        }

        if port != nil {
            if isLocal {
                return deduplicated([http, httpNoPort, httpsNoPort, https, httpAlternatePort])
            }
            return deduplicated([http, https, httpNoPort, httpsNoPort])
        }

        if isLocal {
            return deduplicated([
                http,
                httpsAlternatePort,
                https,
                httpAlternatePort,
                buildBaseAddress(scheme: "http", portOverride: 81)
            ])
        }

        return deduplicated([http, https, httpAlternatePort])
    }

    private func buildBaseAddress(scheme: String, portOverride: Int?) -> String {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = portOverride ?? port
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url?.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? "\(scheme)://\(host)"
    }

    private func buildBaseAddressWithoutPort(scheme: String) -> String {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = nil
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url?.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? "\(scheme)://\(host)"
    }

    private func deduplicated(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items {
            if seen.insert(item).inserted {
                result.append(item)
            }
        }
        return result
    }

    private func isLikelyLocalAddress(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower == "localhost" || lower.hasSuffix(".local") {
            return true
        }
        if !lower.contains(".") {
            return true
        }
        return Self.isPrivateIPv4(lower)
    }

    private static func isPrivateIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return false }
        guard let a = Int(parts[0]),
              let b = Int(parts[1]),
              let c = Int(parts[2]),
              let d = Int(parts[3]),
              (0...255).contains(a),
              (0...255).contains(b),
              (0...255).contains(c),
              (0...255).contains(d)
        else {
            return false
        }

        if a == 10 || a == 127 {
            return true
        }
        if a == 172 && (16...31).contains(b) {
            return true
        }
        if a == 192 && b == 168 {
            return true
        }
        if a == 169 && b == 254 {
            return true
        }
        return false
    }

    private func authenticate(baseAddress: String, session: URLSession) async throws -> String? {
        let (_, initialResponse) = try await request(path: "auth", method: "GET", baseAddress: baseAddress, session: session)

        var cookieHeader = parseCookieHeader(from: initialResponse)

        if initialResponse.statusCode == 200 {
            return cookieHeader
        }

        guard initialResponse.statusCode == 401 else {
            throw RouterAPIError.authenticationFailed(
                Self.localization.text(
                    "error.auth.initialStatus",
                    args: [baseAddress, initialResponse.statusCode]
                )
            )
        }

        var ndw2Response = initialResponse
        if let ndw4Endpoint = Self.ndw4Endpoint(from: initialResponse) {
            do {
                return try await authenticateNDW4(
                    endpoint: ndw4Endpoint,
                    baseAddress: baseAddress,
                    session: session,
                    initialCookie: cookieHeader
                )
            } catch NDW4AuthFailure.rejected(let statusCode, let detail) {
                let detailSuffix = detail.map { Self.localization.text("detail.parenthesized", args: [$0]) } ?? ""
                throw RouterAPIError.authenticationFailed(
                    Self.localization.text(
                        "error.auth.finalStatus",
                        args: [baseAddress, statusCode, detailSuffix]
                    )
                )
            } catch NDW4AuthFailure.protocolFailure {
                // Fall back to x-ndw2-interactive when the router also offers it, with a fresh challenge.
                let (_, retryResponse) = try await request(path: "auth", method: "GET", baseAddress: baseAddress, session: session)
                if retryResponse.statusCode == 200 {
                    return parseCookieHeader(from: retryResponse)
                }
                ndw2Response = retryResponse
                if let updatedCookie = parseCookieHeader(from: retryResponse) {
                    cookieHeader = updatedCookie
                }
            }
        }

        guard let realm = ndw2Response.value(forHTTPHeaderField: "X-NDM-Realm"),
              let challenge = ndw2Response.value(forHTTPHeaderField: "X-NDM-Challenge")
        else {
            throw RouterAPIError.unsupportedAuthChallenge
        }

        let md5 = Self.md5Hex("\(username):\(realm):\(password)")
        let challengeHash = Self.sha256Hex("\(challenge)\(md5)")

        let payload: [String: Any] = [
            "login": username,
            "password": challengeHash,
        ]

        var headers: [String: String] = [:]
        if let cookieHeader {
            headers["Cookie"] = cookieHeader
        }

        let (_, authResponse) = try await request(
            path: "auth",
            method: "POST",
            body: payload,
            extraHeaders: headers,
            baseAddress: baseAddress,
            session: session
        )

        if let updatedCookie = parseCookieHeader(from: authResponse) {
            cookieHeader = updatedCookie
        }

        guard authResponse.statusCode == 200 else {
            let detail = authResponse.value(forHTTPHeaderField: "X-Detail")
            let detailSuffix = detail.map { Self.localization.text("detail.parenthesized", args: [$0]) } ?? ""
            throw RouterAPIError.authenticationFailed(
                Self.localization.text(
                    "error.auth.finalStatus",
                    args: [baseAddress, authResponse.statusCode, detailSuffix]
                )
            )
        }

        return cookieHeader
    }

    private enum NDW4AuthFailure: Error {
        case protocolFailure
        case rejected(statusCode: Int, detail: String?)
    }

    /**
     * SCRAM-based x-ndw4-interactive handshake from KeeneticOS 5.2 (SHA3-512 + Argon2id).
     * Some 5.2 builds advertise both schemes in `WWW-Authenticate` and reject `x-ndw2-interactive`.
     */
    private func authenticateNDW4(
        endpoint: String,
        baseAddress: String,
        session: URLSession,
        initialCookie: String?
    ) async throws -> String? {
        var cookieHeader = initialCookie
        var nonceUUID = UUID().uuid
        let clientNonce = Data(bytes: &nonceUUID, count: 16).base64EncodedString()

        let (_, phase1Response) = try await request(
            path: endpoint,
            method: "POST",
            body: ["login": username, "nonce": clientNonce],
            extraHeaders: cookieHeader.map { ["Cookie": $0] } ?? [:],
            baseAddress: baseAddress,
            session: session
        )
        if let updatedCookie = parseCookieHeader(from: phase1Response) {
            cookieHeader = updatedCookie
        }

        let challengeData = try parseNDW4Data(from: phase1Response)
        guard phase1Response.statusCode == 401,
              let saltString = challengeData["salt"] as? String,
              let saltData = Data(base64Encoded: saltString),
              saltData.count == 16,
              let serverNonce = challengeData["nonce"] as? String,
              serverNonce.hasPrefix(clientNonce),
              let iterations = Self.ndw4IntValue(challengeData["iter"]), (1...64).contains(iterations),
              let memcost = Self.ndw4IntValue(challengeData["memcost"]), (8...262144).contains(memcost)
        else {
            throw NDW4AuthFailure.protocolFailure
        }

        let saltedKey: Data
        do {
            saltedKey = try NDW4Crypto.argon2id(
                password: Data(password.utf8),
                salt: saltData,
                iterations: iterations,
                memoryKiB: memcost,
                parallelism: 1,
                tagLength: 64
            )
        } catch {
            throw NDW4AuthFailure.protocolFailure
        }

        let clientKey = NDW4Crypto.hmacSHA3_512(key: saltedKey, message: Data("NDW4 Interactive Client Key".utf8))
        let storedKey = NDW4Crypto.sha3_512(clientKey)
        let serverKey = NDW4Crypto.hmacSHA3_512(key: saltedKey, message: Data("NDW4 Interactive Server Key".utf8))

        let authMessage =
            "login1=\(username),nonce1=\(clientNonce);" +
            "iter2=\(iterations),memcost2=\(memcost),nonce2=\(serverNonce),salt2=\(saltString);" +
            "login3=\(username),nonce3=\(serverNonce)"

        let clientProof = Self.xorData(
            clientKey,
            NDW4Crypto.hmacSHA3_512(key: storedKey, message: Data(authMessage.utf8))
        )

        let (_, phase2Response) = try await request(
            path: endpoint,
            method: "POST",
            body: ["login": username, "nonce": serverNonce, "proof": clientProof.base64EncodedString()],
            extraHeaders: cookieHeader.map { ["Cookie": $0] } ?? [:],
            baseAddress: baseAddress,
            session: session
        )
        if let updatedCookie = parseCookieHeader(from: phase2Response) {
            cookieHeader = updatedCookie
        }

        let verifyData = try parseNDW4Data(from: phase2Response)
        guard phase2Response.statusCode == 401,
              let signature = verifyData["signature"] as? String,
              !signature.isEmpty,
              let receivedSignature = Data(base64Encoded: signature)
        else {
            throw NDW4AuthFailure.protocolFailure
        }

        let expectedSignature = NDW4Crypto.hmacSHA3_512(key: serverKey, message: Data(authMessage.utf8))
        guard Self.timingSafeEqual(expectedSignature, receivedSignature) else {
            throw NDW4AuthFailure.rejected(
                statusCode: 401,
                detail: phase2Response.value(forHTTPHeaderField: "X-Detail")
            )
        }

        let finalMessage = "\(authMessage);signature4=\(signature)"
        let signatureProof = Self.xorData(
            clientKey,
            NDW4Crypto.hmacSHA3_512(key: storedKey, message: Data(finalMessage.utf8))
        )

        let (_, phase3Response) = try await request(
            path: endpoint,
            method: "POST",
            body: [
                "login": username,
                "nonce": serverNonce,
                "signature-proof": signatureProof.base64EncodedString(),
            ],
            extraHeaders: cookieHeader.map { ["Cookie": $0] } ?? [:],
            baseAddress: baseAddress,
            session: session
        )
        if let updatedCookie = parseCookieHeader(from: phase3Response) {
            cookieHeader = updatedCookie
        }

        guard phase3Response.statusCode == 200 else {
            throw NDW4AuthFailure.rejected(
                statusCode: phase3Response.statusCode,
                detail: phase3Response.value(forHTTPHeaderField: "X-Detail")
            )
        }

        return cookieHeader
    }

    private func parseNDW4Data(from response: HTTPURLResponse) throws -> [String: Any] {
        guard let raw = response.value(forHTTPHeaderField: "X-NDM-Data"),
              let decoded = Data(base64Encoded: raw.trimmingCharacters(in: .whitespacesAndNewlines), options: .ignoreUnknownCharacters),
              let parsed = try? JSONSerialization.jsonObject(with: decoded),
              let object = parsed as? [String: Any]
        else {
            throw NDW4AuthFailure.protocolFailure
        }

        if let errorValue = object["error"] ?? object["e"], !(errorValue is NSNull) {
            let detail = (errorValue as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (errorValue as? [String: Any]).flatMap { $0["message"] as? String }
                ?? String(describing: errorValue)
            throw NDW4AuthFailure.rejected(statusCode: response.statusCode, detail: detail)
        }

        return object
    }

    private static func ndw4Endpoint(from response: HTTPURLResponse) -> String? {
        var values: [String] = []
        for (key, value) in response.allHeaderFields {
            guard let keyString = key as? String, keyString.lowercased() == "www-authenticate" else { continue }
            if let string = value as? String {
                values.append(string)
            } else if let list = value as? [String] {
                values.append(contentsOf: list)
            }
        }
        if values.isEmpty, let fallback = response.value(forHTTPHeaderField: "WWW-Authenticate") {
            values.append(fallback)
        }

        let combined = values.joined(separator: ", ")
        guard let range = combined.range(of: "x-ndw4-interactive", options: .caseInsensitive) else {
            return nil
        }
        let remainder = combined[range.lowerBound...]
        let chunk = remainder.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? String(remainder)

        if let endpointRange = chunk.range(of: #"endpoint\s*=\s*"([^"]*)""#, options: .regularExpression) {
            let matched = String(chunk[endpointRange])
            if let firstQuote = matched.firstIndex(of: "\""),
               let lastQuote = matched.lastIndex(of: "\""),
               firstQuote != lastQuote
            {
                let endpoint = String(matched[matched.index(after: firstQuote)..<lastQuote])
                if isValidNDW4Endpoint(endpoint) {
                    return endpoint
                }
            }
        }
        return "/auth"
    }

    private static func isValidNDW4Endpoint(_ endpoint: String) -> Bool {
        guard endpoint.range(of: #"^\/(?!\/)[A-Za-z0-9._~\-\/]*$"#, options: .regularExpression) != nil else {
            return false
        }
        return !endpoint.contains("..")
    }

    private static func ndw4IntValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let string = value as? String {
            return Int(string)
        }
        return nil
    }

    private static func xorData(_ lhs: Data, _ rhs: Data) -> Data {
        guard lhs.count == rhs.count else { return Data() }
        var bytes = [UInt8](lhs)
        let other = [UInt8](rhs)
        for i in 0..<bytes.count {
            bytes[i] ^= other[i]
        }
        return Data(bytes)
    }

    private static func timingSafeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        let left = [UInt8](lhs)
        let right = [UInt8](rhs)
        for i in 0..<left.count {
            difference |= left[i] ^ right[i]
        }
        return difference == 0
    }

    private static func makeSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 10
        configuration.httpCookieAcceptPolicy = .always
        configuration.httpShouldSetCookies = true
        configuration.httpCookieStorage = HTTPCookieStorage()
        return configuration
    }

    private func buildURL(path: String, baseAddress: String) throws -> URL {
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(baseAddress)/\(cleanPath)") else {
            throw RouterAPIError.invalidAddress
        }
        return url
    }

    private func request(
        path: String,
        method: String,
        body: [String: Any]? = nil,
        extraHeaders: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        let result = try await request(
            path: path,
            method: method,
            body: body,
            extraHeaders: extraHeaders,
            baseAddress: baseAddress,
            session: session
        )

        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard result.1.statusCode == 401, cleanPath != "auth" else {
            return result
        }

        do {
            try await refreshSessionOnCurrentEndpoint()
        } catch {
            return result
        }

        return try await request(
            path: path,
            method: method,
            body: body,
            extraHeaders: extraHeaders,
            baseAddress: baseAddress,
            session: session
        )
    }

    private func refreshSessionOnCurrentEndpoint() async throws {
        let previousCookie = sessionCookie
        sessionCookie = nil

        let delegate = InsecureRouterTLSDelegate(
            username: username,
            password: password,
            allowsSelfSignedCertificates: allowsSelfSignedCertificates
        )
        let refreshedSession = URLSession(
            configuration: Self.makeSessionConfiguration(),
            delegate: delegate,
            delegateQueue: nil
        )

        do {
            let refreshedCookie = try await authenticate(baseAddress: baseAddress, session: refreshedSession)
            session.invalidateAndCancel()
            session = refreshedSession
            sessionDelegate = delegate
            sessionCookie = refreshedCookie
        } catch {
            sessionCookie = previousCookie
            refreshedSession.invalidateAndCancel()
            throw error
        }
    }

    private func request(
        path: String,
        method: String,
        body: [String: Any]? = nil,
        extraHeaders: [String: String] = [:],
        baseAddress: String,
        session: URLSession
    ) async throws -> (Data, HTTPURLResponse) {
        let url = try buildURL(path: path, baseAddress: baseAddress)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        if let sessionCookie, !sessionCookie.isEmpty {
            request.setValue(sessionCookie, forHTTPHeaderField: "Cookie")
        }

        for (header, value) in extraHeaders where !value.isEmpty {
            request.setValue(value, forHTTPHeaderField: header)
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw RouterAPIError.invalidResponse
            }
            return (data, httpResponse)
        } catch let error as RouterAPIError {
            throw error
        } catch let error as URLError {
            switch error.code {
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                throw RouterAPIError.transport(Self.localization.text("transport.tlsHandshakeFailed"))
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
                throw RouterAPIError.transport(Self.localization.text("transport.couldNotConnect"))
            case .timedOut:
                throw RouterAPIError.transport(Self.localization.text("transport.requestTimedOut"))
            default:
                throw RouterAPIError.transport(error.localizedDescription)
            }
        } catch {
            throw RouterAPIError.transport(error.localizedDescription)
        }
    }

    private func requestJSON(path: String) async throws -> (Any, HTTPURLResponse) {
        let (data, response) = try await request(path: path, method: "GET")

        guard !data.isEmpty else {
            return ([:], response)
        }

        do {
            let json = try JSONSerialization.jsonObject(with: data)
            return (json, response)
        } catch {
            throw RouterAPIError.invalidResponse
        }
    }

    private static func md5Hex(_ input: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func stringValue(_ value: Any?, fallback: String) -> String {
        guard let value else { return fallback }
        if let string = value as? String, !string.isEmpty {
            return string
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        return fallback
    }

    private static func optionalStringValue(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let string = value as? String, !string.isEmpty {
            return string
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    private static func optionalScheduleID(_ value: Any?) -> String? {
        guard let id = value as? String else { return nil }
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func clientIPAddress(_ value: Any?) -> String {
        let ip = stringValue(value, fallback: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if ip.isEmpty || ip == "0.0.0.0" {
            return localization.text("common.notAvailable")
        }
        return ip
    }

    private static func inferOnline(from row: [String: Any], fallbackIP: String) -> Bool {
        if let online = row["online"] as? Bool {
            return online
        }

        if let active = row["active"] as? Bool {
            return active
        }

        let link = stringValue(row["link"], fallback: "").lowercased()
        if link == "up" || link == "online" || link == "connected" {
            return true
        }
        if link == "down" || link == "offline" {
            return false
        }

        if let mws = row["mws"] as? [String: Any] {
            let mwsLink = stringValue(mws["link"], fallback: "").lowercased()
            if mwsLink == "up" || mwsLink == "online" || mwsLink == "connected" {
                return true
            }
            if mwsLink == "down" || mwsLink == "offline" {
                return false
            }
        }
        _ = fallbackIP
        return false
    }

    private func parseCookieHeader(from response: HTTPURLResponse) -> String? {
        // Keenetic /auth returns one session cookie; send it back explicitly to avoid "no session" (HTTP 400).
        guard let raw = response.value(forHTTPHeaderField: "Set-Cookie"),
              !raw.isEmpty
        else {
            return nil
        }

        let firstPart = raw.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true).first
        let cookie = firstPart.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cookie, cookie.contains("=") {
            return cookie
        }
        return nil
    }
}

/**
 * `URLSession` delegate for HTTP auth challenges and local self-signed TLS.
 */
private final class InsecureRouterTLSDelegate: NSObject, URLSessionDelegate {
    private let username: String
    private let password: String
    private let allowsSelfSignedCertificates: Bool

    init(username: String, password: String, allowsSelfSignedCertificates: Bool) {
        self.username = username
        self.password = password
        self.allowsSelfSignedCertificates = allowsSelfSignedCertificates
    }

    /**
     * Handles HTTP Basic/Digest and Server Trust challenges.
     * - Parameters:
     *   - session: Active URLSession instance.
     *   - challenge: Authentication challenge from the server.
     *   - completionHandler: Completion block with the chosen auth strategy.
     */
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod

        if method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest {
            let credential = URLCredential(user: username, password: password, persistence: .forSession)
            completionHandler(.useCredential, credential)
            return
        }

        if method == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust,
           allowsSelfSignedCertificates {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }

        completionHandler(.performDefaultHandling, nil)
    }
}
