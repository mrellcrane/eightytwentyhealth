import Foundation
import Security
import EightyTwentyCore

/// Sends your Health numbers to the claude.ai connector (`server/`), so Claude on
/// claude.ai can read your workouts, steps, exercise minutes, calories and weight.
///
/// The app makes two random secrets on first use and keeps them in the Keychain: the
/// upload token (only this app knows it) and the link secret (in the connector URL you
/// paste into claude.ai). The first upload registers both with the server.
///
/// Logs carry status codes and counts only, never the numbers or the secrets.
@MainActor
@Observable
final class HealthServerService {
    /// From the build (CI looks it up on Cloudflare). Nil: not set up, nothing is sent.
    let host: String?
    private(set) var lastUploadAt: Date?
    private(set) var lastError: String?
    private(set) var isUploading = false

    private static let service = "eightytwenty.healthserver"
    private static let uploadAccount = "uploadToken"
    private static let linkAccount = "linkSecret"
    private static let lastUploadKey = "healthServerLastUpload"
    /// Background refreshes and foregrounds come often; once every 15 minutes is plenty.
    private static let minimumGap: TimeInterval = 15 * 60

    init(bundle: Bundle = .main) {
        let value = (bundle.object(forInfoDictionaryKey: "HealthServerHost") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        host = value.isEmpty || value.hasPrefix("$(") ? nil : value
        lastUploadAt = UserDefaults.standard.object(forKey: Self.lastUploadKey) as? Date
    }

    var isConfigured: Bool { host != nil }

    /// What you paste into claude.ai. Only once the server has it (after an upload).
    var connectorURL: URL? {
        guard let host, lastUploadAt != nil, let link = Self.secret(Self.linkAccount) else { return nil }
        return URL(string: "https://\(host)/mcp/\(link)")
    }

    /// Whether an upload would go out now: set up, not already sending, and not sent in
    /// the last 15 minutes (unless forced).
    func isDue(force: Bool = false) -> Bool {
        guard isConfigured, !isUploading else { return false }
        if !force, let lastUploadAt, Date().timeIntervalSince(lastUploadAt) < Self.minimumGap { return false }
        return true
    }

    func upload(_ payload: HealthExport) async {
        guard let host, !isUploading, let url = URL(string: "https://\(host)/ingest") else { return }
        // Unreadable before the first unlock after a restart. Sending a fresh token then
        // would register it and lock out the real one, so wait for next time.
        guard let token = Self.secret(Self.uploadAccount), let link = Self.secret(Self.linkAccount) else {
            Log.sync.warning("Health server upload skipped: Keychain not readable")
            return
        }
        isUploading = true
        defer { isUploading = false }

        do {
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(link, forHTTPHeaderField: "X-MCP-Secret")
            request.httpBody = try payload.encoded()
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200:
                lastUploadAt = .now
                UserDefaults.standard.set(lastUploadAt, forKey: Self.lastUploadKey)
                lastError = nil
                Log.sync.info("Health server upload: \(payload.days.count) days, \(payload.workouts.count) workouts")
            case 403:
                lastError = "The server belongs to another install of the app. Reset it: GitHub > Actions > Health server > Run workflow, with Reset ticked."
                Log.sync.error("Health server upload refused (403): registered to another install")
            default:
                lastError = "The server answered \(status)."
                Log.sync.error("Health server upload failed: HTTP \(status)")
            }
        } catch {
            lastError = error.localizedDescription
            Log.sync.warning("Health server upload failed: \(error.localizedDescription)")
        }
    }

    /// A new connector link; the old one stops working with the next upload. For when
    /// the link got out.
    func replaceLink() {
        Keychain.set(Self.randomSecret(), for: Self.linkAccount, service: Self.service)
        Log.sync.info("Health server: new connector link")
    }

    // MARK: Secrets

    /// Made on first use and kept in the Keychain (this device only, readable in the background).
    /// Nil if the Keychain can't store it right now.
    private static func secret(_ account: String) -> String? {
        if let data = Keychain.data(for: account, service: service), !data.isEmpty {
            return String(decoding: data, as: UTF8.self)
        }
        let fresh = randomSecret()
        guard Keychain.set(fresh, for: account, service: service),
              Keychain.data(for: account, service: service) == fresh else { return nil }
        return String(decoding: fresh, as: UTF8.self)
    }

    /// 32 random bytes, base64url: 43 characters, safe in a URL path.
    private static func randomSecret() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let text = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return Data(text.utf8)
    }
}
