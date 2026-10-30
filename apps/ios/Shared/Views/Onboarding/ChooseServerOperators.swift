//
//  ChooseServerOperators.swift
//  SimpleX (iOS)
//
//  Created by spaced4ndy on 31.10.2024.
//  Copyright © 2024 SimpleX Chat. All rights reserved.
//

import SwiftUI
import InqalaabChat

let conditionsURL = URL(string: "https://github.com/TheHealer28/Inqalaab/blob/stable/PRIVACY.md")!

struct OnboardingButtonStyle: ButtonStyle {
    @EnvironmentObject var theme: AppTheme
    var isDisabled: Bool = false
    @Environment(\.onboardingScale) private var s

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17 * s, weight: .semibold))
            .padding(.all, s > 1 ? 16 * s : nil)
            // Full width on phones; not stretched across an iPad.
            .frame(maxWidth: 500 * s)
            .background(
                isDisabled
                ? (
                    theme.colors.isLight
                    ? .gray.opacity(0.17)
                    : .gray.opacity(0.27)
                )
                : theme.colors.primary
            )
            .foregroundColor(
                isDisabled
                ? (
                    theme.colors.isLight
                    ? .gray.opacity(0.4)
                    : .white.opacity(0.2)
                )
                : .white
            )
            .cornerRadius(16 * s)
            .scaleEffect(configuration.isPressed ? 0.95 : 1.0)
            // Centred when the 500 cap leaves space beside it.
            .frame(maxWidth: .infinity)
    }
}

private enum OnboardingConditionsViewSheet: Identifiable {
    case showConditions
    case configureOperators

    var id: String {
        switch self {
        case .showConditions: return "showConditions"
        case .configureOperators: return "configureOperators"
        }
    }
}

struct OnboardingConditionsView: View {
    @EnvironmentObject var theme: AppTheme
    @State private var serverOperators: [ServerOperator] = []
    @State private var selectedOperatorIds = Set<Int64>()
    @State private var sheetItem: OnboardingConditionsViewSheet? = nil
    @State private var notificationsModeNavLinkActive = false
    @State private var justOpened = true

    var body: some View {
        // Inqalaab: Auto-accept conditions and skip to next step
        VStack {
            Spacer()
            ProgressView()
                .scaleEffect(1.5)
            Spacer()
        }
        .onAppear {
            if justOpened {
                justOpened = false
                serverOperators = ChatModel.shared.conditions.serverOperators
                selectedOperatorIds = Set(serverOperators.map { $0.operatorId })
                autoAcceptAndContinue()
            }
        }
        .background(
            NavigationLink(isActive: $notificationsModeNavLinkActive) {
                SetNotificationsMode()
                    .navigationBarBackButtonHidden(true)
                    .modifier(ThemedBackground())
            } label: {
                EmptyView()
            }
            .hidden()
        )
        .navigationBarHidden(true)
    }

    private func autoAcceptAndContinue() {
        Task {
            do {
                let conditionsId = ChatModel.shared.conditions.currentConditions.conditionsId
                let r = try await acceptConditions(conditionsId: conditionsId, operatorIds: Array(selectedOperatorIds))
                await MainActor.run {
                    ChatModel.shared.conditions = r
                }
                if let enabledOperators = enabledOperators(r.serverOperators) {
                    let r2 = try await setServerOperators(operators: enabledOperators)
                    await MainActor.run {
                        ChatModel.shared.conditions = r2
                        continueToNextStep()
                    }
                } else {
                    await MainActor.run {
                        continueToNextStep()
                    }
                }
            } catch {
                await MainActor.run {
                    // If auto-accept fails, still proceed
                    continueToNextStep()
                }
            }
        }
    }

    private func continueToNextStep() {
        onboardingStageDefault.set(.step4_SetNotificationsMode)
        // ChatFort: auto-accept finishes while this screen is still being pushed. The stack
        // navigation style (wide screens, e.g. iPhone Duo unfolded) drops a push requested
        // during another push's animation, leaving onboarding stuck here: wait for it to end.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            notificationsModeNavLinkActive = true
        }
    }

    func notificationsModeNavLinkButton(_ button: @escaping (() -> some View)) -> some View {
        ZStack {
            button()

            NavigationLink(isActive: $notificationsModeNavLinkActive) {
                notificationsModeDestinationView()
            } label: {
                EmptyView()
            }
            .frame(width: 1, height: 1)
            .hidden()
        }
    }

    private func notificationsModeDestinationView() -> some View {
        SetNotificationsMode()
            .navigationBarBackButtonHidden(true)
            .modifier(ThemedBackground())
    }

    private func acceptConditionsButton() -> some View {
        notificationsModeNavLinkButton {
            Button {
                Task {
                    do {
                        let conditionsId = ChatModel.shared.conditions.currentConditions.conditionsId
                        let r = try await acceptConditions(conditionsId: conditionsId, operatorIds: Array(selectedOperatorIds))
                        await MainActor.run {
                            ChatModel.shared.conditions = r
                        }
                        if let enabledOperators = enabledOperators(r.serverOperators) {
                            let r2 = try await setServerOperators(operators: enabledOperators)
                            await MainActor.run {
                                ChatModel.shared.conditions = r2
                                continueToNextStep()
                            }
                        } else {
                            await MainActor.run {
                                continueToNextStep()
                            }
                        }
                    } catch let error {
                        await MainActor.run {
                            showAlert(
                                NSLocalizedString("Error accepting conditions", comment: "alert title"),
                                message: responseError(error)
                            )
                        }
                    }
                }
            } label: {
                Text("Accept")
            }
            .buttonStyle(OnboardingButtonStyle(isDisabled: selectedOperatorIds.isEmpty))
            .disabled(selectedOperatorIds.isEmpty)
        }
    }

    private func enabledOperators(_ operators: [ServerOperator]) -> [ServerOperator]? {
        var ops = operators
        if !ops.isEmpty {
            for i in 0..<ops.count {
                var op = ops[i]
                op.enabled = selectedOperatorIds.contains(op.operatorId)
                ops[i] = op
            }
            let haveSMPStorage = ops.contains(where: { $0.enabled && $0.smpRoles.storage })
            let haveSMPProxy = ops.contains(where: { $0.enabled && $0.smpRoles.proxy })
            let haveXFTPStorage = ops.contains(where: { $0.enabled && $0.xftpRoles.storage })
            let haveXFTPProxy = ops.contains(where: { $0.enabled && $0.xftpRoles.proxy })
            if haveSMPStorage && haveSMPProxy && haveXFTPStorage && haveXFTPProxy {
                return ops
            } else if let firstEnabledIndex = ops.firstIndex(where: { $0.enabled }) {
                var op = ops[firstEnabledIndex]
                if !haveSMPStorage { op.smpRoles.storage = true }
                if !haveSMPProxy { op.smpRoles.proxy = true }
                if !haveXFTPStorage { op.xftpRoles.storage = true }
                if !haveXFTPProxy { op.xftpRoles.proxy = true }
                ops[firstEnabledIndex] = op
                return ops
            } else { // Shouldn't happen - view doesn't let to proceed if no operators are enabled
                return nil
            }
        } else {
            return nil
        }
    }
}

#Preview {
    OnboardingConditionsView()
}
