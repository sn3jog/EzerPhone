import Foundation

/// Ships the current linphone debug log to our own PBX VM after a call or
/// registration failure, so it can be pulled for debugging without needing
/// the phone physically connected to a Mac. Runs in DEBUG builds only.
enum LogUploadService {
    private static let endpoint = SecretsConfig.serverBase + "/logupload.php"

    // Registration retries can fire every few seconds — without a cooldown
    // a flaky account would flood the server with near-duplicate uploads.
    private static let cooldown: TimeInterval = 120
    private static var lastUploadAt: Date?

    /// A random, anonymous per-install identifier — not the user's device
    /// name — just enough to tell one phone's logs apart from another's.
    private static var installId: String {
        let key = "logUpload.installId"
        if let existing = UserDefaults.standard.string(forKey: key) {
            return existing
        }
        let fresh = UUID().uuidString.prefix(8).lowercased()
        UserDefaults.standard.set(String(fresh), forKey: key)
        return String(fresh)
    }

    static func uploadCurrentLog(reason: String) {
        #if DEBUG
        guard !SecretsConfig.logUploadToken.isEmpty, !SecretsConfig.serverBase.isEmpty else { return }
        if let last = lastUploadAt, Date().timeIntervalSince(last) < cooldown { return }
        guard let path = currentLogPath(),
              let data = FileManager.default.contents(atPath: path),
              !data.isEmpty else { return }
        lastUploadAt = Date()

        var components = URLComponents(string: endpoint)
        components?.queryItems = [
            URLQueryItem(name: "t", value: SecretsConfig.logUploadToken),
            URLQueryItem(name: "device", value: installId),
            URLQueryItem(name: "reason", value: reason)
        ]
        guard let url = components?.url else { return }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = data.suffix(3_000_000)
        URLSession.shared.dataTask(with: request).resume()
        #endif
    }

    /// liblinphone fills `linphone1.log` to its size cap and then continues in `linphone2.log`
    /// and so on; always reading the first file uploaded a log that stopped days earlier.
    private static func currentLogPath() -> String? {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("logs", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files
            .filter { $0.lastPathComponent.hasPrefix("linphone") && $0.pathExtension == "log" }
            .max { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            }?
            .path
    }
}
