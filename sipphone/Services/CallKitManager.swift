import CallKit
import AVFoundation
import Foundation

/// Bridges LinphoneManager call events to the system CallKit UI
/// (lock-screen incoming call, system call screen, Phone-app recents entry).
final class CallKitManager: NSObject {
    static let shared = CallKitManager()

    private let provider: CXProvider
    private let callController = CXCallController()
    private var currentCallUUID: UUID?

    private override init() {
        let config = CXProviderConfiguration()
        config.supportsVideo = false
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]
        provider = CXProvider(configuration: config)
        super.init()
        provider.setDelegate(self, queue: nil)
    }

    // A VoIP push is reported to CallKit before the SIP INVITE exists (the phone still has to
    // re-register). The INVITE that follows is attached to that call instead of opening a second one.
    private var pushCallUUID: UUID?
    private var answerWhenInviteArrives = false
    private var declineWhenInviteArrives = false
    private var pushCallTimeout: DispatchWorkItem?

    func reportPushCall(caller: String) {
        let uuid = UUID()
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: caller.isEmpty ? "EzerPhone" : caller)
        update.hasVideo = false
        guard currentCallUUID == nil else {
            // A call is already up: iOS still wants this push reported, so report it and drop it.
            provider.reportNewIncomingCall(with: uuid, update: update) { [provider] _ in
                provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
            }
            return
        }
        currentCallUUID = uuid
        pushCallUUID = uuid
        answerWhenInviteArrives = false
        declineWhenInviteArrives = false
        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            if let error { print("CallKit push report failed: \(error)") }
        }
        // The caller may hang up, or the registration may fail, before any INVITE arrives.
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.pushCallUUID == uuid else { return }
            self.pushCallUUID = nil
            self.provider.reportCall(with: uuid, endedAt: Date(), reason: .unanswered)
            self.currentCallUUID = nil
        }
        pushCallTimeout?.cancel()
        pushCallTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: timeout)
    }

    func reportIncomingCall(remote: String, callId: String) {
        if let uuid = pushCallUUID {
            pushCallUUID = nil
            pushCallTimeout?.cancel()
            if declineWhenInviteArrives {
                declineWhenInviteArrives = false
                LinphoneManager.shared.decline()
                return
            }
            let update = CXCallUpdate()
            update.remoteHandle = CXHandle(type: .generic, value: remote)
            update.hasVideo = false
            provider.reportCall(with: uuid, updated: update)
            if answerWhenInviteArrives {
                answerWhenInviteArrives = false
                LinphoneManager.shared.answer()
            }
            return
        }
        let uuid = UUID()
        currentCallUUID = uuid
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: remote)
        update.hasVideo = false
        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            if let error {
                print("CallKit incoming report failed: \(error)")
            }
        }
    }

    func reportCallEnded(reason: CXCallEndedReason = .remoteEnded) {
        guard let uuid = currentCallUUID else { return }
        provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
        currentCallUUID = nil
    }

    private var pendingOutgoingDestination: String?
    private var pendingOutgoingAccountId: UUID?

    func startOutgoingCall(remote: String, accountId: UUID?) {
        let uuid = UUID()
        currentCallUUID = uuid
        pendingOutgoingDestination = remote
        pendingOutgoingAccountId = accountId
        let handle = CXHandle(type: .generic, value: remote)
        let action = CXStartCallAction(call: uuid, handle: handle)
        callController.request(CXTransaction(action: action)) { error in
            if let error {
                print("CallKit start call failed: \(error)")
            }
        }
    }

    func reportOutgoingCallConnected() {
        guard let uuid = currentCallUUID else { return }
        provider.reportOutgoingCall(with: uuid, connectedAt: Date())
    }

    func endCurrentCall() {
        guard let uuid = currentCallUUID else { return }
        let action = CXEndCallAction(call: uuid)
        callController.request(CXTransaction(action: action)) { _ in }
    }
}

extension CallKitManager: CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        LinphoneManager.shared.hangup()
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard let destination = pendingOutgoingDestination else {
            action.fail()
            return
        }
        pendingOutgoingDestination = nil
        let accountId = pendingOutgoingAccountId
        pendingOutgoingAccountId = nil
        if LinphoneManager.shared.call(destination, fromAccountId: accountId) {
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
            action.fulfill()
        } else {
            action.fail()
        }
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        if action.callUUID == pushCallUUID {
            answerWhenInviteArrives = true          // answered from the lock screen before the INVITE got here
        } else {
            LinphoneManager.shared.answer()
        }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        if action.callUUID == pushCallUUID {
            declineWhenInviteArrives = true
            pushCallTimeout?.cancel()
            // Keep waiting for the INVITE only long enough to turn it away.
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                if self?.pushCallUUID == action.callUUID { self?.pushCallUUID = nil }
            }
        } else {
            LinphoneManager.shared.hangup()
        }
        action.fulfill()
        currentCallUUID = nil
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        LinphoneManager.shared.setMuted(action.isMuted)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        // linphone-sdk only opens mic/speaker once told the CallKit session is live —
        // without this, outgoing calls connect but stay silent in both directions.
        LinphoneManager.shared.setAudioSessionActivated(true)
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        LinphoneManager.shared.setAudioSessionActivated(false)
    }
}
