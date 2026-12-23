//
//  GroupCallCoordinator.swift
//  Inqalaab (iOS)
//
//  Orchestrates a group-scoped mesh call (see tasks/group-call.md).
//
//  INCREMENT 3: consent + call experience.
//  - Incoming group calls RING and require Accept (CallKit when available —
//    one CXCall for the whole group — otherwise an in-app ring screen with
//    ringtone). No more auto-join.
//  - Leg invitations that arrive while ringing are HELD (never ring as 1:1)
//    and absorbed on accept / rejected on decline — this also closes the
//    control-vs-invitation ordering race from increment 2.
//  - Mute + speaker controls, collapsible full call screen (GroupCallView).
//  - Stale `.start` controls (delivered late, e.g. after offline) are ignored.
//
//  Mesh (October 2026): the host broadcasts `.start`; each member who accepts
//  broadcasts `.join`. The host dials every joiner (1:1 call API) and sends it the
//  list of members already in; for each pair of participants, the lower memberId
//  offers a leg relayed through the host (GroupCallSignal). No audio forwarding.
//
//  Audio: WebRTC auto-mixes remote audio tracks. With CallKit, the session is
//  CallKit-managed (legs keep useManualAudio=true from init; didActivate
//  enables audio). Without CallKit the coordinator drives the session manually
//  and restores defaults after the last leg closes. Legs never deactivate the
//  shared session (WebRTCClient.groupLegMode).
//
//  Hard safety rule: everything is gated behind `isEnabled` (default OFF) and
//  inbound 1:1 events are only claimed when a group call is pending/active —
//  the live 1:1 call path is otherwise untouched.
//

import Foundation
import SwiftUI
import AVFoundation
import CallKit
import WebRTC
import InqalaabChat

/// Thread-safe registry of CallKit UUIDs that belong to group calls, so
/// CXProvider delegate methods (nonisolated) can route actions without
/// hopping to the main actor first.
enum GroupCallKitRegistry {
    private static let lock = NSLock()
    private static var uuids = Set<UUID>()

    static func register(_ u: UUID) { lock.lock(); uuids.insert(u); lock.unlock() }
    static func unregister(_ u: UUID) { lock.lock(); uuids.remove(u); lock.unlock() }
    static func contains(_ u: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return uuids.contains(u) }
}

/// A call this phone left while others carried on: the group's call button offers to rejoin it.
struct RecentGroupCall {
    /// The call's `.start` (with this device's groupId).
    let control: GroupCallControl
    let wasHost: Bool
    /// Members still on the call, as far as we know (updated by `.join`/`.leave`).
    var stillIn: Set<String>
    let leftAt: Date

    /// Rejoining needs at least two people still talking, and the host among them unless we are the host
    /// (only the host can dial a participant and pass on signaling).
    var canRejoin: Bool {
        stillIn.count >= 2 && (wasHost || stillIn.contains(control.fromMemberId))
            && Date().timeIntervalSince(leftAt) < GroupCallCoordinator.rejoinWindow
    }
}

/// An incoming group call waiting for the user's Accept/Decline.
struct PendingGroupCall {
    let control: GroupCallControl
    let groupInfo: GroupInfo
    let groupName: String
    let callerName: String
    let callKitUUID: UUID?
    var heldInvitations: [Int64: RcvCallInvitation] = [:]
    /// Members whose `.join` arrived while this call was ringing here.
    var joinedMemberIds: Set<String> = []
}

@MainActor
final class GroupCallCoordinator: ObservableObject {
    static let shared = GroupCallCoordinator()

    /// Group calls are generally available (production since v1.6.0). The flag
    /// structure is kept as an emergency kill-switch seam: set this to read the
    /// UserDefaults key again to gate the feature off in a hotfix.
    static let featureKey = "inqalaab_group_calls_enabled"
    static var isEnabled: Bool { true }

    /// Group calls deliberately do NOT use CallKit. CallKit-as-one-call broke
    /// the shared audio-session handoff (connected but silent, then stuck
    /// connecting) — the manual coordinator-owned session from increment 2 gave
    /// confirmed two-way audio. Group calls use the in-app ring + manual audio;
    /// 1:1 calls keep CallKit untouched. Re-enabling this needs on-device proof
    /// that audio survives the CallKit activate/deactivate handoff for N legs.
    static var usesCallKit: Bool { false }

    /// Ignore `.start` controls older than this (delivered late after offline).
    static let startControlMaxAge: TimeInterval = 120
    /// Auto-decline an unanswered incoming call after this long.
    static let ringTimeout: TimeInterval = 60

    /// The group call currently in progress, if any.
    @Published var activeGroupCall: GroupCall?
    /// An incoming group call ringing, awaiting Accept/Decline.
    @Published var pendingIncomingCall: PendingGroupCall?
    /// Full call screen collapsed to the compact panel.
    @Published var callViewCollapsed = false
    @Published var micEnabled = true
    @Published var speakerEnabled = false
    /// Someone who left or couldn't connect can be rung again from this phone: always on the host; on a
    /// participant, while the host is in the call and its `.start` said it passes rings on.
    @Published private(set) var ringingAllowed = false

    /// Live WebRTC legs keyed by the remote participant's memberId.
    private var legs: [String: GroupCallLeg] = [:]
    /// Members who haven't joined by then are shown as not on the call (they missed or ignored the ring).
    private var joinWindowTask: Task<Void, Never>? = nil
    static let joinWindow: TimeInterval = 75
    /// The `.start` of the call in progress (ours, or the one we joined).
    private var activeStartControl: GroupCallControl?
    /// Calls we left while others carried on, by (local) groupId.
    @Published private(set) var recentCalls: [Int64: RecentGroupCall] = [:]
    static let rejoinWindow: TimeInterval = 2 * 3600
    /// Invitations that arrived before the cold-start ring was set up
    /// (NSE handoff path) — moved into the pending call once it rings.
    private var earlyHeldInvitations: [Int64: RcvCallInvitation] = [:]
    /// True between consuming the cold-start handoff record and the ring being
    /// set up (member loading is async) — invitations arriving in that window
    /// are buffered, not treated as 1:1 calls.
    private var coldStartRingInFlight = false
    /// The call's group roster, fetched directly via apiListMembers. NEVER use
    /// ChatModel.groupMembers here: ChatModel.loadGroupMembers only populates
    /// it when that group's chat is OPEN on screen (ChatModel.swift `chatId ==
    /// groupInfo.id` guard) — on cold start that silently yielded an empty
    /// roster ("1 of 1 on the call", no legs, stuck connecting).
    private var currentMembers: [GroupMember] = []
    /// CallKit UUID of the active group call (one CXCall for the whole group).
    private var groupCallKitUUID: UUID?
    private var reportedConnectedToCallKit = false
    private var ringTimeoutTask: Task<Void, Never>? = nil

    private init() {}

    // MARK: - Host: start a group call

    /// Fetch the group roster (directly — not via ChatModel, see currentMembers
    /// note), then build the call, broadcast the start signal, and establish legs.
    /// `memberIds`: the people chosen to ring, in order. Nil: everyone (up to the limit).
    func startGroupCall(groupInfo: GroupInfo, media: CallMediaType, memberIds: [String]? = nil) {
        guard Self.isEnabled, activeGroupCall == nil, pendingIncomingCall == nil else { return }
        Task {
            let members = await apiListMembers(groupInfo.groupId)
            await MainActor.run {
                self.currentMembers = members
                self.startGroupCallWithRoster(groupInfo: groupInfo, media: media, memberIds: memberIds)
            }
        }
    }

    private func startGroupCallWithRoster(groupInfo: GroupInfo, media: CallMediaType, memberIds: [String]?) {
        guard activeGroupCall == nil, pendingIncomingCall == nil else { return }
        let localMemberId = groupInfo.membership.memberId
        let instanceId = "\(groupInfo.groupId)-\(localMemberId)-\(Int(Date().timeIntervalSince1970))"
        var resolved = resolveCurrentMembers(excluding: localMemberId)
        if let memberIds {
            let byId = Dictionary(resolved.map { ($0.member.memberId, $0) }, uniquingKeysWith: { first, _ in first })
            resolved = Array(memberIds.compactMap { byId[$0] }.prefix(GROUP_CALL_MAX_PARTICIPANTS - 1))
            guard !resolved.isEmpty else {
                logger.warning("GroupCallCoordinator: none of the chosen members can be called, not starting")
                return
            }
        }

        let call = GroupCall.make(
            groupCallUUID: instanceId,
            groupId: groupInfo.groupId,
            groupName: groupInfo.displayName,
            localMember: groupInfo.membership,
            hostMemberId: localMemberId,
            localInitiated: true,
            media: media,
            members: resolved
        )
        resetCallUIState()
        activeGroupCall = call

        // One CXCall for the whole group (system treats user as on a call).
        if Self.usesCallKit {
            let uuid = UUID()
            groupCallKitUUID = uuid
            GroupCallKitRegistry.register(uuid)
            CallController.shared.startGroupCallKit(uuid: uuid, groupId: groupInfo.groupId, groupName: groupInfo.displayName)
        } else {
            // Manual session like increment 2 (confirmed two-way audio).
            configureAudioSessionForGroupCall()
        }

        let control = GroupCallControl(
            kind: .start,
            instanceId: instanceId,
            groupId: groupInfo.groupId,
            fromMemberId: localMemberId,
            media: media,
            participantMemberIds: resolved.map { $0.member.memberId },
            // Chosen people only: the others are not disturbed (older apps ring anyway).
            ringMemberIds: memberIds == nil ? nil : resolved.map { $0.member.memberId },
            relaysRings: true
        )
        activeStartControl = control
        recentCalls[groupInfo.groupId] = nil
        refreshRingingAllowed()
        logger.debug("GroupCallCoordinator: starting group call (\(resolved.count) participants, \(resolved.filter { $0.contact != nil }.count) callable)")
        // Members are dialled when they accept (their `.join`), so nobody is called
        // who isn't taking part, and no invitation races the ring.
        Task { await GroupCallSignaling.broadcast(control) }
        startJoinWindow()
    }

    /// After the ring window, members who never joined stop counting as pending.
    private func startJoinWindow() {
        joinWindowTask?.cancel()
        joinWindowTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.joinWindow * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, let call = self.activeGroupCall else { return }
                for p in call.participants where !p.joined && p.state == .invited {
                    call.updateLegState(memberId: p.memberId, .left)
                }
                // Expected a leg (the host's invitation, or a participant's offer) that never came.
                for p in call.participants where p.state == .connecting && self.legs[p.memberId] == nil {
                    call.updateLegState(memberId: p.memberId, .failed)
                }
                self.finishCallIfNoLegs()
            }
        }
    }

    // MARK: - Rejoin a call we left

    func canRejoin(groupId: Int64) -> Bool {
        recentCalls[groupId]?.canRejoin == true
    }

    /// Back into a call we left while others carried on: as its host again, or as a participant.
    func rejoinGroupCall(groupInfo: GroupInfo) {
        guard Self.isEnabled, activeGroupCall == nil, pendingIncomingCall == nil,
              let recent = recentCalls[groupInfo.groupId], recent.canRejoin else { return }
        recentCalls[groupInfo.groupId] = nil
        Task {
            let members = await apiListMembers(groupInfo.groupId)
            await MainActor.run {
                self.currentMembers = members
                if recent.wasHost {
                    self.rejoinAsHost(recent, groupInfo: groupInfo)
                } else {
                    self.resetCallUIState()
                    self.joinCall(recent.control, groupInfo: groupInfo, joinedMemberIds: recent.stillIn)
                }
            }
        }
    }

    /// The host rejoins: same call, dials everyone still on it (they take the host's invitation again).
    private func rejoinAsHost(_ recent: RecentGroupCall, groupInfo: GroupInfo) {
        guard activeGroupCall == nil, pendingIncomingCall == nil else { return }
        let localMemberId = groupInfo.membership.memberId
        let others = Set((recent.control.participantMemberIds ?? []) + recent.stillIn).subtracting([localMemberId])
        let ordered = recent.stillIn.subtracting([localMemberId]).sorted() + others.subtracting(recent.stillIn).sorted()
        let resolved = ordered.compactMap { id -> (member: GroupMember, contact: Contact?)? in
            guard let gm = member(forMemberId: id) else { return nil }
            return (gm, callableContact(for: gm))
        }
        let call = GroupCall.make(
            groupCallUUID: recent.control.instanceId,
            groupId: groupInfo.groupId,
            groupName: groupInfo.displayName,
            localMember: groupInfo.membership,
            hostMemberId: localMemberId,
            localInitiated: true,
            media: recent.control.media ?? .audio,
            members: resolved
        )
        resetCallUIState()
        activeGroupCall = call
        activeStartControl = recent.control
        refreshRingingAllowed()
        configureAudioSessionForGroupCall()
        // Tell the others we're back (they reset our row), then dial each of them again.
        let join = GroupCallControl(kind: .join, instanceId: recent.control.instanceId, groupId: groupInfo.groupId, fromMemberId: localMemberId)
        Task { await GroupCallSignaling.broadcast(join) }
        for id in recent.stillIn.sorted() { markJoined(id, in: call) }
        startJoinWindow()
        logger.debug("GroupCallCoordinator: rejoined our call as host (\(recent.stillIn.count) still on it)")
    }

    // MARK: - Inbound control

    /// Handle a hidden group-call control message received over the group.
    /// `ts` is the message timestamp (stale starts are ignored).
    func handleControl(_ control: GroupCallControl, groupInfo: GroupInfo?, at ts: Date = Date()) {
        guard Self.isEnabled, let groupInfo else { return }
        // The sender's groupId is its own local database id: use ours, or our `.join`/`.leave`
        // broadcasts would go to the wrong group (or none).
        var control = control
        control.groupId = groupInfo.groupId
        let localMemberId = groupInfo.membership.memberId
        // Ignore our own broadcasts echoed back.
        guard control.fromMemberId != localMemberId else { return }

        // A call we left: follow who is still on it, so the call button knows whether rejoining makes sense.
        if var recent = recentCalls[control.groupId] {
            if control.kind == .start && control.instanceId != recent.control.instanceId {
                recentCalls[control.groupId] = nil
            } else if control.instanceId == recent.control.instanceId {
                if control.kind == .join { recent.stillIn.insert(control.fromMemberId) }
                if control.kind == .leave { recent.stillIn.remove(control.fromMemberId) }
                recentCalls[control.groupId] = recent.canRejoin ? recent : nil
            }
        }

        switch control.kind {
        case .start:
            if let ringIds = control.ringMemberIds {
                // Someone rung again during a call. In that call: show them as ringing (if the host sent it).
                // Otherwise it rings here only if this phone is one of them.
                if let call = activeGroupCall, call.groupCallUUID == control.instanceId {
                    if control.fromMemberId == call.hostMemberId {
                        markRinging(ringIds.filter { $0 != localMemberId }, in: call)
                    }
                    return
                }
                guard ringIds.contains(localMemberId) else { return }
            }
            guard ts.timeIntervalSinceNow > -Self.startControlMaxAge else {
                logger.debug("GroupCallCoordinator: ignoring stale group-call start")
                return
            }
            guard activeGroupCall == nil, pendingIncomingCall == nil else { return }
            Task {
                // Fetch the roster directly (see currentMembers note).
                let members = await apiListMembers(groupInfo.groupId)
                await MainActor.run {
                    self.currentMembers = members
                    self.ringIncomingCall(control, groupInfo: groupInfo)
                }
            }

        case .join:
            // Still ringing here: remember who's in, to connect to them on accept.
            if var pending = pendingIncomingCall, pending.control.instanceId == control.instanceId {
                pending.joinedMemberIds.insert(control.fromMemberId)
                pendingIncomingCall = pending
                return
            }
            guard let call = activeGroupCall, call.groupCallUUID == control.instanceId else { return }
            markJoined(control.fromMemberId, in: call)

        case .leave:
            // Caller hung up while we were still ringing → missed call.
            if let pending = pendingIncomingCall,
               pending.control.instanceId == control.instanceId,
               pending.control.fromMemberId == control.fromMemberId {
                cancelPendingCall(remoteEnded: true)
                return
            }
            guard let call = activeGroupCall, call.groupCallUUID == control.instanceId else { return }
            call.markLeft(memberId: control.fromMemberId)
            if let leg = legs.removeValue(forKey: control.fromMemberId) {
                leg.shutdown(notifyPeer: false)
            }
            refreshRingingAllowed()
            // If the host left, legs between the others carry on; new legs can't be relayed any more.
            finishCallIfNoLegs()
        }
    }

    // MARK: - Cold start (app was killed; NSE persisted the start control)

    /// Ring a group call whose `.start` arrived while the app was killed — the
    /// NSE persisted it to group defaults. Called on app activation and lazily
    /// from claimInvitation. Safe to call repeatedly.
    func checkPersistedGroupCallStart() {
        guard Self.isEnabled, activeGroupCall == nil, pendingIncomingCall == nil, !coldStartRingInFlight else { return }
        guard let (control, _) = takePendingGroupCallStart(maxAge: Self.startControlMaxAge) else {
            rejectEarlyInvitations()
            return
        }
        guard let chat = ChatModel.shared.getGroupChat(control.groupId),
              case let .group(groupInfo, _) = chat.chatInfo else {
            rejectEarlyInvitations()
            return
        }
        logger.debug("GroupCallCoordinator: ringing persisted (cold-start) group call")
        coldStartRingInFlight = true
        Task {
            // Fetch the roster directly (see currentMembers note).
            let members = await apiListMembers(groupInfo.groupId)
            await MainActor.run {
                self.currentMembers = members
                self.coldStartRingInFlight = false
                self.ringIncomingCall(control, groupInfo: groupInfo)
                if self.pendingIncomingCall == nil && self.activeGroupCall == nil {
                    // Ring couldn't be set up — don't leave buffered invitations dangling.
                    self.rejectEarlyInvitations()
                }
            }
        }
    }

    // MARK: - Ring / Accept / Decline (consent)

    private func ringIncomingCall(_ control: GroupCallControl, groupInfo: GroupInfo) {
        guard activeGroupCall == nil, pendingIncomingCall == nil else { return }
        let callerName = member(forMemberId: control.fromMemberId)?.displayName
            ?? NSLocalizedString("Group member", comment: "group call caller fallback")
        var callKitUUID: UUID? = nil
        if Self.usesCallKit {
            let uuid = UUID()
            callKitUUID = uuid
            GroupCallKitRegistry.register(uuid)
            CallController.shared.reportNewIncomingGroupCall(
                uuid: uuid,
                groupName: groupInfo.displayName,
                callerName: callerName
            ) { error in
                if let error {
                    logger.error("GroupCallCoordinator: CallKit incoming report failed: \(error.localizedDescription)")
                }
            }
        }
        var pending = PendingGroupCall(
            control: control,
            groupInfo: groupInfo,
            groupName: groupInfo.displayName,
            callerName: callerName,
            callKitUUID: callKitUUID
        )
        // Absorb leg invitations that arrived before this ring was set up
        // (cold-start handoff path).
        if !earlyHeldInvitations.isEmpty {
            // Only the host's invitation belongs to this call; anything else is declined.
            let hostContactId = member(forMemberId: control.fromMemberId)?.memberContactId
            for (apiId, inv) in earlyHeldInvitations {
                if apiId == hostContactId {
                    pending.heldInvitations[apiId] = inv
                } else {
                    Task { try? await apiRejectCall(inv.contact) }
                }
            }
            earlyHeldInvitations.removeAll()
        }
        pendingIncomingCall = pending
        logger.debug("GroupCallCoordinator: ringing incoming group call")
        // Auto-decline if unanswered.
        ringTimeoutTask?.cancel()
        ringTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.ringTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.missPendingCall() }
        }
    }

    /// User accepted (in-app button or CallKit answer action).
    func acceptPendingCall() {
        guard let pending = pendingIncomingCall else { return }
        ringTimeoutTask?.cancel()
        pendingIncomingCall = nil
        resetCallUIState()
        groupCallKitUUID = pending.callKitUUID
        joinCall(pending.control, groupInfo: pending.groupInfo, joinedMemberIds: pending.joinedMemberIds)
        // Leg invitations that arrived while ringing (from the host, or an older client).
        for inv in pending.heldInvitations.values {
            _ = claimInvitation(inv)
        }
        logger.debug("GroupCallCoordinator: accepted incoming group call")
    }

    /// User declined (in-app button or CallKit end action while ringing).
    func declinePendingCall(fromCallKit: Bool = false) {
        guard let pending = pendingIncomingCall else { return }
        ringTimeoutTask?.cancel()
        pendingIncomingCall = nil
        rejectHeldInvitations(pending)
        if let uuid = pending.callKitUUID {
            GroupCallKitRegistry.unregister(uuid)
            if !fromCallKit {
                CallController.shared.reportGroupCallEnded(uuid: uuid, reason: .declinedElsewhere)
            }
        }
        // Tell the group we're not joining (callers see us as "left").
        let control = GroupCallControl(
            kind: .leave,
            instanceId: pending.control.instanceId,
            groupId: pending.control.groupId,
            fromMemberId: pending.groupInfo.membership.memberId
        )
        Task { await GroupCallSignaling.broadcast(control) }
        logger.debug("GroupCallCoordinator: declined incoming group call")
    }

    /// Ring timed out unanswered.
    private func missPendingCall() {
        guard let pending = pendingIncomingCall else { return }
        pendingIncomingCall = nil
        rejectHeldInvitations(pending)
        if let uuid = pending.callKitUUID {
            GroupCallKitRegistry.unregister(uuid)
            CallController.shared.reportGroupCallEnded(uuid: uuid, reason: .unanswered)
        }
        logger.debug("GroupCallCoordinator: incoming group call missed (timeout)")
    }

    /// Caller hung up while we were ringing.
    private func cancelPendingCall(remoteEnded: Bool) {
        guard let pending = pendingIncomingCall else { return }
        ringTimeoutTask?.cancel()
        pendingIncomingCall = nil
        rejectHeldInvitations(pending)
        if let uuid = pending.callKitUUID {
            GroupCallKitRegistry.unregister(uuid)
            CallController.shared.reportGroupCallEnded(uuid: uuid, reason: remoteEnded ? .remoteEnded : .failed)
        }
        logger.debug("GroupCallCoordinator: incoming group call cancelled by caller")
    }

    private func rejectEarlyInvitations() {
        let held = earlyHeldInvitations
        earlyHeldInvitations.removeAll()
        guard !held.isEmpty else { return }
        Task {
            for inv in held.values {
                do { try await apiRejectCall(inv.contact) }
                catch { logger.error("GroupCallCoordinator: apiRejectCall error: \(responseError(error))") }
            }
        }
    }

    private func rejectHeldInvitations(_ pending: PendingGroupCall) {
        let held = pending.heldInvitations
        guard !held.isEmpty else { return }
        Task {
            for inv in held.values {
                do { try await apiRejectCall(inv.contact) }
                catch { logger.error("GroupCallCoordinator: apiRejectCall error: \(responseError(error))") }
            }
        }
    }

    /// Build the call state for an accepted `.start` and join it.
    private func joinCall(_ control: GroupCallControl, groupInfo: GroupInfo, joinedMemberIds: Set<String> = []) {
        guard activeGroupCall == nil else { return }
        let localMemberId = groupInfo.membership.memberId
        // The host first, so it's never cut by the participant cap; the rest sorted, so every
        // device keeps the same members when there are more than the cap.
        let others = Set((control.participantMemberIds ?? []).filter { $0 != localMemberId && $0 != control.fromMemberId })
        let orderedIds = [control.fromMemberId] + others.sorted()
        let resolved = orderedIds.compactMap { id -> (member: GroupMember, contact: Contact?)? in
            guard let gm = member(forMemberId: id) else { return nil }
            return (gm, contact(for: gm))
        }
        let call = GroupCall.make(
            groupCallUUID: control.instanceId,
            groupId: control.groupId,
            groupName: groupInfo.displayName,
            localMember: groupInfo.membership,
            hostMemberId: control.fromMemberId,
            localInitiated: false,
            media: control.media ?? .audio,
            members: resolved,
            reachableWithoutContact: true
        )
        activeGroupCall = call
        activeStartControl = control
        recentCalls[groupInfo.groupId] = nil
        // The host is in the call by definition; its leg arrives as its 1:1 invitation.
        if let host = call.participant(memberId: control.fromMemberId) {
            host.joined = true
            call.updateLegState(memberId: host.memberId, .connecting)
        }
        logger.debug("GroupCallCoordinator: joined group call (\(resolved.count) participants)")
        // Tell others we're in: the host dials us; participants below us offer.
        let join = GroupCallControl(
            kind: .join,
            instanceId: control.instanceId,
            groupId: control.groupId,
            fromMemberId: localMemberId
        )
        Task { await GroupCallSignaling.broadcast(join) }
        for id in joinedMemberIds.sorted() { markJoined(id, in: call) }
        startJoinWindow()
    }

    // MARK: - Mesh legs

    /// A member is in the call (their `.join`, or the host's roster): add them if needed and connect.
    private func markJoined(_ memberId: String, in call: GroupCall) {
        guard memberId != call.localMemberId else { return }
        // Only people on the call's roster join; anyone the caller left out is ignored.
        let onRoster = memberId == call.hostMemberId || activeStartControl?.participantMemberIds?.contains(memberId) == true
        if call.participant(memberId: memberId) == nil, onRoster, let gm = member(forMemberId: memberId) {
            let c = call.isHost ? callableContact(for: gm) : contact(for: gm)
            call.addParticipant(GroupCallParticipant(
                memberId: gm.memberId,
                groupMemberId: gm.groupMemberId,
                contact: c,
                displayName: gm.displayName,
                image: gm.image,
                state: call.isHost && c == nil ? .unreachable : .invited
            ))
        }
        guard let p = call.participant(memberId: memberId) else { return }
        ringTimeouts.removeValue(forKey: memberId)?.cancel()
        if p.state == .left || p.state == .failed {
            // Back after leaving (rejoined): drop anything left of the old leg and set up a new one.
            if let old = legs.removeValue(forKey: memberId) { old.shutdown(notifyPeer: false) }
            p.state = .invited
        }
        p.joined = true
        connect(to: p, in: call)
    }

    /// Open the leg to a member who has joined, when this side is the one that starts it:
    /// - the host dials every participant (1:1 call API) and tells them who's already in;
    /// - between two participants, the lower memberId offers, relayed through the host.
    private func connect(to p: GroupCallParticipant, in call: GroupCall) {
        guard p.joined, legs[p.memberId] == nil, p.state != .left else { return }
        if call.isHost {
            guard let contact = p.contact else {
                call.updateLegState(memberId: p.memberId, .unreachable)
                return
            }
            let leg = GroupCallLeg(memberId: p.memberId, transport: .contact(contact), media: call.initialMedia, coordinator: self)
            legs[p.memberId] = leg
            leg.startOutgoing()
            call.updateLegState(memberId: p.memberId, .connecting)
            // Who's already in, so the joiner can offer to those above it.
            let inCall = call.participants
                .filter { $0.joined && $0.memberId != p.memberId && $0.contact != nil && $0.state != .left }
                .map { $0.memberId }
            if !inCall.isEmpty {
                let roster = GroupCallSignal(kind: .roster, instanceId: call.groupCallUUID, fromMemberId: call.localMemberId, toMemberId: p.memberId, memberIds: inCall)
                Task { await GroupCallSignaling.send(roster, to: contact) }
            }
        } else if p.memberId == call.hostMemberId {
            return // the host dials us
        } else if call.localMemberId < p.memberId {
            guard let hostContact = call.participant(memberId: call.hostMemberId)?.contact else { return }
            let leg = GroupCallLeg(
                memberId: p.memberId,
                transport: .relayed(host: hostContact, instanceId: call.groupCallUUID, localMemberId: call.localMemberId),
                media: call.initialMedia,
                coordinator: self
            )
            legs[p.memberId] = leg
            leg.startRelayedOffer()
            call.updateLegState(memberId: p.memberId, .connecting)
        } else if p.state == .invited {
            call.updateLegState(memberId: p.memberId, .connecting) // they offer to us
        }
    }

    /// A hidden relayed signal arrived on a direct contact chat (routed from SimpleXAPI).
    func handleSignal(_ signal: GroupCallSignal, from contact: Contact) {
        guard Self.isEnabled, let call = activeGroupCall, signal.instanceId == call.groupCallUUID else { return }
        if signal.kind == .ring {
            // A participant asks the host to ring someone again: only from a member in the call, on their own chat.
            guard call.isHost, signal.toMemberId == call.localMemberId,
                  let src = call.participant(memberId: signal.fromMemberId), src.contact?.apiId == contact.apiId,
                  src.joined, src.state.isLive
            else { return }
            ringAsHost(signal.memberIds ?? [], in: call)
            return
        }
        if call.isHost {
            // Pass it on, from a participant (checked against the chat it came on) to another one.
            // Not gated on having seen the target's `.join` here: participants only signal members
            // whose join they saw, and that join may simply reach the host a moment later.
            guard signal.kind != .roster, signal.toMemberId != call.localMemberId,
                  let src = call.participant(memberId: signal.fromMemberId), src.contact?.apiId == contact.apiId,
                  src.joined, src.state != .left, src.state != .failed,
                  let dst = call.participant(memberId: signal.toMemberId), dst.state != .left, let dstContact = dst.contact
            else { return }
            Task { await GroupCallSignaling.send(signal, to: dstContact) }
            return
        }
        // Participants only take signals passed on by the host and addressed to them, and not from
        // members who have left the call or whose leg failed.
        guard call.participant(memberId: call.hostMemberId)?.contact?.apiId == contact.apiId,
              signal.toMemberId == call.localMemberId, signal.fromMemberId != call.localMemberId,
              signal.fromMemberId != call.hostMemberId || signal.kind == .roster
        else { return }
        // An offer from a member who left is them rejoining: the host only passes it on after their `.join`.
        if signal.kind != .roster, signal.kind != .offer, let from = call.participant(memberId: signal.fromMemberId),
           from.state == .left || from.state == .failed {
            return
        }
        switch signal.kind {
        case .ring:
            return
        case .roster:
            for id in (signal.memberIds ?? []).sorted() { markJoined(id, in: call) }
        case .offer:
            guard signal.fromMemberId < call.localMemberId, let sdp = signal.sdp, let key = signal.aesKey else { return }
            markJoined(signal.fromMemberId, in: call)
            if let stale = legs[signal.fromMemberId], stale.client != nil, call.participant(memberId: signal.fromMemberId)?.state != .connecting {
                legs.removeValue(forKey: signal.fromMemberId)
                stale.shutdown(notifyPeer: false)
            }
            guard legs[signal.fromMemberId] == nil, call.participant(memberId: signal.fromMemberId) != nil,
                  let hostContact = call.participant(memberId: call.hostMemberId)?.contact else { return }
            let leg = GroupCallLeg(
                memberId: signal.fromMemberId,
                transport: .relayed(host: hostContact, instanceId: call.groupCallUUID, localMemberId: call.localMemberId),
                media: call.initialMedia,
                coordinator: self
            )
            legs[signal.fromMemberId] = leg
            leg.acceptOffer(sdp: sdp, iceCandidates: signal.iceCandidates ?? "", key: key)
            call.updateLegState(memberId: signal.fromMemberId, .connecting)
        case .answer:
            guard let sdp = signal.sdp else { return }
            legs[signal.fromMemberId]?.acceptAnswer(sdp: sdp, iceCandidates: signal.iceCandidates ?? "")
        case .ice:
            guard let ice = signal.iceCandidates else { return }
            legs[signal.fromMemberId]?.addIce(ice)
        case .end:
            guard let leg = legs.removeValue(forKey: signal.fromMemberId) else { return }
            leg.shutdown(notifyPeer: false)
            call.updateLegState(memberId: signal.fromMemberId, .left)
            finishCallIfNoLegs()
        }
    }

    private func contactLeg(_ apiId: Int64) -> GroupCallLeg? {
        legs.values.first { $0.contactApiId == apiId }
    }

    // MARK: - Inbound 1:1 call events (claim hooks, called from SimpleXAPI)
    // Each returns true when the event belongs to a group-call leg (the normal
    // 1:1 handling must then be skipped). All are no-ops unless a group call
    // is pending/active, so the 1:1 path is untouched in normal operation.

    func claimInvitation(_ invitation: RcvCallInvitation) -> Bool {
        guard Self.isEnabled else { return false }
        let apiId = invitation.contact.apiId
        // Cold-start handoff: a fresh group-call start was persisted by the NSE
        // but the ring isn't set up yet. Buffer this invitation (it's most
        // likely a leg of that call) and kick off the ring — it is absorbed
        // when the ring appears, or rejected if the record turns out stale.
        if activeGroupCall == nil, pendingIncomingCall == nil,
           coldStartRingInFlight || hasFreshPendingGroupCallStart(maxAge: Self.startControlMaxAge) {
            earlyHeldInvitations[apiId] = invitation
            checkPersistedGroupCallStart()
            return true
        }
        // While ringing: hold leg invitations from expected members so they
        // never ring as 1:1 calls; absorbed on accept, rejected on decline.
        if var pending = pendingIncomingCall {
            if member(forMemberId: pending.control.fromMemberId)?.memberContactId == apiId {
                pending.heldInvitations[apiId] = invitation
                pendingIncomingCall = pending
                logger.debug("GroupCallCoordinator: held a leg invitation while ringing")
                return true
            }
            return false
        }
        guard let call = activeGroupCall else { return false }
        // Only the host dials participants. Anything else (another member who is also a contact,
        // or any invitation on the host) rings as a normal 1:1 call rather than joining silently.
        guard !call.isHost,
              let p = call.participant(memberId: call.hostMemberId), p.contact?.apiId == apiId
        else { return false }
        guard legs[p.memberId] == nil else { return true } // duplicate invitation; claim + ignore
        let leg = GroupCallLeg(memberId: p.memberId, transport: .contact(invitation.contact), media: call.initialMedia, coordinator: self)
        legs[p.memberId] = leg
        p.joined = true
        leg.startIncoming(invitation)
        call.updateLegState(memberId: p.memberId, .connecting)
        return true
    }

    func claimOffer(_ contact: Contact, offer: WebRTCSession, sharedKey: String?) -> Bool {
        guard Self.isEnabled, activeGroupCall != nil, let leg = contactLeg(contact.apiId) else { return false }
        leg.acceptOffer(sdp: offer.rtcSession, iceCandidates: offer.rtcIceCandidates, key: sharedKey)
        return true
    }

    func claimAnswer(_ contact: Contact, answer: WebRTCSession) -> Bool {
        guard Self.isEnabled, activeGroupCall != nil, let leg = contactLeg(contact.apiId) else { return false }
        leg.acceptAnswer(sdp: answer.rtcSession, iceCandidates: answer.rtcIceCandidates)
        return true
    }

    func claimExtraInfo(_ contact: Contact, extraInfo: WebRTCExtraInfo) -> Bool {
        guard Self.isEnabled, activeGroupCall != nil, let leg = contactLeg(contact.apiId) else { return false }
        leg.addIce(extraInfo.rtcIceCandidates)
        return true
    }

    func claimCallEnded(_ contact: Contact) -> Bool {
        guard Self.isEnabled, let call = activeGroupCall, let leg = contactLeg(contact.apiId) else { return false }
        legs.removeValue(forKey: leg.memberId)
        leg.shutdown(notifyPeer: false)
        call.markLeft(memberId: leg.memberId)
        finishCallIfNoLegs()
        return true
    }

    // MARK: - Leg lifecycle feedback

    func legConnected(_ leg: GroupCallLeg, info: ConnectionInfo?) {
        guard let call = activeGroupCall else { return }
        call.updateLegState(memberId: leg.memberId, .connected)
        if let p = call.participant(memberId: leg.memberId) {
            p.connectionInfo = info ?? p.connectionInfo
        }
        refreshRingingAllowed()
        // Apply current mute state to legs that connect later.
        if !micEnabled {
            leg.client?.setAudioEnabled(false)
        }
        // Report the group call connected to CallKit once (outgoing side).
        if call.localInitiated, !reportedConnectedToCallKit, let uuid = groupCallKitUUID {
            reportedConnectedToCallKit = true
            CallController.shared.reportGroupCallConnected(uuid: uuid)
        }
    }

    func legClosed(_ leg: GroupCallLeg, failed: Bool) {
        guard let call = activeGroupCall else { return }
        if legs[leg.memberId] === leg {
            legs.removeValue(forKey: leg.memberId)
        }
        call.updateLegState(memberId: leg.memberId, failed ? .failed : .left)
        refreshRingingAllowed()
        finishCallIfNoLegs()
    }

    /// Ends the call here once no leg is open and none is still being set up. On the host, members
    /// who can still accept the ring keep it open (until the join window closes).
    private func finishCallIfNoLegs() {
        guard let call = activeGroupCall, legs.isEmpty else { return }
        let waiting = call.participants.contains { p in
            p.state == .connecting || (call.isHost && p.state == .invited && p.isCallable)
        }
        if !waiting {
            logger.debug("GroupCallCoordinator: all legs closed, finishing call")
            cleanupAfterCall(callKitReason: .remoteEnded)
        }
    }

    // MARK: - In-call controls

    func setMicEnabled(_ enabled: Bool) {
        micEnabled = enabled
        for leg in legs.values {
            leg.client?.setAudioEnabled(enabled)
        }
    }

    func setSpeakerEnabled(_ enabled: Bool) {
        speakerEnabled = enabled
        legs.values.compactMap { $0.client }.first?.setSpeakerEnabledAndConfigureSession(enabled)
    }

    // MARK: - End (local user hangs up)

    func endGroupCall(fromCallKit: Bool = false) {
        guard let call = activeGroupCall else { return }
        // Route through CallKit so the system call ends too; its end action
        // calls back here with fromCallKit=true to do the actual teardown.
        if !fromCallKit, let uuid = groupCallKitUUID {
            CallController.shared.requestEndGroupCallKit(uuid: uuid)
            return
        }
        let control = GroupCallControl(
            kind: .leave,
            instanceId: call.groupCallUUID,
            groupId: call.groupId,
            fromMemberId: call.localMemberId
        )
        Task { await GroupCallSignaling.broadcast(control) }
        // Others may carry on without us: remember the call so the group's call button can rejoin it.
        if let start = activeStartControl {
            var stillIn = Set(call.participants.filter { $0.state.isLive || $0.state == .connecting }.map { $0.memberId })
            if !call.isHost { stillIn.insert(call.hostMemberId) }
            let recent = RecentGroupCall(control: start, wasHost: call.isHost, stillIn: stillIn, leftAt: Date())
            if call.isHost || call.participant(memberId: call.hostMemberId)?.state.isLive == true, recent.canRejoin {
                recentCalls[call.groupId] = recent
            }
        }
        for leg in legs.values {
            leg.shutdown(notifyPeer: true)
        }
        legs.removeAll()
        cleanupAfterCall(callKitReason: nil, reportToCallKit: false)
        logger.debug("GroupCallCoordinator: ended group call")
    }

    /// CallKit routed an end/decline action for one of our UUIDs.
    /// Returns true when handled.
    func handleCallKitEnd(uuid: UUID) -> Bool {
        if let pending = pendingIncomingCall, pending.callKitUUID == uuid {
            declinePendingCall(fromCallKit: true)
            return true
        }
        if groupCallKitUUID == uuid {
            endGroupCall(fromCallKit: true)
            return true
        }
        return false
    }

    private func cleanupAfterCall(callKitReason: CXCallEndedReason?, reportToCallKit: Bool = true) {
        if let uuid = groupCallKitUUID {
            GroupCallKitRegistry.unregister(uuid)
            if reportToCallKit, let reason = callKitReason {
                CallController.shared.reportGroupCallEnded(uuid: uuid, reason: reason)
            }
        }
        joinWindowTask?.cancel()
        joinWindowTask = nil
        ringTimeouts.values.forEach { $0.cancel() }
        ringTimeouts = [:]
        lastRingAt = [:]
        activeStartControl = nil
        let wasCallKitManaged = groupCallKitUUID != nil && Self.usesCallKit
        groupCallKitUUID = nil
        reportedConnectedToCallKit = false
        activeGroupCall = nil
        currentMembers = []
        refreshRingingAllowed()
        resetCallUIState()
        // We own the session (group calls don't use CallKit) — restore defaults.
        if !wasCallKitManaged {
            restoreAudioSession()
        }
    }

    private func resetCallUIState() {
        callViewCollapsed = false
        micEnabled = true
        speakerEnabled = false
        setSpeakingIndicatorsActive(false)
    }

    // MARK: - Ring someone again

    /// Per member: back to "left" if they haven't joined when the ring window is over.
    private var ringTimeouts: [String: Task<Void, Never>] = [:]
    private var lastRingAt: [String: Date] = [:]
    static let ringAgainInterval: TimeInterval = 15

    /// Whether this person's tile offers Ring: they left or couldn't connect, and this phone may ring them.
    func canRing(_ p: GroupCallParticipant) -> Bool {
        guard ringingAllowed, let call = activeGroupCall, p.state == .left || p.state == .failed else { return false }
        // The host dials whoever accepts, so it needs a direct contact with them.
        return !call.isHost || p.contact != nil
    }

    /// Ring someone again, like FaceTime: the host sends the call's `.start` once more, for them only; a
    /// participant asks the host to.
    func ringAgain(memberId: String) {
        guard let call = activeGroupCall, let p = call.participant(memberId: memberId), canRing(p) else { return }
        if call.isHost {
            ringAsHost([memberId], in: call)
            return
        }
        guard !recentlyRung(memberId), let hostContact = call.participant(memberId: call.hostMemberId)?.contact else { return }
        lastRingAt[memberId] = Date()
        let signal = GroupCallSignal(
            kind: .ring,
            instanceId: call.groupCallUUID,
            fromMemberId: call.localMemberId,
            toMemberId: call.hostMemberId,
            memberIds: [memberId]
        )
        Task { await GroupCallSignaling.send(signal, to: hostContact) }
        markRinging([memberId], in: call)
    }

    /// On the host: ring these members again, those who left or couldn't connect and weren't rung just now.
    private func ringAsHost(_ memberIds: [String], in call: GroupCall) {
        guard call.isHost, var control = activeStartControl else { return }
        let ids = memberIds.filter { id in
            guard let p = call.participant(memberId: id), p.contact != nil, p.state == .left || p.state == .failed else { return false }
            return !recentlyRung(id)
        }
        guard !ids.isEmpty else { return }
        for id in ids { lastRingAt[id] = Date() }
        control.ringMemberIds = ids
        control.relaysRings = true
        Task { await GroupCallSignaling.broadcast(control) }
        markRinging(ids, in: call)
    }

    private func recentlyRung(_ memberId: String) -> Bool {
        if let last = lastRingAt[memberId], Date().timeIntervalSince(last) < Self.ringAgainInterval { return true }
        return false
    }

    /// Show them as ringing ("ringing…"); back to "left" if they haven't joined after the ring window.
    private func markRinging(_ memberIds: [String], in call: GroupCall) {
        let instanceId = call.groupCallUUID
        for id in memberIds {
            guard let p = call.participant(memberId: id), p.state == .left || p.state == .failed else { continue }
            // Anything left of their old leg, so a new one can be set up when they join.
            if let old = legs.removeValue(forKey: id) { old.shutdown(notifyPeer: false) }
            call.updateLegState(memberId: id, .invited)
            ringTimeouts[id]?.cancel()
            ringTimeouts[id] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.joinWindow * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, let call = self.activeGroupCall, call.groupCallUUID == instanceId else { return }
                    self.ringTimeouts[id] = nil
                    if call.participant(memberId: id)?.state == .invited {
                        call.updateLegState(memberId: id, .left)
                        self.finishCallIfNoLegs()
                    }
                }
            }
        }
    }

    private func refreshRingingAllowed() {
        var allowed = false
        if let call = activeGroupCall {
            allowed = call.isHost
                || (activeStartControl?.relaysRings == true && call.participant(memberId: call.hostMemberId)?.state.isLive == true)
        }
        if ringingAllowed != allowed { ringingAllowed = allowed }
    }

    // MARK: - Who is talking

    private var speakingTask: Task<Void, Never>? = nil
    /// By memberId; "" is this user.
    private var speakingDetectors: [String: SpeakingDetector] = [:]
    private var energyMeters: [String: AudioEnergyMeter] = [:]

    /// The call screen calls this while it's showing: every 0.3 s, each leg's received audio level (and this
    /// user's microphone level) decides whose picture gets the speaking ring.
    func setSpeakingIndicatorsActive(_ active: Bool) {
        speakingTask?.cancel()
        speakingTask = nil
        speakingDetectors = [:]
        energyMeters = [:]
        if let call = activeGroupCall {
            call.localSpeaking = false
            for p in call.participants where p.speaking { p.speaking = false }
        }
        guard active, activeGroupCall != nil else { return }
        speakingTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.updateSpeaking()
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    private func updateSpeaking() async {
        guard let call = activeGroupCall, UIApplication.shared.applicationState == .active else { return }
        let now = Date().timeIntervalSince1970
        var localSender: (RTCPeerConnection, RTCRtpSender)? = nil
        for p in call.participants {
            guard p.state.isLive,
                  let connection = legs[p.memberId]?.client?.activeCall?.connection,
                  let audio = connection.transceivers.first(where: { $0.mediaType == .audio })
            else {
                setSpeaking(p, false)
                continue
            }
            if localSender == nil { localSender = (connection, audio.sender) }
            let report = await connection.statistics(for: audio.receiver)
            let level = audioLevel(in: report, type: "inbound-rtp", key: p.memberId) ?? 0
            setSpeaking(p, speakingDetectors[p.memberId, default: SpeakingDetector()].update(level: level, at: now))
        }
        var localLevel = 0.0
        if micEnabled, let local = localSender {
            let report = await local.0.statistics(for: local.1)
            localLevel = audioLevel(in: report, type: "media-source", key: "") ?? 0
        }
        let speaking = speakingDetectors["", default: SpeakingDetector()].update(level: micEnabled ? localLevel : 0, at: now)
        if call.localSpeaking != speaking { call.localSpeaking = speaking }
    }

    private func setSpeaking(_ p: GroupCallParticipant, _ speaking: Bool) {
        if p.speaking != speaking { p.speaking = speaking }
        if !speaking && !p.state.isLive { speakingDetectors[p.memberId] = nil }
    }

    /// The audio level of the first audio stat of `type`: the average since the last sample when WebRTC gives
    /// running totals, otherwise its momentary `audioLevel`.
    private func audioLevel(in report: RTCStatisticsReport, type: String, key: String) -> Double? {
        guard let stat = report.statistics.values.first(where: { s in
            s.type == type && (s.values["kind"] as? String ?? "audio") == "audio"
        }) else { return nil }
        if let energy = (stat.values["totalAudioEnergy"] as? NSNumber)?.doubleValue,
           let duration = (stat.values["totalSamplesDuration"] as? NSNumber)?.doubleValue {
            return energyMeters[key, default: AudioEnergyMeter()].level(energy: energy, duration: duration)
        }
        return (stat.values["audioLevel"] as? NSNumber)?.doubleValue
    }

    // MARK: - Shared audio session (coordinator-owned, non-CallKit mode)

    /// Group calls don't use CallKit (see `usesCallKit`), so drive the shared
    /// session manually — exactly the increment-2 path that gave confirmed
    /// two-way audio. Idempotent; safe to call as legs come up.
    func configureAudioSessionForGroupCall() {
        guard !Self.usesCallKit else { return }
        let s = RTCAudioSession.sharedInstance()
        s.useManualAudio = false
        s.isAudioEnabled = true
    }

    /// Mirror of WebRTCClient.audioSessionToDefaults(), run exactly once after
    /// the last leg closes (legs themselves never touch the session).
    private func restoreAudioSession() {
        DispatchQueue.global(qos: .utility).async {
            let s = RTCAudioSession.sharedInstance()
            s.lockForConfiguration()
            defer { s.unlockForConfiguration() }
            do {
                try s.setCategory(AVAudioSession.Category.ambient.rawValue)
                try s.setMode(AVAudioSession.Mode.default.rawValue)
                try s.overrideOutputAudioPort(.none)
                try s.setActive(false)
                logger.debug("GroupCallCoordinator: audio session restored to defaults")
            } catch {
                logger.error("GroupCallCoordinator: restore audio session error: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Member / contact resolution

    private func resolveCurrentMembers(excluding localMemberId: String) -> [(member: GroupMember, contact: Contact?)] {
        currentMembers
            .filter { $0.memberId != localMemberId && $0.memberCurrent }
            .map { (member: $0, contact: callableContact(for: $0)) }
    }

    private func member(forMemberId memberId: String) -> GroupMember? {
        currentMembers.first { $0.memberId == memberId }
            ?? ChatModel.shared.groupMembers.first { $0.wrapped.memberId == memberId }?.wrapped
    }

    func contact(for member: GroupMember) -> Contact? {
        guard let cid = member.memberContactId,
              let chat = ChatModel.shared.getContactChat(cid),
              case let .direct(contact) = chat.chatInfo else { return nil }
        return contact
    }

    /// The host's contact with a member it may call. Every key of a group call travels through the host's
    /// direct chats (its own legs, and the keys it passes between participants), so the host only calls
    /// members whose chat with it is quantum resistant (ios-alignment-32). Others count as having no contact.
    func callableContact(for member: GroupMember) -> Contact? {
        guard let c = contact(for: member), c.activeConn?.connPQEnabled == true else { return nil }
        return c
    }
}

// MARK: - GroupCallLeg

/// How a leg's signaling travels.
enum GroupCallLegTransport {
    /// Host ↔ participant: the 1:1 call API over their direct contact.
    case contact(Contact)
    /// Participant ↔ participant: GroupCallSignal messages, passed on by the host.
    case relayed(host: Contact, instanceId: String, localMemberId: String)
}

/// One WebRTC leg of a group call: its own WebRTCClient (groupLegMode) + its own command
/// processor, driven like a 1:1 call. Commands and outgoing signals each run in order.
@MainActor
final class GroupCallLeg {
    let memberId: String
    let transport: GroupCallLegTransport
    let media: CallMediaType
    let processor = WebRTCCommandProcessor()
    private(set) var client: WebRTCClient?
    private(set) var sharedKey: String?
    private weak var coordinator: GroupCallCoordinator?
    private var shuttingDown = false
    private var isConnected = false
    /// Lost after connecting; shown as failed if the leg then closes.
    private var dropped = false
    private var connectTimeoutTask: Task<Void, Never>? = nil
    /// Their offer is waiting for call servers or the relay question; extra ICE candidates are held until it's in.
    private var offerPending = false
    private var heldIce: [String] = []
    /// Keep WebRTC commands, and signals sent for this leg, in the order they were made.
    private var lastCommand: Task<Void, Never>? = nil
    private var lastSend: Task<Void, Never>? = nil

    /// Give up on a leg that hasn't connected after this long (and withdraw a 1:1 invitation,
    /// so a callee who opens the app much later doesn't find it ringing as a 1:1 call).
    static let connectTimeout: TimeInterval = 90

    init(memberId: String, transport: GroupCallLegTransport, media: CallMediaType, coordinator: GroupCallCoordinator) {
        self.memberId = memberId
        self.transport = transport
        self.media = media
        self.coordinator = coordinator
    }

    var contactApiId: Int64? {
        if case let .contact(contact) = transport { return contact.apiId }
        return nil
    }

    private func makeClient() {
        guard client == nil else { return }
        // groupLegMode at init: the client must never mutate the shared audio
        // session (flags or teardown) — see the no-audio bug this caused.
        let c = WebRTCClient({ [weak self] msg in
            await MainActor.run { self?.handleResponse(msg) }
        }, .constant(nil), groupLegMode: true)
        client = c
        coordinator?.configureAudioSessionForGroupCall()
        Task { await processor.setClient(c) }
    }

    private func command(_ c: WCallCommand) {
        let prev = lastCommand
        lastCommand = Task { [processor] in
            await prev?.value
            await processor.processCommand(c)
        }
    }

    private func armConnectTimeout() {
        connectTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.connectTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, !self.isConnected, !self.shuttingDown else { return }
                logger.debug("GroupCallLeg: leg didn't connect in time, closing it")
                self.coordinator?.legClosed(self, failed: true)
                self.shutdown(notifyPeer: true)
            }
        }
    }

    /// Host → participant: capabilities → (response) apiSendCallInvitation(contact).
    func startOutgoing() {
        makeClient()
        command(.capabilities(media: media))
        armConnectTimeout()
    }

    /// Participant, invited by the host: start WebRTC → (response) offer → apiSendCallOffer(contact).
    func startIncoming(_ invitation: RcvCallInvitation) {
        sharedKey = invitation.sharedKey
        startOffer(key: invitation.sharedKey)
    }

    /// Participant → a participant above it: a fresh media key, then WebRTC makes the offer,
    /// which goes to them through the host.
    func startRelayedOffer() {
        guard let key = GroupCallSignaling.makeMediaKey() else {
            logger.error("GroupCallLeg: no random bytes for a media key")
            coordinator?.legClosed(self, failed: true)
            return
        }
        sharedKey = key
        armConnectTimeout()
        startOffer(key: key)
    }

    /// `.start` makes this side's WebRTC offer (the `.offer` response).
    private func startOffer(key: String?) {
        makeClient()
        Task {
            await CallIceServers.shared.prepareForCall()
            if shuttingDown { return }
            let iceServers = getIceServers()
            guard let useRelay = await relayPolicy(for: iceServers, while: { [weak self] in self.map { !$0.shuttingDown } ?? false }) else {
                refuseWithoutRelay()
                return
            }
            if shuttingDown { return }
            command(.start(media: media, aesKey: key, iceServers: iceServers, relay: useRelay))
        }
    }

    /// Their WebRTC offer arrived (from the participant via 1:1, or relayed): answer it.
    func acceptOffer(sdp: String, iceCandidates: String, key: String?) {
        sharedKey = key
        makeClient()
        if case .relayed = transport, connectTimeoutTask == nil { armConnectTimeout() }
        offerPending = true
        Task {
            defer { offerPending = false; heldIce = [] }
            await CallIceServers.shared.prepareForCall()
            if shuttingDown { return }
            let iceServers = getIceServers()
            guard let useRelay = await relayPolicy(for: iceServers, while: { [weak self] in self.map { !$0.shuttingDown } ?? false }) else {
                refuseWithoutRelay()
                return
            }
            if shuttingDown { return }
            command(.offer(offer: sdp, iceCandidates: iceCandidates, media: media, aesKey: key, iceServers: iceServers, relay: useRelay))
            // Extra candidates that arrived meanwhile, in order, after the offer.
            while !heldIce.isEmpty {
                let held = heldIce
                heldIce = []
                for ice in held { command(.ice(iceCandidates: ice)) }
            }
        }
    }

    func acceptAnswer(sdp: String, iceCandidates: String) {
        command(.answer(answer: sdp, iceCandidates: iceCandidates))
    }

    func addIce(_ iceCandidates: String) {
        // Their offer is still waiting (call servers or the relay question): keep these until it's in.
        if offerPending {
            heldIce.append(iceCandidates)
            return
        }
        command(.ice(iceCandidates: iceCandidates))
    }

    /// "Always use relay" with no relay available, and the user didn't choose to connect directly.
    private func refuseWithoutRelay() {
        guard !shuttingDown else { return }
        logger.debug("GroupCallLeg: no relay available and the user chose not to connect directly")
        coordinator?.legClosed(self, failed: true)
        shutdown(notifyPeer: true)
    }

    /// Close this leg. Never touches the shared audio session (groupLegMode).
    func shutdown(notifyPeer: Bool) {
        guard !shuttingDown else { return }
        shuttingDown = true
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        let client = self.client
        let prev = lastCommand
        Task { [processor] in
            await prev?.value
            await processor.processCommand(.end)
            await processor.setClient(nil)
            client?.endCall()
        }
        guard notifyPeer else { return }
        switch transport {
        case let .contact(contact):
            Task {
                do { try await apiEndCall(contact) }
                catch { logger.error("GroupCallLeg: apiEndCall error: \(responseError(error))") }
            }
        case .relayed:
            sendSignal(.end)
        }
    }

    /// Relayed legs: send a signal for this leg to the host, which passes it on.
    private func sendSignal(_ kind: GroupCallSignalKind, sdp: String? = nil, iceCandidates: String? = nil, aesKey: String? = nil) {
        guard case let .relayed(host, instanceId, localMemberId) = transport else { return }
        let signal = GroupCallSignal(kind: kind, instanceId: instanceId, fromMemberId: localMemberId, toMemberId: memberId, sdp: sdp, iceCandidates: iceCandidates, aesKey: aesKey)
        let prev = lastSend
        lastSend = Task {
            await prev?.value
            await GroupCallSignaling.send(signal, to: host)
        }
    }

    // MARK: per-leg response loop (mirrors ActiveCallView.processRtcMessage)

    private func handleResponse(_ msg: WVAPIMessage) {
        guard !shuttingDown else { return }
        switch msg.resp {
        case let .capabilities(capabilities):
            guard case let .contact(contact) = transport else { return }
            let callType = CallType(media: media, capabilities: capabilities)
            Task {
                do { try await apiSendCallInvitation(contact, callType) }
                catch { logger.error("GroupCallLeg: apiSendCallInvitation error: \(responseError(error))") }
            }
        case let .offer(offer, iceCandidates, capabilities):
            switch transport {
            case let .contact(contact):
                Task {
                    do { try await apiSendCallOffer(contact, offer, iceCandidates, media: media, capabilities: capabilities) }
                    catch { logger.error("GroupCallLeg: apiSendCallOffer error: \(responseError(error))") }
                }
            case .relayed:
                sendSignal(.offer, sdp: offer, iceCandidates: iceCandidates, aesKey: sharedKey)
            }
        case let .answer(answer, iceCandidates):
            switch transport {
            case let .contact(contact):
                Task {
                    do { try await apiSendCallAnswer(contact, answer, iceCandidates) }
                    catch { logger.error("GroupCallLeg: apiSendCallAnswer error: \(responseError(error))") }
                }
            case .relayed:
                sendSignal(.answer, sdp: answer, iceCandidates: iceCandidates)
            }
        case let .ice(iceCandidates):
            switch transport {
            case let .contact(contact):
                Task {
                    do { try await apiSendCallExtraInfo(contact, iceCandidates) }
                    catch { logger.error("GroupCallLeg: apiSendCallExtraInfo error: \(responseError(error))") }
                }
            case .relayed:
                sendSignal(.ice, iceCandidates: iceCandidates)
            }
        case let .connection(state):
            let status = state.connectionState
            if status == "connected" {
                isConnected = true
                dropped = false
                connectTimeoutTask?.cancel()
                coordinator?.legConnected(self, info: nil)
            } else if isConnected && (status == "disconnected" || status == "failed") {
                // A drop the leg may recover from: the client waits 30 s (restarting
                // ICE) and closes the leg if it doesn't recover.
                dropped = true
            } else if status == "failed" || status == "closed" {
                coordinator?.legClosed(self, failed: status == "failed" || dropped)
            }
            // Same call-history rule as 1:1 calls (see ActiveCallView); relayed legs have no call record.
            if case let .contact(contact) = transport {
                let reportedStatus: String? =
                    status == "disconnected" || (status == "failed" && isConnected)
                    ? nil
                    : status == "closed" ? "disconnected" : status
                if let reportedStatus {
                    Task { try? await apiCallStatus(contact, reportedStatus) }
                }
            }
        case let .connected(connectionInfo):
            isConnected = true
            connectTimeoutTask?.cancel()
            coordinator?.legConnected(self, info: connectionInfo)
        case .ended:
            coordinator?.legClosed(self, failed: false)
        case .peerMedia, .ok:
            ()
        case let .error(message):
            logger.error("GroupCallLeg: command error: \(message)")
        case let .invalid(type):
            logger.error("GroupCallLeg: invalid response: \(type)")
        }
    }
}
