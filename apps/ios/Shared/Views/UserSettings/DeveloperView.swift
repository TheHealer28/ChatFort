//
//  DeveloperView.swift
//  SimpleX (iOS)
//
//  Created by Evgeny on 26/03/2023.
//  Copyright © 2023 SimpleX Chat. All rights reserved.
//

import SwiftUI
import InqalaabChat

struct DeveloperView: View {
    @EnvironmentObject var theme: AppTheme
    @AppStorage(DEFAULT_DEVELOPER_TOOLS) private var developerTools = false
    @AppStorage(GROUP_DEFAULT_CONFIRM_DB_UPGRADES, store: groupDefaults) private var confirmDatabaseUpgrades = false
    @AppStorage(DEFAULT_SPLIT_CHAT_LAYOUT_OFF) private var splitChatLayoutOff = false
    @State private var hintsUnchanged = hintDefaultsUnchanged()
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        VStack {
            List {
                Section {
                    ZStack(alignment: .leading) {
                        Image(colorScheme == .dark ? "github_light" : "github")
                            .resizable()
                            .frame(width: 24, height: 24)
                            .opacity(0.5)
                            .colorMultiply(theme.colors.secondary)
                        Text("Install [ChatFort for terminal](https://github.com/TheHealer28/Inqalaab)")
                            .padding(.leading, 36)
                    }
                    NavigationLink {
                        TerminalView()
                    } label: {
                        settingsRow("terminal", color: theme.colors.secondary) { Text("Chat console") }
                    }
                    settingsRow("lightbulb.max", color: theme.colors.secondary) {
                        Button("Reset all hints", action: resetHintDefaults)
                        .disabled(hintsUnchanged)
                    }
                    settingsRow("chevron.left.forwardslash.chevron.right", color: theme.colors.secondary) {
                        Toggle("Show developer options", isOn: $developerTools)
                    }
                } header: {
                    Text("")
                } footer: {
                    ((developerTools ? Text("Show:") : Text("Hide:")) + textSpace + Text("Database IDs and Transport isolation option."))
                        .foregroundColor(theme.colors.secondary)
                }
                
                if developerTools {
                    Section {
                        settingsRow("internaldrive", color: theme.colors.secondary) {
                            Toggle("Confirm database upgrades", isOn: $confirmDatabaseUpgrades)
                        }
                        // ChatFort: on an iPad or an unfolded iPhone Duo; off gives one column, as on a phone.
                        settingsRow("rectangle.split.2x1", color: theme.colors.secondary) {
                            Toggle("Chat list and chat side by side", isOn: Binding(get: { !splitChatLayoutOff }, set: { splitChatLayoutOff = !$0 }))
                        }
                        NavigationLink {
                            StorageView()
                                .navigationTitle("Storage")
                                .navigationBarTitleDisplayMode(.large)
                        } label: {
                            settingsRow("internaldrive", color: theme.colors.secondary) { Text("Storage") }
                        }
                    } header: {
                        Text("Developer options")
                    }
                }
                // Inqalaab: removed deprecated SimpleX link mode section
            }
        }
    }
    
    private func resetHintDefaults() {
        for def in hintDefaults {
            if let val = appDefaults[def] as? Bool {
                UserDefaults.standard.set(val, forKey: def)
            }
        }
        hintsUnchanged = true
    }
}

private func hintDefaultsUnchanged() -> Bool {
    hintDefaults.allSatisfy { def in
        appDefaults[def] as? Bool == UserDefaults.standard.bool(forKey: def)
    }
}

struct DeveloperView_Previews: PreviewProvider {
    static var previews: some View {
        DeveloperView()
    }
}
