//
//  AnisetteProvider.swift
//  SideStore
//
//  SideInstaller 1.6.1 exact Auto anisette parity.
//  candidates() / macADIOrder / library() match
//  FrizzleM/SideInstaller ios-app/AnisetteServers.swift
//

import Foundation
import SideSign

enum AnisetteProvider {

    private final class ServerAttemptState: @unchecked Sendable {
        private let lock = NSLock()
        private var address: String?

        func set(_ address: String) {
            lock.lock()
            defer { lock.unlock() }
            self.address = address
        }

        func get() -> String? {
            lock.lock()
            defer { lock.unlock() }
            return address
        }
    }

    private actor OperationGate {
        private var occupied = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func acquire() async {
            if !occupied {
                occupied = true
                return
            }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func release() {
            if let next = waiters.first {
                waiters.removeFirst()
                next.resume()
            } else {
                occupied = false
            }
        }
    }

    private static let operationGate = OperationGate()
    private static let serverAttemptState = ServerAttemptState()

    @TaskLocal
    private static var isExclusiveOperation = false

    static func withExclusiveOperation<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        if isExclusiveOperation {
            return try await operation()
        }

        await operationGate.acquire()
        do {
            let result = try await $isExclusiveOperation.withValue(true) {
                try await operation()
            }
            await operationGate.release()
            return result
        } catch {
            await operationGate.release()
            throw error
        }
    }

    // MARK: - SideInstaller ADI library classification (exact)

    enum ADILibrary {
        case mac, windows, android
    }

    /// SideInstaller `macADIOrder` — Auto tries these hosts first.
    static let macADIOrder: [String] = [
        "new.ani.sidestore.io",
        "mac-ani.jkcoxson.com",
        "ani.iloader.app",
        "ani3.stikstore.app",
        "ani.jkcoxson.com",
        "ani2.stikstore.app",
    ]
    static let macADIHosts: Set<String> = Set(macADIOrder)
    static let windowsADIHosts: Set<String> = ["win.ani.sidestore.io"]

    /// SideInstaller `MAC_CLIENT_INFO` (grandslam.rs) — current Mac, not server's 10.12.
    // Apple currently returns HTTP 503 when GrandSlam receives the `macOS;`
    // spelling in X-Mme-Client-Info. Keep the legacy `Mac OS X;` spelling
    // until Apple accepts the newer form again.
    static let macClientInfo = "<MacBookPro17,1> <Mac OS X;27.2.1;26B131> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    static let macUserAgent  = "akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0"

    /// SideInstaller `AnisetteServer.fallback`
    static let fallbackServerURL = "https://new.ani.sidestore.io"

    /// SideInstaller Auto default (Engine.anisetteAuto defaults to true)
    static var isAutoEnabled: Bool {
        if UserDefaults.standard.object(forKey: "anisetteServerAuto") == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: "anisetteServerAuto")
    }

    static func setAutoEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "anisetteServerAuto")
        if enabled {
            UserDefaults.standard.useOnDeviceAnisette = false
            // Auto tries multiple servers — allow rotation across Mac candidates
            UserDefaults.standard.disableAnisetteRotation = false
            if UserDefaults.standard.menuAnisetteURL.isEmpty {
                UserDefaults.standard.menuAnisetteURL = fallbackServerURL
            }
        }
    }

    static func normalized(_ address: String) -> String {
        var a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while a.hasSuffix("/") { a.removeLast() }
        return a.lowercased()
    }

    /// SideInstaller `library(of:in:)`
    static func library(of address: String, serverNames: [String: String] = [:]) -> ADILibrary {
        let key = normalized(address)
        if let host = URL(string: key)?.host?.lowercased() {
            if macADIHosts.contains(host) { return .mac }
            if windowsADIHosts.contains(host) { return .windows }
        }
        let name = (serverNames[key] ?? "").lowercased()
        if name.contains("mac adi") { return .mac }
        if name.contains("windows") { return .windows }
        return .android
    }

    /// SideInstaller `AnisetteServer.candidates(pick:servers:failing:)` — exact algorithm.
    static func candidates(pick: String, servers: [String], serverNames: [String: String] = [:], failing: Set<String> = []) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        func add(_ group: [String]) {
            var failed: [String] = []
            for address in group {
                let a = address.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !a.isEmpty, seen.insert(normalized(a)).inserted else { continue }
                if failing.contains(normalized(a)) {
                    failed.append(a)
                } else {
                    out.append(a)
                }
            }
            out += failed
        }
        let addresses = servers
        let macServers = addresses.filter { library(of: $0, serverNames: serverNames) == .mac }
        let mac = macADIOrder.compactMap { host in
            macServers.first { URL(string: normalized($0))?.host?.lowercased() == host }
        } + macServers
        let windows = addresses.filter { library(of: $0, serverNames: serverNames) == .windows }
        switch library(of: pick, serverNames: serverNames) {
        case .mac:     add([pick] + mac)
        case .windows: add([pick] + windows)
        case .android: add([pick])  // alone — Android ends in -80046 for new login
        }
        add(mac)
        add(windows)
        return out
    }

    // MARK: - RecentFailures (SideInstaller, 12h window)

    enum RecentFailures {
        static let key = "anisetteServerFailures"
        static let window: TimeInterval = 12 * 60 * 60

        static func addresses(now: Date = Date()) -> Set<String> {
            Set(stored().filter { now.timeIntervalSince1970 - $0.value < window }.keys)
        }

        static func record(_ address: String, error: String, now: Date = Date()) {
            let e = error.lowercased()
            // Only hold back real anisette-server faults
            guard e.contains("anisette") || e.contains("timeout") || e.contains("timed out")
                || e.contains("502") || e.contains("503") || e.contains("-80045") || e.contains("-80046")
                || e.contains("-29004") || e.contains("environment mismatch") else { return }
            var failures = stored().filter { now.timeIntervalSince1970 - $0.value < window }
            failures[normalized(address)] = now.timeIntervalSince1970
            UserDefaults.standard.set(failures, forKey: key)
        }

        static func clear(_ address: String) {
            var failures = stored()
            guard failures.removeValue(forKey: normalized(address)) != nil else { return }
            UserDefaults.standard.set(failures, forKey: key)
        }

        private static func stored() -> [String: Double] {
            UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        }
    }

    // MARK: - Fetch

    static func fetch(handler: AnisetteServerHandler? = nil, forceServerRotation: Bool = false) async throws -> ALTAnisetteData {
        // SideInstaller post-install parity for SideStore: ODA always off
        if UserDefaults.standard.useOnDeviceAnisette {
            debugLog("[AnisetteProvider] On-device anisette forced off (SideInstaller 1.6.1)")
            UserDefaults.standard.useOnDeviceAnisette = false
        }

        // One-time purge so Mac ADI can create a fresh identity
        let migKey = "AnisetteMacADI.purgeAdi.identityConsistency.v2"
        if !UserDefaults.standard.bool(forKey: migKey) {
            clearAnisetteIdentity()
            UserDefaults.standard.set(true, forKey: migKey)
            debugLog("[AnisetteProvider] Purged stored adi.pb for Mac ADI re-provision")
        }

        // Default Auto ON only once — never rewrite the user's picked server.
        if UserDefaults.standard.object(forKey: "anisetteServerAuto") == nil {
            UserDefaults.standard.set(true, forKey: "anisetteServerAuto")
        }
        // Only fill an empty URL; do not force jkcoxson over a manual pick.
        if UserDefaults.standard.menuAnisetteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            UserDefaults.standard.menuAnisetteURL = fallbackServerURL
        }

        debugLog("[AnisetteProvider] Fetching anisette (SideInstaller Auto=\(isAutoEnabled))...")
        return try await fetchRemote(handler: handler, forceServerRotation: forceServerRotation)
    }

    /// Always report SideInstaller current Mac (not server's macOS 10.12).
    /// SideInstaller `client_info_to_use` (remote_v3/mod.rs) — exact.
    /// empty/Android → Windows; Mac &lt; 10.13 → CURRENT_MAC; else advertised.
    /// Fixes -80046 after the verification code.
    static func clientInfoToUse(advertisedClientInfo: String?, advertisedUserAgent: String?) -> (clientInfo: String, userAgent: String) {
        let advertised = (advertisedClientInfo ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let windows = "<PC> <Windows;6.2(0,0);9200> <com.apple.AuthKit/1 (com.apple.iTunes/12.12.4.1)>"
        let currentMac = macClientInfo
        let currentMacUA = macUserAgent
        let akdUA = "akd/1.0 CFNetwork/808.1.4"
        // Apple currently rejects the newer `macOS;` spelling at GrandSlam
        // with HTTP 503. Normalize server-advertised modern Mac identities too.
        let appleCompatibleAdvertised = advertised.replacingOccurrences(of: "macOS;", with: "Mac OS X;")
        // Stock anisette-v3 / omnisette clients = Android ADI → Windows
        let stock = advertised.hasPrefix("<MacBookPro13,2> <macOS;13.1;22C65>")
            || advertised.hasPrefix("<MacBookPro15,1> <Mac OS X;10.15.2;19C57>")
        if advertised.isEmpty || advertised.contains("<Android;") || stock {
            return (windows, akdUA)
        }
        // mac_version < (10, 13) — servers name 10.12.6
        if advertised.contains("10.12") || advertised.contains("Mac OS X;10.11") || advertised.contains("Mac OS X;10.10") {
            return (currentMac, currentMacUA)
        }
        if advertised.hasPrefix("<Mac") {
            return (currentMac, currentMacUA)
        }
        let ua = (advertisedUserAgent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (appleCompatibleAdvertised, ua.isEmpty ? akdUA : ua)
    }

    private static func fetchServerClientInfo(from serverURL: URL) async -> (clientInfo: String?, userAgent: String?, statusCode: Int?) {
        guard var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false) else {
            return (nil, nil, nil)
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/v3/get_headers") {
            path = String(path.dropLast("/v3/get_headers".count))
        }
        components.path = path + "/v3/client_info"
        components.query = nil
        guard let url = components.url else { return (nil, nil, nil) }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return (nil, nil, nil)
            }
            guard (200...299).contains(http.statusCode) else {
                return (nil, nil, http.statusCode)
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return (nil, nil, http.statusCode)
            }
            let ci = json["client_info"] as? String
            let ua = json["user_agent"] as? String
            debugLog("[AnisetteProvider] Server client_info: \(ci ?? "nil"), ua: \(ua ?? "nil")")
            return (ci, ua, http.statusCode)
        } catch {
            debugLog("[AnisetteProvider] /v3/client_info failed: \(error)")
            return (nil, nil, nil)
        }
    }

    private static func fetchRemote(handler: AnisetteServerHandler? = nil, forceServerRotation: Bool = false) async throws -> ALTAnisetteData {
        let items = await AnisetteServersManager.shared.loadLocalServers()
        var serverUrlStrings = items.filter { !$0.isHidden }.map(\.address)
        var serverNames: [String: String] = [:]
        for item in items {
            serverNames[normalized(item.address)] = item.name
        }

        // Ensure SideInstaller Mac extras exist even if community list omits them
        let extras = [
            ("SideStore (New)", "https://new.ani.sidestore.io"),
            ("jkcoxson (Mac ADI)", "https://mac-ani.jkcoxson.com"),
            ("iLoader (Mac ADI)", "https://ani.iloader.app"),
            ("StikStore (Mac ADI)", "https://ani3.stikstore.app"),
            ("StikStore 2 (Mac ADI)", "https://ani2.stikstore.app"),
        ]
        for (name, addr) in extras {
            if !serverUrlStrings.contains(where: { normalized($0) == normalized(addr) }) {
                serverUrlStrings.append(addr)
                serverNames[normalized(addr)] = name
            }
        }

        guard !serverUrlStrings.isEmpty else {
            throw AnisetteError.noServersConfigured
        }

        let pick = UserDefaults.standard.menuAnisetteURL.isEmpty
            ? fallbackServerURL
            : UserDefaults.standard.menuAnisetteURL
        let preserveManualSelection = forceServerRotation && !isAutoEnabled

        // SideInstaller Auto ON → candidates(); OFF → only the pick, unless
        // GrandSlam recovery explicitly requests the same rotation ordering.
        let orderedStrings: [String]
        if isAutoEnabled || forceServerRotation {
            if forceServerRotation {
                debugLog("[AnisetteProvider] Forced recovery rotation active")
            }
            orderedStrings = candidates(
                pick: pick,
                servers: serverUrlStrings,
                serverNames: serverNames,
                failing: RecentFailures.addresses()
            )
            // Auto mode tries the candidate list (rotation on for failover)
            if !preserveManualSelection {
                UserDefaults.standard.disableAnisetteRotation = false
            }
        } else {
            // Manual pick only — respect the server the user selected in Settings
            orderedStrings = [pick]
            debugLog("[AnisetteProvider] Auto OFF — using only selected server: \(pick)")
        }

        let ordered = orderedStrings.compactMap { URL(string: $0) }
        guard !ordered.isEmpty else {
            throw AnisetteError.noServersConfigured
        }

        debugLog("[AnisetteProvider] Auto=\(isAutoEnabled) ordered=\(ordered.map { $0.host ?? $0.absoluteString })")
        let provider = SideSign.AnisetteDataManager.shared
        let identifier = await AnisetteConfigManager.shared.resolveDeviceIdentifier()

        var existingBlob = AnisetteConfigManager.shared.anisetteAdiBlob.flatMap { Data(base64Encoded: $0) }
        var lastError: Error?
        var isFirstAttempt = true

        for server in ordered {
            serverAttemptState.set(server.absoluteString)
            do {
                if !isFirstAttempt {
                    // An adi.pb is provisioned for the preceding server's
                    // identity. A failover must provision a fresh identity.
                    existingBlob = nil
                    clearAnisetteIdentity()
                }
                isFirstAttempt = false
                let advertised = await fetchServerClientInfo(from: server)
                let advertisedClientInfo = advertised.clientInfo?.trimmingCharacters(in: .whitespacesAndNewlines)
                let isLegacyServer = advertised.statusCode.map { [404, 405, 501].contains($0) } ?? false
                guard isLegacyServer || (advertisedClientInfo?.isEmpty == false) else {
                    let error = SideSign.AnisetteError.badServerResponse(
                        statusCode: -1,
                        payload: "Anisette server did not provide /v3/client_info"
                    )
                    let status = advertised.statusCode.map(String.init) ?? "network"
                    RecentFailures.record(server.absoluteString, error: "anisette client_info unavailable (HTTP \(status))")
                    lastError = error
                    existingBlob = nil
                    continue
                }

                if isLegacyServer {
                    debugLog("[AnisetteProvider] Server \(server.absoluteString) has no v3 client-info; trying legacy v1")
                    // Legacy v1 does not establish a server-scoped ADI
                    // identity. Do not carry a previous v3 identity forward.
                    existingBlob = nil
                    clearAnisetteIdentity()
                }
                let resolved = clientInfoToUse(
                    advertisedClientInfo: advertised.clientInfo,
                    advertisedUserAgent: advertised.userAgent
                )
                debugLog("[AnisetteProvider] Using clientInfo=\(resolved.clientInfo) ua=\(resolved.userAgent) server=\(server.absoluteString)")

                var headers = await AnisetteConfigManager.shared.makeRequestHeaders()
                headers.clientInfo = resolved.clientInfo
                headers.userAgent = resolved.userAgent

                var gsConfig = await SideSignConfigManager.shared.loadConfig()
                gsConfig.grandSlam.userAgent = resolved.userAgent
                gsConfig.appleAuth.userAgent = resolved.userAgent
                DeveloperPortal.shared.customHeaders = gsConfig

                var retriedWithFreshIdentity = false
                while true {
                    let attemptedBlob = existingBlob
                    do {
                        let (anisetteData, newAdiBlob) = try await provider.fetchAnisetteData(
                            mode: .remote(server: server),
                            identifier: identifier,
                            existingAdiBlob: attemptedBlob,
                            headers: headers,
                            onError: { error in
                                let message = "\(error)"
                                RecentFailures.record(server.absoluteString, error: message)
                                let lower = message.lowercased()
                                if lower.contains("-45061") || lower.contains("not provisioned") || lower.contains("-80045")
                                    || lower.contains("-80046") || lower.contains("503") || lower.contains("could not connect") {
                                    debugLog("[AnisetteProvider] ADI/auth error — purging adi.pb and remote cache")
                                    clearAnisetteIdentity()
                                }
                                return false
                            }
                        )

                        if let freshBlob = newAdiBlob {
                            AnisetteConfigManager.shared.anisetteAdiBlob = freshBlob.base64EncodedString()
                        }
                        if !preserveManualSelection {
                            UserDefaults.standard.menuAnisetteURL = server.absoluteString
                        }
                        RecentFailures.clear(server.absoluteString)
                        debugLog("[AnisetteProvider] Successfully fetched Anisette data from \(server.absoluteString)")

                        var data = anisetteData
                        data.clientInfo = resolved.clientInfo
                        data.userAgent = resolved.userAgent
                        return data
                    } catch {
                        let lower = "\(error)".lowercased()
                        let staleIdentity = attemptedBlob?.isEmpty == false
                            && (lower.contains("-45061") || lower.contains("not provisioned")
                                || lower.contains("-80045") || lower.contains("-80046"))
                        guard staleIdentity && !retriedWithFreshIdentity else {
                            throw error
                        }

                        retriedWithFreshIdentity = true
                        existingBlob = nil
                        clearAnisetteIdentity()
                        debugLog("[AnisetteProvider] Retrying \(server.absoluteString) with a fresh ADI identity")
                    }
                }
            } catch {
                lastError = error
                existingBlob = nil
                AnisetteDataManager.shared.clearCache()

                if let anisetteError = error as? SideSign.AnisetteError,
                   case .outdatedV1Server(let serverURL, _) = anisetteError,
                   let handler = handler {
                    let shouldContinue = try await handler.warnOutdatedAnisetteServer()
                    if shouldContinue {
                        UserDefaults.standard.defaultServerURL = serverURL.absoluteString
                    } else {
                        throw error
                    }
                }
                debugLog("[AnisetteProvider] Server \(server.absoluteString) failed: \(error)")
            }
        }

        throw lastError ?? AnisetteError.allServersFailed
    }

    private static func clearAnisetteIdentity(rotateIdentifier: Bool = false) {
        AnisetteConfigManager.shared.anisetteAdiBlob = nil
        AnisetteDataManager.shared.clearCache()
        if rotateIdentifier {
            AnisetteConfigManager.shared.anisetteIdentifier = nil
        }
    }

    static func recordCurrentServerFailure(_ error: String, rotateIdentifier: Bool = false) {
        let server = serverAttemptState.get() ?? UserDefaults.standard.menuAnisetteURL
        if !server.isEmpty {
            RecentFailures.record(server, error: error)
        }
        clearAnisetteIdentity(rotateIdentifier: rotateIdentifier)
    }
}
