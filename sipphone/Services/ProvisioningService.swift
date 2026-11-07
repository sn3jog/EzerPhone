import Foundation
import SwiftUI
import Combine

/// One-tap account setup. The PBX hands out a link whose only content is a random
/// one-time token; opening it trades that token for the account's settings over HTTPS.
/// The link may name the PBX it comes from (`s=https://host:port`), so one build serves any PBX.
/// That would let a link point the app at some other server, so a server other than the one built
/// into the app is shown to the user and has to be confirmed before anything is sent to it.
@MainActor
final class ProvisioningService: ObservableObject {
    static let shared = ProvisioningService()

    enum State: Equatable {
        case idle
        case working
        case confirm(String)
        case done(String)
        case failed(String)
    }

    @Published var state: State = .idle

    private var pending: (token: String, base: String)?

    private struct Response: Decodable {
        struct Knock: Decodable {
            let url: String
            let token: String
            let interval: Int
        }
        let label: String
        let domain: String
        let port: Int
        let username: String
        let password: String
        let tls: Bool
        let srtp: Bool
        let knock: Knock?
    }

    /// A link pasted by the user: either form below, with stray spaces and line breaks tolerated.
    func handlePasted(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), parse(url) != nil else {
            state = .failed(tr("В буфере обмена нет ссылки настройки."))
            return
        }
        handle(url: url)
    }

    private static let inviteRE = try! NSRegularExpression(pattern: "^/i/([A-Za-z0-9_-]{20,64})$")

    /// Two forms: `ezerphone://setup?t=<token>[&s=<server base>]` (without `s` the build's own server is
    /// used) and the page address `https://<host>[:port]/i/<token>` that the PBX sends as a link.
    private func parse(_ url: URL) -> (token: String, named: String?)? {
        if url.scheme == "ezerphone", url.host == "setup",
           let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let token = items.first(where: { $0.name == "t" })?.value, !token.isEmpty {
            return (token, items.first(where: { $0.name == "s" })?.value)
        }
        if url.scheme == "https", let host = url.host {
            let path = url.path
            if let m = Self.inviteRE.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)),
               let r = Range(m.range(at: 1), in: path) {
                return (String(path[r]), "https://" + host + (url.port.map { ":\($0)" } ?? ""))
            }
        }
        return nil
    }

    func handle(url: URL) {
        guard let (token, named) = parse(url) else { return }
        let builtin = Self.cleanBase(SecretsConfig.serverBase)
        guard let base = named.map(Self.cleanBase) ?? builtin, base != Self.placeholderBase else {
            state = .failed(tr("Ссылка не содержит корректного адреса сервера."))
            return
        }
        if base == builtin {
            start(token: token, base: base)
        } else {
            pending = (token, base)
            state = .confirm(URL(string: base)?.host ?? base)
        }
    }

    func confirm() {
        guard let pending else { return }
        self.pending = nil
        start(token: pending.token, base: pending.base)
    }

    func cancel() {
        pending = nil
        state = .idle
    }

    private static let placeholderBase = "https://pbx.example.com:8443"

    /// `https://host[:port]` only: no credentials, path, query or other scheme. nil when it isn't one.
    private static func cleanBase(_ text: String) -> String? {
        guard let c = URLComponents(string: text), c.scheme == "https", let host = c.host, !host.isEmpty,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              c.path.isEmpty || c.path == "/" else { return nil }
        return "https://" + host.lowercased() + (c.port.map { ":\($0)" } ?? "")
    }

    private func start(token: String, base: String) {
        state = .working
        Task { await redeem(token: token, base: base) }
    }

    private func redeem(token: String, base: String) async {
        guard let endpoint = URL(string: base + "/provision.php") else { return }
        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["t": token])

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200:
                let config = try JSONDecoder().decode(Response.self, from: data)
                apply(config, base: base)
                state = .done(config.label.isEmpty ? config.username : config.label)
            case 410:
                state = .failed(tr("Ссылка устарела. Попросите прислать новую."))
            default:
                state = .failed(tr("Ссылка уже использована или неверна. Попросите прислать новую."))
            }
        } catch {
            state = .failed(tr("Не удалось связаться с сервером. Проверьте интернет и нажмите на ссылку ещё раз."))
        }
    }

    private func apply(_ config: Response, base: String) {
        let settings = SipSettings.shared
        let id: UUID
        // Opening a second link for the same number refreshes it instead of adding a twin.
        if let idx = settings.accounts.firstIndex(where: { $0.username == config.username && $0.domain == config.domain }) {
            id = settings.accounts[idx].id
            settings.accounts[idx].label = config.label
            settings.accounts[idx].port = config.port
            settings.accounts[idx].transportIsTLS = config.tls
            settings.accounts[idx].requireSRTP = config.srtp
            settings.accounts[idx].enabled = true
            settings.accounts[idx].serverBase = base
            apply(knock: config.knock, toIndex: idx, settings: settings)
        } else {
            var account = SipAccount(
                label: config.label, domain: config.domain, port: config.port,
                username: config.username, transportIsTLS: config.tls, requireSRTP: config.srtp)
            id = account.id
            account.serverBase = base
            if let knock = config.knock {
                account.knockEnabled = true
                account.knockURL = knock.url
                account.knockIntervalMinutes = knock.interval
            }
            settings.accounts.append(account)
        }
        settings.setPassword(config.password, for: id)
        if let knock = config.knock { settings.setKnockToken(knock.token, for: id) }
        if settings.selectedAccountId == nil { settings.selectedAccountId = id }
        AppCoordinator.shared.settingsDidChange()
    }

    private func apply(knock: Response.Knock?, toIndex idx: Int, settings: SipSettings) {
        guard let knock else { return }
        settings.accounts[idx].knockEnabled = true
        settings.accounts[idx].knockURL = knock.url
        settings.accounts[idx].knockIntervalMinutes = knock.interval
    }
}

/// Large, plain-language sheet shown while a setup link is being applied.
struct ProvisioningSheet: View {
    @ObservedObject var service: ProvisioningService

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            switch service.state {
            case .idle, .working:
                ProgressView().controlSize(.large).tint(Ink.ink)
                Text("Настраиваю аккаунт…")
                    .font(.ink(24, .bold, relativeTo: .title2))
            case .confirm(let host):
                Text(tr("Добавить аккаунт с сервера %@?", host))
                    .font(.ink(24, .bold, relativeTo: .title2))
                    .multilineTextAlignment(.center)
            case .done(let name):
                InkStatusMark(kind: .registered, size: 72, isDefault: true)
                Text("Готово!")
                    .font(.ink(30, .bold, relativeTo: .title))
                Text("Аккаунт «\(name)» добавлен. Можно звонить.")
                    .font(.ink(20, .italic, relativeTo: .title3))
                    .multilineTextAlignment(.center)
            case .failed(let text):
                InkStatusMark(kind: .failed, size: 72)
                Text("Не получилось")
                    .font(.ink(30, .bold, relativeTo: .title))
                Text(text)
                    .font(.ink(20, .italic, relativeTo: .title3))
                    .multilineTextAlignment(.center)
            }
            Spacer()
            if case .confirm = service.state {
                InkWideButton(title: "Добавить") { service.confirm() }
                InkWideButton(title: "Отмена") { service.cancel() }
            } else if service.state != .working {
                InkWideButton(title: "Закрыть") { service.state = .idle }
            }
        }
        .foregroundStyle(Ink.ink)
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .inkPaper()
        .interactiveDismissDisabled(service.state == .working)
    }
}
