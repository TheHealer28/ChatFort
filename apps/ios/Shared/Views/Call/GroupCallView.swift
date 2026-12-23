//
//  GroupCallView.swift
//  Inqalaab (iOS)
//
//  Group-call UI: full-screen call screen with everyone's picture (a ring shows who is talking),
//  mute/speaker controls and timer; incoming-call ring screen (non-CallKit
//  consent path); and the compact collapsed panel.
//

import SwiftUI
import InqalaabChat

// MARK: - Full-screen active call

struct GroupCallScreen: View {
    @ObservedObject var coordinator = GroupCallCoordinator.shared

    var body: some View {
        if let call = coordinator.activeGroupCall {
            GroupCallScreenContent(call: call, coordinator: coordinator)
        }
    }
}

private struct GroupCallScreenContent: View {
    @ObservedObject var call: GroupCall
    @ObservedObject var coordinator: GroupCallCoordinator

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 20) {
                // Header
                HStack {
                    Button {
                        coordinator.callViewCollapsed = true
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.title3)
                            .foregroundColor(.white.opacity(0.8))
                            .padding(8)
                    }
                    Spacer()
                }
                .padding(.horizontal)

                VStack(spacing: 4) {
                    Text(call.groupName)
                        .font(.title2.weight(.semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    callTimer
                    Text("\(call.connectedCount + 1) of \(call.totalCount) on the call")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.6))
                }
                .padding(.horizontal)

                // Everyone on the call, the person talking with a ring
                ScrollView {
                    let tileSize: CGFloat = call.totalCount <= 2 ? 150 : 116
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 22) {
                        ForEach(call.orderedParticipants) { p in
                            GroupCallParticipantTile(participant: p, coordinator: coordinator, size: tileSize)
                        }
                        GroupCallTile(
                            name: Text("You"),
                            image: call.localImage,
                            size: tileSize,
                            speaking: call.localSpeaking,
                            status: nil,
                            dimmed: false,
                            muted: !coordinator.micEnabled
                        )
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                }

                // Controls
                HStack(spacing: 40) {
                    controlButton(
                        icon: coordinator.micEnabled ? "mic.fill" : "mic.slash.fill",
                        label: coordinator.micEnabled ? "Mute" : "Unmute",
                        active: !coordinator.micEnabled
                    ) {
                        coordinator.setMicEnabled(!coordinator.micEnabled)
                    }
                    controlButton(
                        icon: coordinator.speakerEnabled ? "speaker.wave.3.fill" : "speaker.fill",
                        label: "Speaker",
                        active: coordinator.speakerEnabled
                    ) {
                        coordinator.setSpeakerEnabled(!coordinator.speakerEnabled)
                    }
                    VStack(spacing: 6) {
                        Button {
                            coordinator.endGroupCall()
                        } label: {
                            Image(systemName: "phone.down.fill")
                                .font(.title2)
                                .foregroundColor(.white)
                                .frame(width: 64, height: 64)
                                .background(Circle().fill(Color.red))
                        }
                        Text("End")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.8))
                    }
                }
                .padding(.bottom, 36)
            }
            // Centred, not stretched, on an iPad or an unfolded iPhone Duo.
            .frame(maxWidth: 600)
        }
        .onAppear { coordinator.setSpeakingIndicatorsActive(true) }
        .onDisappear { coordinator.setSpeakingIndicatorsActive(false) }
    }

    @ViewBuilder private var callTimer: some View {
        if let startedAt = call.startedAt {
            TimelineView(.periodic(from: startedAt, by: 1)) { _ in
                Text(durationText(from: startedAt))
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(.white.opacity(0.7))
            }
        } else {
            Text("Connecting…")
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.7))
        }
    }

    private func durationText(from start: Date) -> String {
        let s = max(0, Int(Date().timeIntervalSince(start)))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
    }

    private func controlButton(icon: String, label: LocalizedStringKey, active: Bool, action: @escaping () -> Void) -> some View {
        VStack(spacing: 6) {
            Button(action: action) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundColor(active ? .black : .white)
                    .frame(width: 64, height: 64)
                    .background(Circle().fill(active ? Color.white : Color.white.opacity(0.2)))
            }
            Text(label)
                .font(.caption)
                .foregroundColor(.white.opacity(0.8))
        }
    }
}

// MARK: - Incoming ring (non-CallKit consent path)

struct IncomingGroupCallView: View {
    @ObservedObject var coordinator = GroupCallCoordinator.shared

    var body: some View {
        if let pending = coordinator.pendingIncomingCall {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 24) {
                    Spacer()
                    Image(systemName: "person.3.fill")
                        .font(.system(size: 56))
                        .foregroundColor(InqalaabGreen)
                    VStack(spacing: 8) {
                        Text(pending.groupName)
                            .font(.title.weight(.semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Text("Group call from \(pending.callerName)")
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.7))
                    }
                    Spacer()
                    HStack(spacing: 60) {
                        VStack(spacing: 8) {
                            Button {
                                coordinator.declinePendingCall()
                            } label: {
                                Image(systemName: "phone.down.fill")
                                    .font(.title)
                                    .foregroundColor(.white)
                                    .frame(width: 72, height: 72)
                                    .background(Circle().fill(Color.red))
                            }
                            Text("Decline")
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.8))
                        }
                        VStack(spacing: 8) {
                            Button {
                                coordinator.acceptPendingCall()
                            } label: {
                                Image(systemName: "phone.fill")
                                    .font(.title)
                                    .foregroundColor(.white)
                                    .frame(width: 72, height: 72)
                                    .background(Circle().fill(Color.green))
                            }
                            Text("Accept")
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.8))
                        }
                    }
                    .padding(.bottom, 48)
                }
            }
            .onAppear { SoundPlayer.shared.startRingtone() }
            .onDisappear { SoundPlayer.shared.stopRingtone() }
        }
    }
}

// MARK: - Collapsed compact panel

struct GroupCallPanel: View {
    @ObservedObject var coordinator = GroupCallCoordinator.shared

    var body: some View {
        if let call = coordinator.activeGroupCall, coordinator.callViewCollapsed {
            GroupCallPanelContent(call: call, coordinator: coordinator)
        }
    }
}

private struct GroupCallPanelContent: View {
    @ObservedObject var call: GroupCall
    @ObservedObject var coordinator: GroupCallCoordinator

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "phone.and.waveform.fill")
                .foregroundColor(InqalaabGreen)
            VStack(alignment: .leading, spacing: 2) {
                Text(call.groupName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text("\(call.connectedCount + 1) of \(call.totalCount) on the call")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button {
                coordinator.endGroupCall()
            } label: {
                Image(systemName: "phone.down.fill")
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Color.red))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(.thinMaterial))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            coordinator.callViewCollapsed = false
        }
    }
}

private struct GroupCallParticipantTile: View {
    @ObservedObject var participant: GroupCallParticipant
    @ObservedObject var coordinator: GroupCallCoordinator
    let size: CGFloat

    var body: some View {
        let connected = participant.state == .connected
        VStack(spacing: 8) {
            GroupCallTile(
                name: Text(participant.displayName),
                image: participant.image,
                size: size,
                speaking: participant.speaking,
                status: connected ? nil : participant.state.text,
                dimmed: !participant.state.isLive,
                muted: false
            )
            // Left or couldn't connect: ring them again, like FaceTime.
            if coordinator.canRing(participant) {
                Button {
                    coordinator.ringAgain(memberId: participant.memberId)
                } label: {
                    Label("Ring", systemImage: "phone.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(InqalaabGreen))
                }
                .accessibilityLabel(Text("Ring \(participant.displayName)"))
            }
        }
    }
}

/// A round picture with the name under it, and a green ring that pulses while the person talks.
private struct GroupCallTile: View {
    let name: Text
    let image: String?
    let size: CGFloat
    let speaking: Bool
    let status: LocalizedStringKey?
    let dimmed: Bool
    let muted: Bool

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                GroupCallSpeakingRing(speaking: speaking, size: size)
                GroupCallAvatar(image: image, size: size)
                    .opacity(dimmed ? 0.45 : 1)
                if muted {
                    Image(systemName: "mic.slash.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.red))
                        .offset(x: size * 0.36, y: size * 0.36)
                }
            }
            .frame(width: size + 16, height: size + 16)
            name
                .font(.body.weight(.medium))
                .foregroundColor(.white)
                .lineLimit(1)
            if let status {
                Text(status)
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.6))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: Text {
        var t = name
        if let status { t = t + Text(", ") + Text(status) }
        if speaking { t = t + Text(", ") + Text("speaking") }
        if muted { t = t + Text(", ") + Text("muted") }
        return t
    }
}

private let speakingRingColor = Color(red: 0.36, green: 0.88, blue: 0.58)

private struct GroupCallSpeakingRing: View {
    let speaking: Bool
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        Circle()
            .stroke(speakingRingColor, lineWidth: 4)
            .frame(width: size + 10, height: size + 10)
            .shadow(color: speakingRingColor.opacity(0.8), radius: pulse ? 14 : 7)
            .scaleEffect(pulse ? 1.05 : 1)
            .opacity(speaking ? 1 : 0)
            .animation(.easeInOut(duration: 0.25), value: speaking)
            .onAppear { setPulse(speaking) }
            .onChange(of: speaking) { setPulse($0) }
    }

    private func setPulse(_ on: Bool) {
        if on && !reduceMotion {
            withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) { pulse = true }
        } else {
            withAnimation(.easeOut(duration: 0.2)) { pulse = false }
        }
    }
}

/// Always round, whatever the corner setting for profile pictures elsewhere.
private struct GroupCallAvatar: View {
    let image: String?
    let size: CGFloat
    /// For light or dark list backgrounds; the call screen is always dark.
    var onCallScreen = true

    var body: some View {
        ZStack {
            Circle().fill(onCallScreen ? Color.white.opacity(0.12) : Color(.systemGray5))
            if let image, let uiImage = imageFromBase64(image) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "person.fill")
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.27)
                    .foregroundColor(onCallScreen ? .white.opacity(0.7) : Color(.systemGray))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

// MARK: - Group chat toolbar button

/// The green phone in a group chat's top bar, like 1:1 chats. It starts a group call after asking (a group call
/// rings everyone in the group), or brings back the call screen while this group's call is running.
struct GroupCallToolbarButton: View {
    @EnvironmentObject var chatModel: ChatModel
    @ObservedObject private var coordinator = GroupCallCoordinator.shared
    let groupInfo: GroupInfo
    @State private var choosingWhoToRing = false

    var body: some View {
        buttons
            .sheet(isPresented: $choosingWhoToRing) {
                GroupCallStartSheet(groupInfo: groupInfo)
            }
    }

    @ViewBuilder private var buttons: some View {
        if let call = coordinator.activeGroupCall {
            if call.groupId == groupInfo.groupId {
                Button {
                    coordinator.callViewCollapsed = false
                } label: {
                    icon("phone.fill", enabled: true)
                }
                .accessibilityLabel(Text("Return to call"))
            }
        } else {
            let enabled = chatModel.activeCall == nil && coordinator.pendingIncomingCall == nil
            if coordinator.canRejoin(groupId: groupInfo.groupId) {
                // We left this group's call and others are still on it: go back in, don't start a second call.
                Button {
                    confirmRejoin()
                } label: {
                    icon("phone.arrow.up.right.fill", enabled: enabled)
                }
                .disabled(!enabled)
                .accessibilityLabel(Text("Rejoin call"))
            } else {
                Button {
                    choosingWhoToRing = true
                } label: {
                    icon("phone.fill", enabled: enabled)
                }
                .disabled(!enabled)
                .accessibilityLabel(Text("Start group call"))
            }
        }
    }

    private func confirmRejoin() {
        let info = groupInfo
        showAlert(
            NSLocalizedString("Rejoin the call?", comment: "group call alert title"),
            message: String.localizedStringWithFormat(
                NSLocalizedString("The call in %@ is still going.", comment: "group call alert message"),
                info.displayName
            ),
            actions: {[
                UIAlertAction(title: NSLocalizedString("Cancel", comment: "alert action"), style: .cancel),
                UIAlertAction(title: NSLocalizedString("Rejoin", comment: "alert action"), style: .default) { _ in
                    GroupCallCoordinator.shared.rejoinGroupCall(groupInfo: info)
                }
            ]}
        )
    }

    private func icon(_ name: String, enabled: Bool) -> some View {
        Image(systemName: name)
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: 32, height: 32)
            .background(InqalaabGreen)
            .clipShape(Circle())
            .opacity(enabled ? 1 : 0.4)
    }
}

// MARK: - Choose who to ring

/// Before a group call starts: who to ring. Everyone who can be called is ticked, up to the call's limit, and
/// anyone can be left out, so they aren't disturbed.
struct GroupCallStartSheet: View {
    let groupInfo: GroupInfo
    /// Called when the call starts (not on Cancel).
    var onStarted: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var members: [GroupMember]? = nil
    @State private var selected: Set<String> = []
    @State private var limitReached = false

    private static let maxOthers = GROUP_CALL_MAX_PARTICIPANTS - 1

    var body: some View {
        NavigationView {
            Group {
                if let members {
                    List {
                        Section {
                            ForEach(members, id: \.memberId) { m in memberRow(m) }
                        } header: {
                            Text("Choose who to ring")
                        } footer: {
                            Text("Up to \(Self.maxOthers) people besides you")
                                .foregroundColor(limitReached ? .red : .secondary)
                        }
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text("Start group call").font(.headline)
                        Text(groupInfo.displayName).font(.caption).foregroundColor(.secondary).lineLimit(1)
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) { ringButton }
        }
        .task { await loadMembers() }
    }

    private func memberRow(_ m: GroupMember) -> some View {
        let hasContact = GroupCallCoordinator.shared.contact(for: m) != nil
        let callable = GroupCallCoordinator.shared.callableContact(for: m) != nil
        let on = selected.contains(m.memberId)
        return Button {
            toggle(m.memberId)
        } label: {
            HStack(spacing: 12) {
                GroupCallAvatar(image: m.image, size: 40, onCallScreen: false)
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.displayName)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if !callable {
                        Text(hasContact ? "Your chat isn't quantum-resistant yet" : "Not connected to you directly")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(on ? InqalaabGreen : Color(.systemGray3))
            }
        }
        .disabled(!callable)
        .opacity(callable ? 1 : 0.5)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var ringButton: some View {
        Button {
            start()
        } label: {
            Group {
                if selected.count == 1 {
                    Text("Ring 1 person")
                } else {
                    Text("Ring \(selected.count) people")
                }
            }
            .font(.headline)
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(RoundedRectangle(cornerRadius: 14).fill(selected.isEmpty ? Color(.systemGray3) : InqalaabGreen))
        }
        .disabled(selected.isEmpty)
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func toggle(_ memberId: String) {
        if selected.contains(memberId) {
            selected.remove(memberId)
        } else if selected.count < Self.maxOthers {
            selected.insert(memberId)
        } else {
            limitReached = true
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                limitReached = false
            }
        }
    }

    private func loadMembers() async {
        let localId = groupInfo.membership.memberId
        let all = await apiListMembers(groupInfo.groupId)
            .filter { $0.memberCurrent && $0.memberId != localId }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        let callable = all.filter { GroupCallCoordinator.shared.callableContact(for: $0) != nil }
        await MainActor.run {
            members = all
            selected = Set(callable.prefix(Self.maxOthers).map { $0.memberId })
        }
    }

    private func start() {
        guard let members, !selected.isEmpty else { return }
        let ids = members.map { $0.memberId }.filter { selected.contains($0) }
        GroupCallCoordinator.shared.startGroupCall(groupInfo: groupInfo, media: .audio, memberIds: ids)
        onStarted()
        dismiss()
    }
}
