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

    // A call shown from a push exists before the PBX has sent its INVITE: the app still has
    // to wake up and register. These track that gap. Touched on the main queue only.
    private let inviteWait: TimeInterval = 15
    private var awaitingInvite = false
    private var pendingAnswer: CXAnswerCallAction?
    private var inviteTimeout: DispatchWorkItem?
    private var declineInviteUntil: Date?

    private override init() {
        let config = CXProviderConfiguration()
        config.supportsVideo = false
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]
        provider = CXProvider(configuration: config)
        super.init()
        provider.setDelegate(self, queue: nil)
    }

    /// iOS terminates the app unless every VoIP push is reported to CallKit, so this always
    /// reports, even when the INVITE got here first (the repeated UUID then just errors out).
    func reportIncomingPush(remote: String, completion: @escaping () -> Void) {
        let isNewCall = currentCallUUID == nil
        let uuid = currentCallUUID ?? UUID()
        if isNewCall {
            currentCallUUID = uuid
            awaitingInvite = true
            declineInviteUntil = nil
            let timeout = DispatchWorkItem { [weak self] in self?.inviteDidNotArrive(uuid) }
            inviteTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + inviteWait, execute: timeout)
        }
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: remote)
        update.hasVideo = false
        provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            DispatchQueue.main.async {
                // Do Not Disturb or a blocked number: the call was never shown.
                if error != nil, isNewCall, self?.currentCallUUID == uuid {
                    self?.clearInviteWait()
                    self?.currentCallUUID = nil
                }
                completion()
            }
        }
    }

    private func inviteDidNotArrive(_ uuid: UUID) {
        guard awaitingInvite, currentCallUUID == uuid else { return }
        clearInviteWait()
        currentCallUUID = nil
        provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
    }

    private func clearInviteWait() {
        awaitingInvite = false
        inviteTimeout?.cancel()
        inviteTimeout = nil
        pendingAnswer?.fail()
        pendingAnswer = nil
    }

    func reportIncomingCall(remote: String, callId: String) {
        // Declined from the push's call screen before the INVITE got here.
        if let until = declineInviteUntil, Date() < until {
            declineInviteUntil = nil
            LinphoneManager.shared.decline()
            return
        }
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: remote)
        update.hasVideo = false
        // The call the push already put on screen: no second report, or iOS shows two.
        if awaitingInvite, let uuid = currentCallUUID {
            let answer = pendingAnswer
            pendingAnswer = nil
            clearInviteWait()
            provider.reportCall(with: uuid, updated: update)
            if let answer {
                LinphoneManager.shared.answer()
                answer.fulfill()
            }
            return
        }
        let uuid = UUID()
        currentCallUUID = uuid
        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            if let error {
                print("CallKit incoming report failed: \(error)")
            }
        }
    }

    func reportCallEnded(reason: CXCallEndedReason = .remoteEnded) {
        // Whatever just ended is not the call still waiting for its INVITE.
        guard !awaitingInvite, let uuid = currentCallUUID else { return }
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
        DispatchQueue.main.async {
            self.clearInviteWait()
            self.currentCallUUID = nil
        }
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
        DispatchQueue.main.async {
            // Answered before the INVITE arrived: finish when it does, or fail on the timeout.
            if self.awaitingInvite {
                self.pendingAnswer = action
                return
            }
            LinphoneManager.shared.answer()
            action.fulfill()
        }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        DispatchQueue.main.async {
            if self.awaitingInvite {
                // There is no call to hang up yet; turn the INVITE down when it comes.
                self.clearInviteWait()
                self.declineInviteUntil = Date().addingTimeInterval(self.inviteWait)
            } else {
                LinphoneManager.shared.hangup()
            }
            self.currentCallUUID = nil
            action.fulfill()
        }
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
