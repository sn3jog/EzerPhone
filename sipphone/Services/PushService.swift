import Foundation
import PushKit
import CryptoKit

/// VoIP push: wakes the app for a call while it is in the background, where iOS has dropped the SIP
/// connection. The server side is described in ops/server/PUSH.md (token store, APNs, dialplan wait).
///
/// Flow: PushKit gives a token -> with a push gateway (`SecretsConfig.pushGateway`) the token goes to the gateway,
/// which answers with an opaque id and secret; the PBX gets only those (never the device token), together with the
/// number and SIP password (`POST <account.helperBase>/push.php`). Without a gateway the token itself goes to the PBX.
/// -> a call to the number makes the PBX ask the gateway (or APNs) for a push -> the push has to be reported to
/// CallKit at once (iOS kills apps that don't) while the app re-registers, and the INVITE that follows is attached
/// to that same CallKit call (`CallKitManager.reportIncomingCall`).
///
/// Needs the Push Notifications capability: the Release configuration signs with `sipphone.entitlements`
/// (aps-environment). Free Personal Team signing can't have it, so Debug builds carry no entitlement and
/// simply never receive a token.
final class PushService: NSObject, PKPushRegistryDelegate {
    static let shared = PushService()

    private var registry: PKPushRegistry?
    private let tokenKey = "push.voipToken"
    private let syncedKey = "push.synced.v1"       // account id -> fingerprint of what the server was last told
    private let gatewayKey = "push.gateway.v1"     // what the gateway gave this install: url, id, secret, token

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

    private func fingerprint(_ account: SipAccount, password: String, credential: String) -> String {
        let data = Data("\(account.username)|\(password)|\(credential)|\(environment)".utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Sends the token for every enabled account on our server when it changed, and withdraws it for
    /// accounts that were switched off or removed. Cheap to call often.
    @MainActor
    func syncAll() async {
        guard let token else { return }
        // With a gateway the PBX is told the gateway's id and secret instead of the device token.
        var fields: [String: String] = ["token": token, "env": environment]
        var credential = token
        if let gateway = gatewayURL {
            guard let granted = await gatewayCredentials(base: gateway, token: token) else { return }
            fields = ["gw": gateway, "id": granted.id, "secret": granted.secret]
            credential = gateway + granted.id + granted.secret
        }
        let settings = SipSettings.shared
        var synced = UserDefaults.standard.dictionary(forKey: syncedKey) as? [String: String] ?? [:]
        let ours = accountsOnOurServer()

        for account in ours {
            let id = account.id.uuidString
            let password = settings.password(for: account.id)
            if account.enabled && account.isValid && !password.isEmpty {
                let print = fingerprint(account, password: password, credential: credential)
                if synced[id] == print { continue }
                if await send(base: account.helperBase, username: account.username, password: password, fields: fields) { synced[id] = print }
            } else if synced[id] != nil, !password.isEmpty {
                if await send(base: account.helperBase, username: account.username, password: password, fields: ["token": ""]) { synced[id] = nil }
            }
        }
        UserDefaults.standard.set(synced, forKey: syncedKey)
    }

    /// Call before an account's secrets are deleted, so the server stops waking this phone for it.
    func forget(account: SipAccount, password: String) {
        let accountId = account.id
        guard !password.isEmpty, !account.helperBase.isEmpty else { return }
        Task {
            if await send(base: account.helperBase, username: account.username, password: password, fields: ["token": ""]) {
                var synced = UserDefaults.standard.dictionary(forKey: syncedKey) as? [String: String] ?? [:]
                synced[accountId.uuidString] = nil
                UserDefaults.standard.set(synced, forKey: syncedKey)
            }
        }
    }

    /// The gateway's base URL, if the build has one (https only).
    private var gatewayURL: String? {
        guard let c = URLComponents(string: SecretsConfig.pushGateway), c.scheme == "https", let host = c.host, !host.isEmpty else { return nil }
        return "https://" + host + (c.port.map { ":\($0)" } ?? "")
    }

    /// Registers (or, after a token change, updates) this install at the gateway; the id and secret stay the same
    /// for the life of the install, so PBXes already told about them keep working.
    private func gatewayCredentials(base: String, token: String) async -> (id: String, secret: String)? {
        var saved = UserDefaults.standard.dictionary(forKey: gatewayKey) as? [String: String] ?? [:]
        if saved["url"] == base, saved["token"] == token, saved["env"] == environment,
           let id = saved["id"], let secret = saved["secret"] {
            return (id, secret)
        }
        var body: [String: String] = ["token": token, "env": environment]
        if saved["url"] == base, let id = saved["id"], let secret = saved["secret"] {
            body["id"] = id
            body["secret"] = secret
        }
        guard let url = URL(string: base + "/v1/register") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = reply["id"] as? String, let secret = reply["secret"] as? String else {
            if body["id"] != nil { UserDefaults.standard.removeObject(forKey: gatewayKey) }   // refused: start over next time
            return nil
        }
        saved = ["url": base, "id": id, "secret": secret, "token": token, "env": environment]
        UserDefaults.standard.set(saved, forKey: gatewayKey)
        return (id, secret)
    }

    private func send(base: String, username: String, password: String, fields: [String: String]) async -> Bool {
        guard let url = URL(string: base + "/push.php") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: fields.merging(["u": username, "p": password]) { a, _ in a })
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }
}
