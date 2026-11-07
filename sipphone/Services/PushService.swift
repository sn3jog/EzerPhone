import Foundation
import Combine
import CryptoKit
import PushKit
import UIKit

/// VoIP push: wakes the app for an incoming call when iOS has suspended it and its SIP
/// connection is gone. The phone's token goes to the push gateway named in each account;
/// the gateway sends the push when that account's PBX asks it to.
final class PushService: NSObject, ObservableObject {
    static let shared = PushService()

    @Published private(set) var voipToken: String?

    private let registry = PKPushRegistry(queue: .main)
    private let recordsKey = "push.registrations.v1"

    /// What a gateway has already accepted, so an unchanged account isn't sent again.
    private struct Record: Codable, Equatable {
        var url: String
        var username: String
        var domain: String
        var voipToken: String
        var secretHash: String
    }

    private var records: [String: Record] {
        get {
            guard let data = UserDefaults.standard.data(forKey: recordsKey) else { return [:] }
            return (try? JSONDecoder().decode([String: Record].self, from: data)) ?? [:]
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: recordsKey)
        }
    }

    private var deviceId: String {
        let key = "push.deviceId"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }

    /// App Store and TestFlight builds carry no development provisioning profile; a gateway
    /// needs to know, because their tokens belong to different APNs servers.
    private var environment: String {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let data = FileManager.default.contents(atPath: path) else { return "production" }
        let profile = String(decoding: data, as: UTF8.self)
        return profile.range(of: "<key>aps-environment</key>\\s*<string>development</string>", options: .regularExpression) != nil
            ? "sandbox" : "production"
    }

    func start() {
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
    }

    // MARK: - Gateway

    /// Brings every gateway in line with the accounts: registers those with push on, and
    /// withdraws those switched off. A failure stays unrecorded and is retried next time.
    func syncRegistrations() {
        // PushKit delivers the token shortly after launch. Until then nothing can be compared,
        // and treating "no token yet" as "push is off" would withdraw every registration.
        guard let voipToken else { return }
        let settings = SipSettings.shared
        let saved = records
        var wanted: [String: Record] = [:]
        for account in settings.accounts where account.enabled && account.pushEnabled && account.isValid {
            let secret = settings.pushToken(for: account.id)
            guard Self.isSecureURL(account.pushURL), !secret.isEmpty else { continue }
            wanted[account.id.uuidString] = Record(
                url: account.pushURL, username: account.username, domain: account.domain,
                voipToken: voipToken, secretHash: Self.hash(secret))
        }
        for (id, record) in saved where wanted[id]?.url != record.url || wanted[id]?.username != record.username || wanted[id]?.domain != record.domain {
            guard let uuid = UUID(uuidString: id) else { continue }
            send("unregister", record: record, secret: settings.pushToken(for: uuid)) { [weak self] ok in
                if ok { self?.setRecord(nil, for: id) }
            }
        }
        for (id, record) in wanted where saved[id] != record {
            guard let uuid = UUID(uuidString: id) else { continue }
            send("register", record: record, secret: settings.pushToken(for: uuid)) { [weak self] ok in
                if ok { self?.setRecord(record, for: id) }
            }
        }
    }

    /// For a deleted account: its secret is about to go, so this can't wait for the next sync.
    func forgetAccount(_ id: UUID) {
        guard let record = records[id.uuidString] else { return }
        send("unregister", record: record, secret: SipSettings.shared.pushToken(for: id)) { _ in }
        setRecord(nil, for: id.uuidString)
    }

    private func setRecord(_ record: Record?, for id: String) {
        var all = records
        all[id] = record
        records = all
    }

    private func send(_ action: String, record: Record, secret: String, completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: record.url) else { return completion(false) }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "action": action,
            "username": record.username,
            "domain": record.domain,
            "voip_token": record.voipToken,
            "environment": environment,
            "device_id": deviceId
        ])
        URLSession.shared.dataTask(with: request) { _, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async { completion(error == nil && (200..<300).contains(code)) }
        }.resume()
    }

    private static func isSecureURL(_ string: String) -> Bool {
        guard let url = URL(string: string), url.scheme?.lowercased() == "https" else { return false }
        return url.host?.isEmpty == false
    }

    private static func hash(_ secret: String) -> String {
        SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension PushService: PKPushRegistryDelegate {
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        guard type == .voIP else { return }
        voipToken = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        syncRegistrations()
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        guard type == .voIP else { return }
        // The gateway learns this from APNs, which answers 410 for a dead token.
        voipToken = nil
    }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType, completion: @escaping () -> Void) {
        guard type == .voIP else { return completion() }
        let name = payload.dictionaryPayload["name"] as? String
        let from = payload.dictionaryPayload["from"] as? String
        let caller = [name, from].compactMap { $0 }.first { !$0.isEmpty } ?? tr("Входящий вызов")
        let wasSuspended = UIApplication.shared.applicationState != .active
        CallKitManager.shared.reportIncomingPush(remote: caller, completion: completion)
        MainActor.assumeIsolated {
            AppCoordinator.shared.wakeForPush(wasSuspended: wasSuspended)
        }
    }
}
