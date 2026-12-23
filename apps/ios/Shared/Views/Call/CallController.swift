//
//  CallController.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 21/05/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//

import Foundation
import CallKit
import PushKit
import AVFoundation
import InqalaabChat
import WebRTC

class CallController: NSObject, CXProviderDelegate, PKPushRegistryDelegate, ObservableObject {
    static let shared = CallController()
    static let isInChina: Bool = {
        // Check device locale/region — safe, no StoreKit dependency
        Locale.current.regionCode == "CN"
    }()
    /// ChatFort: the iPhone/iPad app running on a Mac. CallKit doesn't run calls there, so it would never switch the
    /// call's audio on (neither side hears anything): calls use ChatFort's own call screen instead.
    static let isOnMac = ProcessInfo.processInfo.isiOSAppOnMac
    static func useCallKit() -> Bool { !isInChina && !isOnMac && callKitEnabledGroupDefault.get() }

    // Lazy: never created in China where CallKit is prohibited, or on a Mac
    private lazy var provider: CXProvider? = {
        guard !CallController.isInChina, !CallController.isOnMac else { return nil }
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = true
        configuration.supportedHandleTypes = [.generic]
        configuration.includesCallsInRecents = UserDefaults.standard.bool(forKey: DEFAULT_CALL_KIT_CALLS_IN_RECENTS)
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.iconTemplateImageData = UIImage(named: "icon-transparent")?.pngData()
        return CXProvider(configuration: configuration)
    }()
    private lazy var controller: CXCallController? = {
        guard !CallController.isInChina, !CallController.isOnMac else { return nil }
        return CXCallController()
    }()
    private let callManager = CallManager()
    @Published var activeCallInvitation: RcvCallInvitation?
    var shouldSuspendChat: Bool = false
    var fulfillOnConnect: CXAnswerCallAction? = nil
    /// Inqalaab: calls rung from a push while ChatFort was closed, by contact, until they end. iOS starts the app
    /// just for the call and doesn't load its invitation, so a caller's hang-up finds the call screen here.
    private var pushKitCalls: [ChatId: UUID] = [:]

    // PKPushRegistry is used from notification service extension
    private let registry = PKPushRegistry(queue: nil)

    override init() {
        super.init()
        provider?.setDelegate(self, queue: nil)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
    }

    func providerDidReset(_ provider: CXProvider) {
        logger.debug("CallController.providerDidReset")
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        logger.debug("CallController.provider CXStartCallAction")
        // Inqalaab: a group call is one CXCall; legs are managed by the coordinator.
        if GroupCallKitRegistry.contains(action.callUUID) {
            action.fulfill()
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: nil)
            return
        }
        if callManager.startOutgoingCall(callUUID: action.callUUID.uuidString.lowercased()) {
            action.fulfill()
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: nil)
        } else {
            action.fail()
        }
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        logger.debug("CallController.provider CXAnswerCallAction")
        // Inqalaab: answering an incoming group call (rings via the chat
        // connection, so chat is already running — no wait needed).
        if GroupCallKitRegistry.contains(action.callUUID) {
            Task { @MainActor in
                GroupCallCoordinator.shared.acceptPendingCall()
                action.fulfill()
            }
            return
        }
        Task {
            let chatIsReady = await waitUntilChatStarted(timeoutMs: 30_000, stepMs: 500)
            logger.debug("CallController chat started \(chatIsReady) \(ChatModel.shared.chatInitialized) \(ChatModel.shared.chatRunning == true) \(String(describing: AppChatState.shared.value))")
            if !chatIsReady {
                action.fail()
                return
            }
            if !ChatModel.shared.callInvitations.values.contains(where: { inv in inv.callUUID == action.callUUID.uuidString.lowercased() }) {
                try? await justRefreshCallInvitations()
                logger.debug("CallController: updated call invitations chat")
            }
            await MainActor.run {
                logger.debug("CallController.provider will answer on call")

                if callManager.answerIncomingCall(callUUID: action.callUUID.uuidString.lowercased()) {
                    logger.debug("CallController.provider answered on call")
                    forgetPushKitCall(action.callUUID)
                    // WebRTC call should be in connected state to fulfill.
                    // Otherwise no audio and mic working on lockscreen
                    fulfillOnConnect = action
                } else {
                    logger.debug("CallController.provider will fail the call")
                    action.fail()
                }
            }
        }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        logger.debug("CallController.provider CXEndCallAction")
        // Inqalaab: ending/declining a group call routes to the coordinator.
        if GroupCallKitRegistry.contains(action.callUUID) {
            Task { @MainActor in
                _ = GroupCallCoordinator.shared.handleCallKitEnd(uuid: action.callUUID)
                action.fulfill()
            }
            return
        }
        // Should be nil here if connection was in connected state
        fulfillOnConnect?.fail()
        fulfillOnConnect = nil
        forgetPushKitCall(action.callUUID)
        let callUUID = action.callUUID.uuidString.lowercased()
        callManager.endCall(callUUID: callUUID) { ok in
            if ok {
                action.fulfill()
                self.suspendOnEndCall()
            } else {
                // Inqalaab: declined on the lock screen while ChatFort was closed. iOS started the app just
                // for this call, so the invitation isn't loaded yet and the caller would keep ringing. Close
                // the call screen now and decline once chat is running, as answering does.
                action.fulfill()
                self.declineWhenChatStarts(callUUID)
            }
        }
    }

    /// Inqalaab: decline a call whose invitation isn't loaded yet, then give the decline time to go out
    /// before iOS suspends the app again.
    private func declineWhenChatStarts(_ callUUID: String) {
        let endBGTask = beginBGTask()
        Task {
            guard await waitUntilChatStarted(timeoutMs: 20_000, stepMs: 500) else {
                logger.error("CallController: chat didn't start, the decline wasn't sent")
                endBGTask()
                return
            }
            try? await justRefreshCallInvitations()
            await MainActor.run {
                self.callManager.endCall(callUUID: callUUID) { ok in
                    logger.debug("CallController: declined after chat started: \(ok)")
                    self.suspendOnEndCall()
                    DispatchQueue.global().asyncAfter(deadline: .now() + msgDelay, execute: endBGTask)
                }
            }
        }
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        // Inqalaab: group-call mute toggles all legs via the coordinator.
        if GroupCallKitRegistry.contains(action.callUUID) {
            Task { @MainActor in
                GroupCallCoordinator.shared.setMicEnabled(!action.isMuted)
                action.fulfill()
            }
            return
        }
        if callManager.enableMedia(source: .mic, enable: !action.isMuted, callUUID:  action.callUUID.uuidString.lowercased()) {
            action.fulfill()
        } else {
            action.fail()
        }
    }

    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        logger.debug("timed out: \(String(describing: action))")
        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        logger.debug("CallController: activating audioSession and audio in WebRTCClient")
        RTCAudioSession.sharedInstance().audioSessionDidActivate(audioSession)
        RTCAudioSession.sharedInstance().isAudioEnabled = true
        do {
            let hasVideo = ChatModel.shared.activeCall?.hasVideo == true
            if hasVideo {
                try audioSession.setCategory(.playAndRecord, mode: .videoChat, options: [.defaultToSpeaker, .mixWithOthers, .allowBluetooth, .allowAirPlay, .allowBluetoothA2DP])
            } else {
                try audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.mixWithOthers, .allowBluetooth, .allowAirPlay, .allowBluetoothA2DP])
            }
            // Without any delay sound is not playing from speaker or external device in incoming call
            Task {
                for i in 0 ... 3 {
                    try? await Task.sleep(nanoseconds: UInt64(i) * 300_000000)
                    if let preferred = audioSession.preferredInputDevice() {
                        await MainActor.run { try? audioSession.setPreferredInput(preferred) }
                    } else if hasVideo {
                        await MainActor.run { try? audioSession.overrideOutputAudioPort(.speaker) }
                    }
                }
            }
            logger.debug("audioSession category set")
            try audioSession.setActive(true)
            logger.debug("audioSession activated")
        } catch {
            logger.error("failed activating audio session")
        }
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        logger.debug("CallController: deactivating audioSession and audio in WebRTCClient")
        RTCAudioSession.sharedInstance().audioSessionDidDeactivate(audioSession)
        RTCAudioSession.sharedInstance().isAudioEnabled = false
        do {
            try audioSession.setActive(false)
            logger.debug("audioSession deactivated")
        } catch {
            logger.error("failed deactivating audio session")
        }
        suspendOnEndCall()
    }

    func suspendOnEndCall() {
        if shouldSuspendChat {
            // The delay allows to accept the second call before suspending a chat
            // see `.onChange(of: scenePhase)` in InqalaabApp
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                logger.debug("CallController: shouldSuspendChat \(String(describing: self?.shouldSuspendChat))")
                if ChatModel.shared.activeCall == nil && self?.shouldSuspendChat == true {
                    self?.shouldSuspendChat = false
                    suspendChat()
                    BGManager.shared.schedule()
                }
            }
        }
    }

    private func waitUntilChatStarted(timeoutMs: UInt64, stepMs: UInt64) async -> Bool {
        logger.debug("CallController waiting until chat started")
        var t: UInt64 = 0
        repeat {
            if ChatModel.shared.chatInitialized, ChatModel.shared.chatRunning == true, case .active = AppChatState.shared.value {
                return true
            }
            _ = try? await Task.sleep(nanoseconds: stepMs * 1000000)
            t += stepMs
        } while t < timeoutMs
        return false
    }

    @objc(pushRegistry:didUpdatePushCredentials:forType:)
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        let tokenLen = pushCredentials.token.count
        logger.debug("Inqalaab CallController: didUpdate push credentials for type \(type.rawValue), tokenLength=\(tokenLen)")
    }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        logger.debug("Inqalaab CallController: did receive push with type \(type.rawValue), appState=\(AppChatState.shared.value.rawValue)")
        if type != .voIP {
            logger.debug("Inqalaab CallController: ignoring non-VoIP push type")
            completion()
            return
        }
        if AppChatState.shared.value == .stopped {
            logger.debug("Inqalaab CallController: app is stopped, reporting expired call")
            self.reportExpiredCall(payload: payload, completion)
            return
        }
        // Extract the call information from the push notification payload
        let m = ChatModel.shared
        var ringing: (contactId: ChatId, uuid: UUID)? = nil
        if let contactId = payload.dictionaryPayload["contactId"] as? String,
           let displayName = payload.dictionaryPayload["displayName"] as? String,
           let callUUID = payload.dictionaryPayload["callUUID"] as? String,
           let uuid = UUID(uuidString: callUUID),
           let callTsInterval = payload.dictionaryPayload["callTs"] as? TimeInterval,
           let mediaStr = payload.dictionaryPayload["media"] as? String,
           let media = CallMediaType(rawValue: mediaStr) {
            let update = self.cxCallUpdate(contactId, displayName, media)
            let callTs = Date(timeIntervalSince1970: callTsInterval)
            let callAge = callTs.timeIntervalSinceNow
            logger.debug("Inqalaab CallController: parsed call from \(displayName), callAge=\(callAge)s, uuid=\(callUUID)")
            if callAge >= -180 {
                logger.debug("Inqalaab CallController: REPORTING incoming call to CallKit (full-screen UI)")
                self.pushKitCalls[contactId] = uuid
                ringing = (contactId, uuid)
                self.provider?.reportNewIncomingCall(with: uuid, update: update) { error in
                    if let error = error {
                        logger.error("Inqalaab CallController: reportNewIncomingCall FAILED: \(error.localizedDescription)")
                        m.callInvitations.removeValue(forKey: contactId)
                        DispatchQueue.main.async { self.forgetPushKitCall(uuid) }
                    } else {
                        logger.debug("Inqalaab CallController: reportNewIncomingCall SUCCESS — CallKit UI should be visible")
                    }
                    // Tell PushKit that the notification is handled.
                    completion()
                }
            } else {
                logger.debug("Inqalaab CallController: call expired (age=\(callAge)s > 180s), reporting expired")
                self.reportExpiredCall(update: update, completion)
            }
        } else {
            logger.debug("Inqalaab CallController: could not parse call payload, reporting expired. Keys: \(payload.dictionaryPayload.keys)")
            self.reportExpiredCall(payload: payload, completion)
        }

        //DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
        if (!ChatModel.shared.chatInitialized) {
            logger.debug("CallController: initializing chat")
            do {
                try initializeChat(start: true, refreshInvitations: false)
            } catch let error {
                logger.error("CallController: initializing chat error: \(error)")
                if let call = ChatModel.shared.activeCall {
                    self.endCall(call: call, completed: completion)
                }
                return
            }
        }
        logger.debug("CallController: initialized chat")
        startChatForCall()
        logger.debug("CallController: started chat")
        self.shouldSuspendChat = true
        if let ringing { endIfCallerAlreadyHungUp(ringing.contactId, ringing.uuid) }
    }

    /// Inqalaab: the caller hung up before this call was answered or declined. When iOS started ChatFort just for
    /// the call, its invitation isn't loaded, so the call screen is found by contact and closed.
    func reportPushKitCallRemoteEnded(contactId: ChatId) {
        guard ChatModel.shared.activeCall?.contact.id != contactId,
              let uuid = pushKitCalls.removeValue(forKey: contactId) else { return }
        logger.debug("CallController: the caller hung up a call rung while ChatFort was closed")
        provider?.reportCall(with: uuid, endedAt: nil, reason: .remoteEnded)
        suspendOnEndCall()
    }

    private func forgetPushKitCall(_ uuid: UUID) {
        pushKitCalls = pushKitCalls.filter { $0.value != uuid }
    }

    /// Inqalaab: a hang-up that arrives before chat starts here is taken by the notification extension, so once
    /// chat runs, check the call is still waiting and close the call screen if it isn't.
    private func endIfCallerAlreadyHungUp(_ contactId: ChatId, _ uuid: UUID) {
        Task {
            guard await waitUntilChatStarted(timeoutMs: 20_000, stepMs: 500) else { return }
            do {
                try await justRefreshCallInvitations()
            } catch {
                logger.error("CallController: couldn't check whether the call is still waiting: \(error)")
                return
            }
            await MainActor.run {
                guard self.pushKitCalls[contactId] == uuid, self.fulfillOnConnect == nil else { return }
                if ChatModel.shared.callInvitations[contactId]?.callUUID != uuid.uuidString.lowercased() {
                    self.reportPushKitCallRemoteEnded(contactId: contactId)
                }
            }
        }
    }

    // This function fulfils the requirement to always report a call when PushKit notification is received,
    // even when there is no more active calls by the time PushKit payload is processed.
    // See the note in the bottom of this article:
    // https://developer.apple.com/documentation/pushkit/pkpushregistrydelegate/2875784-pushregistry
    private func reportExpiredCall(update: CXCallUpdate, _ completion: @escaping () -> Void) {
        logger.debug("CallController: report expired pushkit call via CallKit")
        let uuid = UUID()
        provider?.reportNewIncomingCall(with: uuid, update: update) { error in
            if error == nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.provider?.reportCall(with: uuid, endedAt: nil, reason: .remoteEnded)
                }
            }
            completion()
        }
    }

    private func reportExpiredCall(payload: PKPushPayload, _ completion: @escaping () -> Void) {
        let update = CXCallUpdate()
        let displayName = payload.dictionaryPayload["displayName"] as? String
        let media = payload.dictionaryPayload["media"] as? String
        update.localizedCallerName = displayName ?? NSLocalizedString("Unknown caller", comment: "callkit banner")
        update.hasVideo = media == CallMediaType.video.rawValue
        reportExpiredCall(update: update, completion)
    }

    func reportNewIncomingCall(invitation: RcvCallInvitation, completion: @escaping (Error?) -> Void) {
        logger.debug("CallController.reportNewIncomingCall, UUID=\(String(describing: invitation.callUUID))")
        if CallController.useCallKit(), let callUUID = invitation.callUUID, let uuid = UUID(uuidString: callUUID) {
            if invitation.callTs.timeIntervalSinceNow >= -180 {
                let update = cxCallUpdate(invitation: invitation)
                provider?.reportNewIncomingCall(with: uuid, update: update, completion: completion)
            }
        } else {
            NtfManager.shared.notifyCallInvitation(invitation)
            if invitation.callTs.timeIntervalSinceNow >= -180 {
                activeCallInvitation = invitation
            }
        }
    }

    private func cxCallUpdate(invitation: RcvCallInvitation) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: invitation.contact.id)
        update.hasVideo = invitation.callType.media == .video
        update.localizedCallerName = invitation.contact.displayName
        return update
    }

    private func cxCallUpdate(_ contactId: String, _ displayName: String, _ media: CallMediaType) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: contactId)
        update.hasVideo = media == .video
        update.localizedCallerName = displayName
        return update
    }

    func reportIncomingCall(call: Call, connectedAt dateConnected: Date?) {
        logger.debug("CallController: reporting incoming call connected")
        if CallController.useCallKit() {
            // Fulfilling this action only after connect, otherwise there are no audio and mic on lockscreen
            fulfillOnConnect?.fulfill()
            fulfillOnConnect = nil
        }
    }

    func reportOutgoingCall(call: Call, connectedAt dateConnected: Date?) {
        logger.debug("CallController: reporting outgoing call connected")
        if CallController.useCallKit(), let callUUID = call.callUUID, let uuid = UUID(uuidString: callUUID) {
            provider?.reportOutgoingCall(with: uuid, connectedAt: dateConnected)
        }
    }

    func reportCallRemoteEnded(invitation: RcvCallInvitation) {
        logger.debug("CallController: reporting remote ended")
        if CallController.useCallKit(), let callUUID = invitation.callUUID, let uuid = UUID(uuidString: callUUID) {
            provider?.reportCall(with: uuid, endedAt: nil, reason: .remoteEnded)
        } else if invitation.contact.id == activeCallInvitation?.contact.id {
            activeCallInvitation = nil
        }
    }

    func reportCallRemoteEnded(call: Call) {
        logger.debug("CallController: reporting remote ended")
        if CallController.useCallKit(), let callUUID = call.callUUID, let uuid = UUID(uuidString: callUUID) {
            provider?.reportCall(with: uuid, endedAt: nil, reason: .remoteEnded)
        }
    }

    func startCall(_ contact: Contact, _ media: CallMediaType) {
        logger.debug("CallController.startCall")
        let callUUID = callManager.newOutgoingCall(contact, media)
        guard let uuid = UUID(uuidString: callUUID) else {
            return
        }
        if CallController.useCallKit() {
            let handle = CXHandle(type: .generic, value: contact.id)
            let action = CXStartCallAction(call: uuid, handle: handle)
            action.isVideo = media == .video
            requestTransaction(with: action) {
                let update = CXCallUpdate()
                update.remoteHandle = CXHandle(type: .generic, value: contact.id)
                update.hasVideo = media == .video
                update.localizedCallerName = contact.displayName
                self.provider?.reportCall(with: uuid, updated: update)
            }
        } else if callManager.startOutgoingCall(callUUID: callUUID) {
            logger.debug("CallController.startCall: call started")
        } else {
            logger.error("CallController.startCall: no active call")
        }
    }

    func answerCall(invitation: RcvCallInvitation) {
        logger.debug("CallController: answering a call")
        if CallController.useCallKit(), let callUUID = invitation.callUUID, let uuid = UUID(uuidString: callUUID) {
            requestTransaction(with: CXAnswerCallAction(call: uuid))
        } else {
            callManager.answerIncomingCall(invitation: invitation)
        }
        if invitation.contact.id == self.activeCallInvitation?.contact.id {
            self.activeCallInvitation = nil
        }
    }

    func endCall(callUUID: String) {
        let uuid = UUID(uuidString: callUUID)
        logger.debug("CallController: ending the call with UUID \(callUUID)")
        if CallController.useCallKit() {
            if let uuid {
                requestTransaction(with: CXEndCallAction(call: uuid))
            }
        } else {
            callManager.endCall(callUUID: callUUID) { ok in
                if ok {
                    logger.debug("CallController.endCall: call ended")
                } else {
                    logger.error("CallController.endCall: no active call pr call invitation to end")
                }
            }
        }
    }

    func endCall(invitation: RcvCallInvitation) {
        logger.debug("CallController: ending the call with invitation")
        callManager.endCall(invitation: invitation) {
            if invitation.contact.id == self.activeCallInvitation?.contact.id {
                DispatchQueue.main.async {
                    self.activeCallInvitation = nil
                }
            }
        }
    }

    func endCall(call: Call, completed: @escaping () -> Void) {
        logger.debug("CallController: ending the call with call instance")
        callManager.endCall(call: call, completed: completed)
    }

    func callAction(invitation: RcvCallInvitation, action: NtfCallAction) {
        switch action {
        case .accept: answerCall(invitation: invitation)
        case .reject: endCall(invitation: invitation)
        }
    }

    // MARK: - Group calls (one CXCall per group call; legs live in GroupCallCoordinator)

    /// Register an outgoing group call with CallKit as a single call.
    func startGroupCallKit(uuid: UUID, groupId: Int64, groupName: String) {
        guard CallController.useCallKit() else { return }
        let handle = CXHandle(type: .generic, value: "group:\(groupId)")
        let action = CXStartCallAction(call: uuid, handle: handle)
        action.isVideo = false
        requestTransaction(with: action) {
            let update = CXCallUpdate()
            update.remoteHandle = handle
            update.hasVideo = false
            update.localizedCallerName = groupName
            self.provider?.reportCall(with: uuid, updated: update)
        }
    }

    /// Ring an incoming group call through CallKit (system ring UI).
    func reportNewIncomingGroupCall(uuid: UUID, groupName: String, callerName: String, completion: @escaping (Error?) -> Void) {
        guard CallController.useCallKit() else { completion(nil); return }
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: "group")
        update.hasVideo = false
        update.localizedCallerName = String.localizedStringWithFormat(
            NSLocalizedString("%@ (group call from %@)", comment: "callkit group call caption"),
            groupName, callerName
        )
        provider?.reportNewIncomingCall(with: uuid, update: update, completion: completion)
    }

    func reportGroupCallConnected(uuid: UUID) {
        guard CallController.useCallKit() else { return }
        provider?.reportOutgoingCall(with: uuid, connectedAt: Date())
    }

    func reportGroupCallEnded(uuid: UUID, reason: CXCallEndedReason) {
        guard CallController.useCallKit() else { return }
        provider?.reportCall(with: uuid, endedAt: nil, reason: reason)
    }

    /// End the group call through CallKit; the CXEndCallAction handler routes
    /// back to the coordinator for the actual teardown.
    func requestEndGroupCallKit(uuid: UUID) {
        guard CallController.useCallKit() else {
            Task { @MainActor in _ = GroupCallCoordinator.shared.handleCallKitEnd(uuid: uuid) }
            return
        }
        requestTransaction(with: CXEndCallAction(call: uuid))
    }

    func showInRecents(_ show: Bool) {
        guard let provider = provider else { return }
        let conf = provider.configuration
        conf.includesCallsInRecents = show
        provider.configuration = conf
    }

    func hasActiveCalls() -> Bool {
        controller?.callObserver.calls.count ?? 0 > 0
    }

    private func requestTransaction(with action: CXAction, onSuccess: @escaping () -> Void = {}) {
        controller?.request(CXTransaction(action: action)) { error in
            if let error = error {
                logger.error("CallController.requestTransaction error requesting transaction: \(error.localizedDescription)")
            } else {
                logger.debug("CallController.requestTransaction requested transaction successfully")
                onSuccess()
            }
        }
    }
}
