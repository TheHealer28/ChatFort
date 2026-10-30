//
//  OnboardingStepsView.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 07/05/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//

import SwiftUI

struct OnboardingView: View {
    var onboarding: OnboardingStage

    var body: some View {
        NavigationView {
            switch onboarding {
            case .step1_InqalaabInfo:
                InqalaabInfo(onboarding: true)
                    .modifier(ThemedBackground())
            case .step1b_InqalaabMission:
                InqalaabMissionView()
                    .modifier(ThemedBackground())
            case .step1c_SecurityPledge:
                InqalaabSecurityPledgeView()
                    .modifier(ThemedBackground())
            case .step2_CreateProfile: // deprecated
                CreateFirstProfile()
                    .modifier(ThemedBackground())
            case .step3_CreateInqalaabAddress: // deprecated
                CreateInqalaabAddress()
            case .step3_ChooseServerOperators:
                OnboardingConditionsView()
                    .navigationBarBackButtonHidden(true)
                    .modifier(ThemedBackground())
            case .step4_SetNotificationsMode:
                SetNotificationsMode()
                    .navigationBarBackButtonHidden(true)
                    .modifier(ThemedBackground())
            case .onboardingComplete: EmptyView()
            }
        }
        .modifier(OnboardingScale())
    }
}

/// On a big screen (iPad, an unfolded iPhone Duo) onboarding is drawn larger, so it doesn't sit small in the
/// middle of the screen. Phones, iPhone landscape and narrow iPad windows keep the normal size.
struct OnboardingScale: ViewModifier {
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        GeometryReader { g in
            let s: CGFloat = hSizeClass == .regular && vSizeClass == .regular
                ? min(max(min(g.size.width, g.size.height) / 640, 1), 1.3)
                : 1
            // Text styles grow by Dynamic Type steps (about 12% each), fixed sizes by `s`.
            let steps = Int(((s - 1) / 0.115).rounded())
            let sizes = DynamicTypeSize.allCases
            let i = min((sizes.firstIndex(of: typeSize) ?? 0) + steps, sizes.count - 1)
            content
                .environment(\.onboardingScale, s)
                .dynamicTypeSize(sizes[i])
        }
    }
}

private struct OnboardingScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    /// How much larger onboarding is drawn on this screen: 1 on phones and outside onboarding.
    var onboardingScale: CGFloat {
        get { self[OnboardingScaleKey.self] }
        set { self[OnboardingScaleKey.self] = newValue }
    }
}

func onboardingButtonPlaceholder() -> some View {
    Spacer().frame(height: 40)
}

enum OnboardingStage: String, Identifiable {
    case step1_InqalaabInfo          // Inqalaab: Welcome screen
    case step1b_InqalaabMission     // Inqalaab: Mission statement (NEW)
    case step1c_SecurityPledge      // Inqalaab: Security pledge (NEW)
    case step2_CreateProfile        // deprecated
    case step3_CreateInqalaabAddress // deprecated
    case step3_ChooseServerOperators // simplified conditions
    case step4_SetNotificationsMode
    case onboardingComplete

    public var id: Self { self }
}

struct OnboardingStepsView_Previews: PreviewProvider {
    static var previews: some View {
        OnboardingView(onboarding: .step1_InqalaabInfo)
    }
}
