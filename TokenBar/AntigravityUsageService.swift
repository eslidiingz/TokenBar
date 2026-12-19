import Foundation

/// Reads Antigravity (Google's agentic IDE / Gemini Code Assist) usage from the
/// language-server daemon the running app already exposes on localhost, rather
/// than calling Google directly.
///
/// Why the daemon and not the cloud endpoint: the quota RPC only accepts a token
/// minted by the Antigravity OAuth client, and that token lives inside the app —
/// it is not written to the Keychain in a form a second process can refresh. The
/// app's own `agy` language server, however, listens on 127.0.0.1 and answers
/// `RetrieveUserQuotaSummary` using the live session, so TokenBar just asks it.
///
/// The trade-off: usage is available only while Antigravity is running, which is
/// when the daemon exists. With the app closed there is no live session to read.
///
/// NOTE: this local RPC is internal and undocumented and may change without
/// notice.
final class AntigravityUsageService {

    /// The IDE writes one `hub_<pid>.json` per language-server instance here,
    /// carrying the loopback port and the CSRF token needed to talk to it.
    private static let daemonDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".gemini/antigravity/daemon")

    /// The `gemini` login file: the cheap "has this Mac ever used Google's
    /// coding tools?" check that decides whether Antigravity is shown at all.
    private static let geminiLoginFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".gemini/oauth_creds.json")

    private static let rpcPath =
        "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"

    /// The group whose buckets are surfaced: Antigravity's own Gemini models,
    /// matching what the app's own usage panel shows. Buckets are keyed
    /// `gemini-5h`, `gemini-weekly`, so the prefix picks the group out.
    private static let geminiBucketPrefix = "gemini-"

    static var isConfigured: Bool {
        FileManager.default.fileExists(atPath: geminiLoginFile.path)
    }

    /// One running language server: the loopback port and the token that
    /// authorises a call to it.
    private struct Daemon: Decodable {
        let pid: Int32
        let httpPort: Int
        let csrfToken: String
    }

    func fetchUsage() async throws -> ProviderUsage {
        guard let daemon = Self.liveDaemon() else {
            throw AntigravityUsageServiceError.daemonNotRunning
        }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(daemon.httpPort)\(Self.rpcPath)")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "connect-protocol-version")
        request.setValue(daemon.csrfToken, forHTTPHeaderField: "x-antigravity-csrf-token")
        request.httpBody = Data("{}".utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            // The daemon died between discovery and the call (app quit).
            throw AntigravityUsageServiceError.daemonNotRunning
        }

        guard let http = response as? HTTPURLResponse else {
            throw AntigravityUsageServiceError.httpError(statusCode: -1, body: "Not an HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw AntigravityUsageServiceError.httpError(
                statusCode: http.statusCode,
                body: String(data: data, encoding: .utf8) ?? ""
            )
        }

        do {
            let decoded = try JSONDecoder().decode(AntigravityQuotaResponse.self, from: data)
            return .loaded(
                .antigravity,
                planName: nil,
                windows: decoded.displayWindows(preferringGroupPrefixed: Self.geminiBucketPrefix)
            )
        } catch {
            throw AntigravityUsageServiceError.decodingFailed(error)
        }
    }

    // MARK: - Daemon discovery

    /// The most recently started language server whose process is still alive.
    /// Stale `hub_*.json` files from crashed or quit instances are skipped by
    /// probing the pid, so a dead port is never dialled.
    private static func liveDaemon() -> Daemon? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: daemonDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return nil }

        let hubs = files
            .filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
            .sorted { modified($0) > modified($1) }

        for hub in hubs {
            guard let data = try? Data(contentsOf: hub),
                  let daemon = try? JSONDecoder().decode(Daemon.self, from: data) else { continue }
            // kill(pid, 0) tests for the process without signalling it.
            if kill(daemon.pid, 0) == 0 {
                return daemon
            }
        }
        return nil
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate ?? .distantPast
    }
}
