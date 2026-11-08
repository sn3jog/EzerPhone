import Foundation

/// Optional per-installation settings. The app is not tied to any PBX: servers come from setup
/// links (`ezerphone://setup?t=…&s=https://host:port`) and from what the user types in.
enum SecretsConfig {
    /// Base URL of the push gateway of whoever publishes the app (see `gateway/`), e.g. https://push.example.org.
    /// It holds the APNs key, so any PBX can wake the phone without owning it.
    /// Empty: the device token goes to each PBX directly, which then needs its own APNs key.
    static let pushGateway = "https://sip.ezer.info"

    /// Base URL of a helper service that debug builds use for log upload (and that setup links
    /// without a server address fall back to), without a trailing slash. Leave empty for none.
    static let serverBase = ""

    /// Gate for the debug log-upload endpoint. Leave empty to disable log upload.
    static let logUploadToken = ""
}
