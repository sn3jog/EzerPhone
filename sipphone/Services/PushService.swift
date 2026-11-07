import Foundation
import PushKit
import CryptoKit

/// VoIP push: wakes the app for a call while it is in the background, where iOS has dropped the SIP
/// connection. The server side is described in ops/server/PUSH.md (token store, APNs, dialplan wait).
///
/// Flow: PushKit gives a token -> it is sent to the PBX together with the number and SIP password
/// (`POST <account.helperBase>/push.php`) -> a call to the number makes the PBX send a push -> the push has to be
/// reported to CallKit at once (iOS kills apps that don't) while the app re-registers, and the INVITE that
/// follows is attached to that same CallKit call (`CallKitManager.reportIncomingCall`).
///
/// Needs the Push Notifications capability: the Release configuration signs with `sipphone.entitlements`
/// (aps-environment). Free Personal Team signing can't have it, so Debug builds carry no entitlement and
/// simply never receive a token.
final class PushService: NSObject, PKPushRegistryDelegate {
    static let shared = PushService()

    private var registry: PKPushRegistry?
    private let tokenKey = "push.voipToken"
    private let syncedKey = "push.synced.v1"       // account id -> fingerprint of what the server was last told

    private var token: String? {
        get { UserDefaults.standard.string(forKey: tokenKey) }
        set { UserDefaults.standard.set(newValue, forKey: tokenKey) }
    }

    #if DEBUG
    private let environment = "sandbox"
    #else
    private let environment = "production"
    #endif

    /// Call once, early (the app can be launched in the background by a push).
    func start() {
        guard registry == nil else { return }
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        self.registry = registry
    }

    // MARK: - PKPushRegistryDelegate

    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        guard type == .voIP else { return }
        token = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in await self.syncAll() }
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        token = nil
    }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType, completion: @escaping () -> Void) {
        guard type == .voIP else { completion(); return }
        let caller = payload.dictionaryPayload["caller"] as? String ?? ""
        // Must be reported before returning, whatever else happens.
        CallKitManager.shared.reportPushCall(caller: caller)
        Task { @MainActor in AppCoordinator.shared.wakeForPush() }
        completion()
    }

    // MARK: - Telling the server

    /// Only accounts that have a helper service (set up from a link, or on the build's own PBX) take
    /// part; other providers never see the token.
    private func accountsOnOurServer() -> [SipAccount] {
        SipSettings.shared.accounts.filter { !$0.helperBase.isEmpty }
    }

    private func fingerprint(_ account: SipAccount, password: String, token: String) -> String {
        let data = Data("\(account.username)|\(password)|\(token)|\(environment)".utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Sends the token for every enabled account on our server when it changed, and withdraws it for
    /// accounts that were switched off or removed. Cheap to call often.
    @MainActor
    func syncAll() async {
        guard let token else { return }
        let settings = SipSettings.shared
        var synced = UserDefaults.standard.dictionary(forKey: syncedKey) as? [String: String] ?? [:]
        let ours = accountsOnOurServer()

        for account in ours {
            let id = account.id.uuidString
            let password = settings.password(for: account.id)
            if account.enabled && account.isValid && !password.isEmpty {
                let print = fingerprint(account, password: password, token: token)
                if synced[id] == print { continue }
                if await send(base: account.helperBase, username: account.username, password: password, token: token) { synced[id] = print }
            } else if synced[id] != nil, !password.isEmpty {
                if await send(base: account.helperBase, username: account.username, password: password, token: "") { synced[id] = nil }
            }
        }
        UserDefaults.standard.set(synced, forKey: syncedKey)
    }

    /// Call before an account's secrets are deleted, so the server stops waking this phone for it.
    func forget(account: SipAccount, password: String) {
        let accountId = account.id
        guard !password.isEmpty, !account.helperBase.isEmpty else { return }
        Task {
            if await send(base: account.helperBase, username: account.username, password: password, token: "") {
                var synced = UserDefaults.standard.dictionary(forKey: syncedKey) as? [String: String] ?? [:]
                synced[accountId.uuidString] = nil
                UserDefaults.standard.set(synced, forKey: syncedKey)
            }
        }
    }

    private func send(base: String, username: String, password: String, token: String) async -> Bool {
        guard let url = URL(string: base + "/push.php") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "u": username, "p": password, "token": token, "env": environment
        ])
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }
}
