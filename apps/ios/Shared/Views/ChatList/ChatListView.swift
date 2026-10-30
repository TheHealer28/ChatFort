//
//  ChatListView.swift
//  SimpleX
//
//  Created by Evgeny Poberezkin on 27/01/2022.
//  Copyright © 2022 SimpleX Chat. All rights reserved.
//

import SwiftUI
import InqalaabChat

enum UserPickerSheet: Identifiable {
    case address
    case chatPreferences
    case chatProfiles
    case currentProfile
    case useFromDesktop
    case settings

    var id: Self { self }

    var navigationTitle: LocalizedStringKey {
        switch self {
        case .address: "ChatFort address"
        case .chatPreferences: "Your preferences"
        case .chatProfiles: "Your chat profiles"
        case .currentProfile: "Your current profile"
        case .useFromDesktop: "Connect to desktop"
        case .settings: "Your settings"
        }
    }
}

enum PresetTag: Int, Identifiable, CaseIterable, Equatable {
    case groupReports = 0
    case favorites = 1
    case contacts = 2
    case groups = 3
    case business = 4
    case notes = 5

    var id: Int { rawValue }
    
    var сollapse: Bool {
        self != .groupReports
    }
}

enum ActiveFilter: Identifiable, Equatable {
    case presetTag(PresetTag)
    case userTag(ChatTag)
    case unread
    
    var id: String {
        switch self {
        case let .presetTag(tag): "preset \(tag.id)"
        case let .userTag(tag): "user \(tag.chatTagId)"
        case .unread: "unread"
        }
    }
}

class SaveableSettings: ObservableObject {
    @Published var servers: ServerSettings = ServerSettings(currUserServers: [], userServers: [], serverErrors: [])
}

struct ServerSettings {
    public var currUserServers: [UserOperatorServers]
    public var userServers: [UserOperatorServers]
    public var serverErrors: [UserServersError]
}

struct UserPickerSheetView: View {
    let sheet: UserPickerSheet
    @EnvironmentObject var chatModel: ChatModel
    @StateObject private var ss = SaveableSettings()

    @State private var loaded = false

    var body: some View {
        NavigationView {
            ZStack {
                if loaded, let currentUser = chatModel.currentUser {
                    switch sheet {
                    case .address:
                        UserAddressView(shareViaProfile: currentUser.addressShared)
                    case .chatPreferences:
                        PreferencesView(
                            profile: currentUser.profile,
                            preferences: currentUser.fullPreferences,
                            currentPreferences: currentUser.fullPreferences
                        )
                    case .chatProfiles:
                        UserProfilesView()
                    case .currentProfile:
                        UserProfile()
                    case .useFromDesktop:
                        ConnectDesktopView()
                    case .settings:
                        SettingsView()
                    }
                }
                Color.clear // Required for list background to be rendered during loading
            }
            .navigationTitle(sheet.navigationTitle)
            .navigationBarTitleDisplayMode(.large)
            .modifier(ThemedBackground(grouped: true))
        }
        .overlay {
            if let la = chatModel.laRequest {
                LocalAuthView(authRequest: la)
            }
        }
        .task {
            withAnimation(
                .easeOut(duration: 0.1),
                { loaded = true }
            )
        }
        .onDisappear {
            if serversCanBeSaved(
                ss.servers.currUserServers,
                ss.servers.userServers,
                ss.servers.serverErrors
            ) {
                showAlert(
                    title: NSLocalizedString("Save servers?", comment: "alert title"),
                    buttonTitle: NSLocalizedString("Save", comment: "alert button"),
                    buttonAction: { saveServers($ss.servers.currUserServers, $ss.servers.userServers) },
                    cancelButton: true
                )
            }
        }
        .environmentObject(ss)
    }
}

struct ChatListView: View {
    @EnvironmentObject var chatModel: ChatModel
    @StateObject private var connectProgressManager = ConnectProgressManager.shared
    @EnvironmentObject var theme: AppTheme
    @EnvironmentObject var nearbyModel: NearbyModel
    @Binding var activeUserPickerSheet: UserPickerSheet?
    @State private var showNewChatSheet = false
    @State private var searchMode = false
    @FocusState private var searchFocussed
    @State private var searchText = ""
    @State private var searchShowingInqalaabLink = false
    @State private var searchChatFilteredByInqalaabLink: String? = nil
    @State private var scrollToSearchBar = false
    @State private var userPickerShown: Bool = false
    @State private var sheet: SomeSheet<AnyView>? = nil
    @StateObject private var chatTagsModel = ChatTagsModel.shared
    @State private var scrollToItemId: ChatItem.ID? = nil
    // Inqalaab: @State-backed navigation path so NavigationStack properly observes it.
    // The computed Binding in NavStackCompat was not observed by NavigationStack when
    // NavStackCompat.body was stale (same closure issue as the ForEach fix).
    @State private var chatNavigationPath: [Bool] = []
    // ChatFort: chat list and open chat side by side when there's room both ways (iPad, unfolded iPhone Duo).
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @AppStorage(DEFAULT_SPLIT_CHAT_LAYOUT_OFF) private var splitChatLayoutOff = false
    /// The layout in use, switched in `switchChatLayout` so the open chat and its typed text carry over.
    @State private var splitLayout: Bool? = nil
    /// The width the app has, from the window at first and then measured.
    @State private var availableWidth: CGFloat = ChatListView.windowWidth

    // iOS 15 is required it to show/hide toolbar while chat is hidden/visible
    @State private var viewOnScreen = true

    @AppStorage(GROUP_DEFAULT_ONE_HAND_UI, store: groupDefaults) private var oneHandUI = false
    @AppStorage(DEFAULT_ONE_HAND_UI_CARD_SHOWN) private var oneHandUICardShown = false
    @AppStorage(DEFAULT_TOOLBAR_MATERIAL) private var toolbarMaterial = ToolbarMaterial.defaultMaterial

    private var showOneHandSearchBar: Bool {
        oneHandUI && !chatModel.chats.isEmpty
    }

    private var oneHandSearchBarBottomPadding: CGFloat {
        Self.hasHomeIndicator ? 102 : 90
    }

    private var oneHandSearchBarReservedHeight: CGFloat {
        oneHandSearchBarBottomPadding + 82
    }
    
    var body: some View {
        if #available(iOS 16.0, *) {
            viewBody
                .scrollDismissesKeyboard(.immediately)
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { availableWidth = g.size.width }
                        .onChange(of: g.size.width) { availableWidth = $0 }
                })
        } else {
            viewBody
        }
    }
    
    /// Side by side needs iOS 17 (split views on 16 don't always refresh the chat pane), room in both directions (an
    /// iPhone in landscape keeps one column) and at least 800 pt across: narrower, as on an upright iPhone Duo or iPad
    /// mini, both panes would be cramped and the chat's top bar loses the name.
    private var wantsSplit: Bool {
        if #available(iOS 17.0, *) {
            return !splitChatLayoutOff && horizontalSizeClass == .regular && verticalSizeClass == .regular
                && availableWidth >= 800
        }
        return false
    }

    private static var windowWidth: CGFloat {
        let scene = UIApplication.shared.connectedScenes.first { $0.activationState == .foregroundActive } as? UIWindowScene
            ?? UIApplication.shared.connectedScenes.first as? UIWindowScene
        return scene?.windows.first?.bounds.width ?? 0
    }

    private var useSplit: Bool { splitLayout ?? wantsSplit }

    private func switchChatLayout(_ split: Bool) {
        guard splitLayout != split else { return }
        // The open chat keeps what's typed: it stashes it now, before it's rebuilt in the other layout.
        chatModel.layoutComposeStash = nil
        NotificationCenter.default.post(name: .chatLayoutWillSwitch, object: nil)
        // One column shows the open chat straight away, without a push animation.
        if !split { chatNavigationPath = chatModel.chatId == nil ? [] : [true] }
        chatModel.splitLayoutActive = split
        splitLayout = split
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { chatModel.layoutComposeStash = nil }
    }

    /// Our own two panes rather than a system split view: on iOS 27 its sidebar is drawn under a grey haze, and it
    /// squeezed the list on an upright iPhone Duo.
    @available(iOS 17.0, *)
    private var splitChatsView: some View {
        GeometryReader { g in
            HStack(spacing: 0) {
                // Its own stack: Nearby's links push inside the list column, not into the chat pane.
                NavigationStack {
                    // The list never touches the trailing screen edge, but on iPhone Duo (iOS 27.1) its stack still
                    // reserves that edge's 84 pt toolbar strip. In Urdu the list is at the edge and the inset is
                    // leading, so it stays.
                    chatListView.ignoresSafeArea(.container, edges: .trailing)
                }
                .frame(width: min(max(g.size.width * 0.4, 340), 420))
                InqalaabGreen.opacity(0.22)
                    .frame(width: 1)
                    .ignoresSafeArea()
                NavigationStack { ChatSplitDetail(scrollToItemId: $scrollToItemId) }
            }
        }
    }

    /// On a big screen (iPad, unfolded iPhone Duo) the list sits on ChatFort's dark green, as on the welcome screens, so
    /// it blends with the chat's glow. Phones keep the plain background.
    private var splitListGreen: Bool {
        horizontalSizeClass == .regular && verticalSizeClass == .regular && !theme.colors.isLight
    }

    private var viewBody: some View {
        ZStack(alignment: oneHandUI ? .bottomLeading : .topLeading) {
            // Inqalaab: Replaced NavStackCompat with inline NavigationStack using
            // @State-backed path. NavStackCompat's computed Binding was not properly
            // observed by NavigationStack (stale closure issue), so tapping a chat
            // called loadOpenChat but navigation never fired. Using @State + onChange
            // ensures NavigationStack sees path changes and navigates.
            if #available(iOS 17.0, *), useSplit {
                splitChatsView
            } else if #available(iOS 16.0, *) {
                NavigationStack(path: $chatNavigationPath) {
                    ZStack {
                        NavigationLink(value: true) { EmptyView() }
                        chatListView
                    }
                    .navigationDestination(for: Bool.self) { show in
                        if show { chatView() }
                    }
                }
                .onChange(of: chatModel.chatId) { newChatId in
                    let shouldNavigate = newChatId != nil
                    let isNavigated = !chatNavigationPath.isEmpty
                    if shouldNavigate != isNavigated {
                        chatNavigationPath = shouldNavigate ? [true] : []
                    }
                }
                .onChange(of: chatNavigationPath) { newPath in
                    // Not while switching to side by side: tearing this stack down mustn't close the chat.
                    if newPath.isEmpty && chatModel.chatId != nil && splitLayout != true {
                        chatModel.chatId = nil
                    }
                }
            } else {
                NavStackCompat(
                    isActive: Binding(
                        get: { chatModel.chatId != nil },
                        set: { active in
                            if !active { chatModel.chatId = nil }
                        }
                    ),
                    destination: chatView
                ) { chatListView }
            }
        }
        .modifier(
            Sheet(isPresented: $userPickerShown) {
                UserPicker(userPickerShown: $userPickerShown, activeSheet: $activeUserPickerSheet)
            }
        )
        .appSheet(
            item: $activeUserPickerSheet,
            onDismiss: { chatModel.laRequest = nil },
            content: { UserPickerSheetView(sheet: $0) }
        )
        .appSheet(isPresented: $showNewChatSheet) {
            NewChatSheet()
                .environment(\EnvironmentValues.refresh as! WritableKeyPath<EnvironmentValues, RefreshAction?>, nil)
        }
        .onChange(of: activeUserPickerSheet) {
            if $0 != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    userPickerShown = false
                }
            }
        }
        .onAppear {
            if splitLayout == nil {
                splitLayout = wantsSplit
                chatModel.splitLayoutActive = wantsSplit
            }
        }
        .onChange(of: wantsSplit) { switchChatLayout($0) }
        .environmentObject(chatTagsModel)
    }
    
    private var chatListView: some View {
        let tm = ToolbarMaterial.material(toolbarMaterial)
        return VStack(spacing: 0) {
            NearbyModeToggle()
            if nearbyModel.nearbyMode {
                NearbyPeerListView()
                    .background(splitListGreen ? Color.clear : theme.colors.background)
            } else {
                ZStack(alignment: .bottom) {
                    withToolbar(tm) {
                        chatList
                            .background(splitListGreen ? Color.clear : theme.colors.background)
                            .navigationBarTitleDisplayMode(.inline)
                            .navigationBarHidden(searchMode || oneHandUI)
                    }
                    .scaleEffect(x: 1, y: oneHandUI ? -1 : 1, anchor: .center)
                    .overlay(alignment: oneHandUI ? .topTrailing : .bottomTrailing) {
                        // Inqalaab: FAB outside the flipped container so it stays in correct position
                        if chatModel.chatRunning == true {
                            Button {
                                ConnectProgressManager.shared.cancelConnectProgress()
                                showNewChatSheet = true
                            } label: {
                                Image(systemName: "plus.message.fill")
                                    .font(.system(size: 22))
                                    .foregroundColor(.white)
                                    .frame(width: 56, height: 56)
                                    .background(Circle().fill(InqalaabGreen))
                                    .shadow(color: InqalaabGreen.opacity(0.4), radius: 8, x: 0, y: 4)
                            }
                            .padding(.trailing, 20)
                            .padding(oneHandUI ? .top : .bottom, oneHandUI ? 60 : 24)
                        }
                    }

                    if showOneHandSearchBar {
                        ChatListSearchBar(
                            searchMode: $searchMode,
                            searchFocussed: $searchFocussed,
                            searchText: $searchText,
                            searchShowingInqalaabLink: $searchShowingInqalaabLink,
                            searchChatFilteredByInqalaabLink: $searchChatFilteredByInqalaabLink,
                            parentSheet: $sheet
                        )
                        .padding(.horizontal, 16)
                        .padding(.bottom, oneHandSearchBarBottomPadding)
                    }
                }
            }
        }
        .background {
            if splitListGreen {
                LinearGradient(colors: [splitListTopGreen, splitListBottomGreen], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            }
        }
        .onAppear {
            if #unavailable(iOS 16.0), !viewOnScreen {
                viewOnScreen = true
            }
            // Catches missed onboarding triggers without duplicating first-launch setup work.
            InqalaabServers.shared.scheduleConfigureIfNeeded(after: 20, reason: "chat list appeared")
        }
        .onDisappear {
            activeUserPickerSheet = nil
            if #unavailable(iOS 16.0) {
                viewOnScreen = false
            }
        }
        .refreshable {
            AlertManager.shared.showAlert(Alert(
                title: Text("Reconnect servers?"),
                message: Text("Reconnect all connected servers to force message delivery. It uses additional traffic."),
                primaryButton: .default(Text("Ok")) {
                    Task {
                        do {
                            try await reconnectAllServers()
                        } catch let error {
                            AlertManager.shared.showAlertMsg(title: "Error", message: "\(responseError(error))")
                        }
                    }
                },
                secondaryButton: .cancel()
            ))
        }
        .safeAreaInset(edge: .top) {
            if oneHandUI { Divider().background(tm) }
        }
        .safeAreaInset(edge: .bottom) {
            if oneHandUI {
                Divider().padding(.bottom, Self.hasHomeIndicator ? 0 : 8).background(tm)
            }
        }
        .sheet(item: $sheet) { sheet in
            if #available(iOS 16.0, *) {
                sheet.content.presentationDetents([.fraction(sheet.fraction)])
            } else {
                sheet.content
            }
        }
    }
    
    static var hasHomeIndicator: Bool {
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let window = windowScene.windows.first else {
            return true // default to true (safer for modern iPhones)
        }
        return window.safeAreaInsets.bottom > 0
    }
    
    @ViewBuilder func withToolbar(_ material: Material, content: () -> some View) -> some View {
        if #available(iOS 16.0, *) {
            if oneHandUI {
                content()
                    .toolbarBackground(.hidden, for: .bottomBar)
                    .toolbar { bottomToolbar }
            } else if splitListGreen {
                content()
                    .toolbarBackground(.visible, for: .navigationBar)
                    .toolbarBackground(splitListTopGreen, for: .navigationBar)
                    .toolbar { topToolbar }
            } else {
                content()
                    .toolbarBackground(.automatic, for: .navigationBar)
                    .toolbarBackground(material)
                    .toolbar { topToolbar }
            }
        } else {
            if oneHandUI {
                content().toolbar { bottomToolbarGroup() }
            } else {
                content().toolbar { topToolbar }
            }
        }
    }
    
    @ToolbarContentBuilder var topToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) { leadingToolbarItem }
        ToolbarItem(placement: .principal) { SubsStatusIndicator() }
        ToolbarItem(placement: .topBarTrailing) { trailingToolbarItem }
    }
    
    @ToolbarContentBuilder var bottomToolbar: some ToolbarContent {
        ToolbarItem(placement: .bottomBar) {
            HStack {
                leadingToolbarItem
                Spacer()
                SubsStatusIndicator()
                Spacer()
                trailingToolbarItem
            }
            .contentShape(Rectangle())
            .onTapGesture { scrollToSearchBar = true }
        }
    }

    @ToolbarContentBuilder func bottomToolbarGroup() -> some ToolbarContent {
        ToolbarItemGroup(placement: viewOnScreen ? .bottomBar : .principal) {
            leadingToolbarItem
            Spacer()
            SubsStatusIndicator()
            Spacer()
            trailingToolbarItem
        }
    }
    
    @ViewBuilder var leadingToolbarItem: some View {
        let user = chatModel.currentUser ?? User.sampleData
        ZStack(alignment: .topTrailing) {
            ProfileImage(imageStr: user.image, size: 32, color: Color(uiColor: .quaternaryLabel))
                .padding([.top, .trailing], 3)
            let allRead = chatModel.users
                .filter { u in !u.user.activeUser && !u.user.hidden }
                .allSatisfy { u in u.unreadCount == 0 }
            if !allRead {
                unreadBadge(size: 12)
            }
        }
        .onTapGesture {
            userPickerShown = true
        }
    }
    
    @ViewBuilder var trailingToolbarItem: some View {
        switch chatModel.chatRunning {
        case .some(true): EmptyView() // FAB replaces toolbar compose button
        case .some(false): chatStoppedIcon()
        case .none: EmptyView()
        }
    }
    
    private var chatList: some View {
        return ZStack {
            ScrollViewReader { scrollProxy in
                List {
                    if !chatModel.chats.isEmpty {
                        if oneHandUI {
                            Color.clear
                                .frame(height: oneHandSearchBarReservedHeight)
                                .id("searchBar")
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                        } else {
                            ChatListSearchBar(
                                searchMode: $searchMode,
                                searchFocussed: $searchFocussed,
                                searchText: $searchText,
                                searchShowingInqalaabLink: $searchShowingInqalaabLink,
                                searchChatFilteredByInqalaabLink: $searchChatFilteredByInqalaabLink,
                                parentSheet: $sheet
                            )
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .frame(maxWidth: .infinity)
                            .id("searchBar")
                        }
                    }
                    // Inqalaab: ChatListRows is a separate View struct with its own
                    // @EnvironmentObject observation. This ensures SwiftUI re-evaluates
                    // the ForEach when chatModel.chats changes, even though the parent
                    // NavStackCompat closure is not re-evaluated.
                    ChatListRows(parentSheet: $sheet, oneHandUI: oneHandUI, highlightOpenChat: useSplit)
                    // OneHandUI toggle removed from chat list — available in Settings > Appearance
                    // Inqalaab: AddressCreationCard removed — Safety Hub handles address creation
                }
                .listStyle(.plain)
                .onChange(of: chatModel.chatId) { currentChatId in
                    if let chatId = chatModel.chatToTop, currentChatId != chatId {
                        chatModel.chatToTop = nil
                        chatModel.popChat(chatId)
                    }
                    stopAudioPlayer()
                }
                .onChange(of: chatModel.currentUser?.userId) { _ in
                    stopAudioPlayer()
                }
                .onChange(of: scrollToSearchBar) { scrollToSearchBar in
                    if scrollToSearchBar {
                        Task { self.scrollToSearchBar = false }
                        if oneHandUI {
                            searchFocussed = true
                        } else {
                            withAnimation { scrollProxy.scrollTo("searchBar") }
                        }
                    }
                }
            }
            // QR overlay removed from here — now rendered inside ChatListRows
        }
    }

    @ViewBuilder private func inqalaabAddressQRCode(_ userAddress: UserContactLink) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Text("Your ChatFort Address")
                .font(.title2)
                .fontWeight(.bold)
                .foregroundColor(theme.colors.onBackground)
            Text("Show this QR code to connect")
                .font(.subheadline)
                .foregroundColor(theme.colors.secondary)
            InqalaabCreatedLinkQRCode(link: userAddress.connLinkContact, short: .constant(false), withLogo: false)
                .frame(maxWidth: 260, maxHeight: 260)
                .padding(.horizontal, 24)
            Text("Scan each other's code to chat securely")
                .font(.caption)
                .foregroundColor(theme.colors.secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 16)
    }
    
    @ViewBuilder private func noChatsView() -> some View {
        if searchString().isEmpty {
            switch chatTagsModel.activeFilter {
            case .presetTag: Text("No filtered chats") // this should not happen
            case let .userTag(tag): Text("No chats in list \(tag.chatTagText)")
            case .unread:
                Button {
                    chatTagsModel.activeFilter = nil
                } label: {
                    HStack {
                        Image(systemName: "line.3.horizontal.decrease")
                        Text("No unread chats")
                    }
                }
            case .none: Text("No chats")
            }
        } else {
            Text("No chats found")
        }
    }

    
    private func unreadBadge(size: CGFloat = 18) -> some View {
        Circle()
            .frame(width: size, height: size)
            .foregroundColor(theme.colors.primary)
    }
    
    @ViewBuilder private func chatView() -> some View {
        if let chatId = chatModel.chatId, let chat = chatModel.getChat(chatId) {
            let im = ItemsModel.shared
            ChatView(
                chat: chat,
                im: im,
                mergedItems: BoxedValue(MergedItems.create(im, [])),
                floatingButtonModel: FloatingButtonModel(im: im),
                scrollToItemId: $scrollToItemId
            )
        }
    }
    
    func stopAudioPlayer() {
        VoiceItemState.smallView.values.forEach { $0.audioPlayer?.stop() }
        VoiceItemState.smallView = [:]
    }
    
    private func filteredChats() -> [Chat] {
        let allChats = chatModel.chats
        let activeFilter = chatTagsModel.activeFilter
        if let linkChatId = searchChatFilteredByInqalaabLink {
            return chatModel.chats.filter { $0.id == linkChatId }
        } else {
            let s = searchString()
            let result: [Chat]
            if s == "" {
                result = allChats.filter { chat in
                    let del = chat.chatInfo.chatDeleted
                    let card = chat.chatInfo.contactCard
                    let filt = filtered(chat)
                    let pass = !del && !card && filt
                    return pass
                }
            } else {
                result = allChats.filter { chat in
                    let cInfo = chat.chatInfo
                    return switch cInfo {
                    case let .direct(contact):
                        !contact.chatDeleted && !chat.chatInfo.contactCard && (
                            ( viewNameContains(cInfo, s) ||
                              contact.profile.displayName.localizedLowercase.contains(s) ||
                              contact.fullName.localizedLowercase.contains(s)
                            )
                        )
                    case .group: viewNameContains(cInfo, s)
                    case .local: viewNameContains(cInfo, s)
                    case .contactRequest: viewNameContains(cInfo, s)
                    case let .contactConnection(conn): conn.localAlias.localizedLowercase.contains(s)
                    case .invalidJSON: false
                    }
                }
            }
            return result
        }

        func filtered(_ chat: Chat) -> Bool {
            switch chatTagsModel.activeFilter {
            case let .presetTag(tag): presetTagMatchesChat(tag, chat.chatInfo, chat.chatStats)
            case let .userTag(tag): chat.chatInfo.chatTags?.contains(tag.chatTagId) == true
            case .unread: chat.unreadTag
            case .none: true
            }
        }

        func viewNameContains(_ cInfo: ChatInfo, _ s: String) -> Bool {
            cInfo.chatViewName.localizedLowercase.contains(s)
        }
    }
    
    func searchString() -> String {
        searchShowingInqalaabLink ? "" : searchText.trimmingCharacters(in: .whitespaces).localizedLowercase
    }
}

struct SubsStatusIndicator: View {
    @State private var subs: SMPServerSubs = SMPServerSubs.newSMPServerSubs
    @State private var hasSess: Bool = false
    @State private var task: Task<Void, Never>?
    @State private var showServersSummary = false

    @AppStorage(DEFAULT_SHOW_SUBSCRIPTION_PERCENTAGE) private var showSubscriptionPercentage = false

    var body: some View {
        Button {
            showServersSummary = true
        } label: {
            // Inqalaab: Security status pill — shows connection state
            HStack(spacing: 5) {
                Image(systemName: hasSess ? "lock.shield.fill" : "arrow.triangle.2.circlepath")
                    .font(.system(size: 12, weight: .semibold))
                Text(hasSess ? "Protected" : "Connecting…")
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize()
            }
            .foregroundColor(hasSess ? InqalaabGreen : .secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(hasSess ? InqalaabGreen.opacity(0.12) : Color.secondary.opacity(0.1))
            )
        }
        .disabled(ChatModel.shared.chatRunning != true)
        .onAppear {
            startTask()
        }
        .onDisappear {
            stopTask()
        }
        .appSheet(isPresented: $showServersSummary) {
            ServersSummaryView()
                .environment(\EnvironmentValues.refresh as! WritableKeyPath<EnvironmentValues, RefreshAction?>, nil)
        }
    }

    private func startTask() {
        task = Task {
            while !Task.isCancelled {
                if AppChatState.shared.value == .active, ChatModel.shared.chatRunning == true {
                    do {
                        let (subs, hasSess) = try await getAgentSubsTotal()
                        await MainActor.run {
                            self.subs = subs
                            self.hasSess = hasSess
                        }
                    } catch let error {
                        logger.error("getSubsTotal error: \(responseError(error))")
                    }
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000) // Sleep for 1 second
            }
        }
    }

    func stopTask() {
        task?.cancel()
        task = nil
    }
}

struct ChatListSearchBar: View {
    @EnvironmentObject var m: ChatModel
    @EnvironmentObject var theme: AppTheme
    @EnvironmentObject var chatTagsModel: ChatTagsModel
    @StateObject private var connectProgressManager = ConnectProgressManager.shared
    @Binding var searchMode: Bool
    @FocusState.Binding var searchFocussed: Bool
    @Binding var searchText: String
    @Binding var searchShowingInqalaabLink: Bool
    @Binding var searchChatFilteredByInqalaabLink: String?
    @Binding var parentSheet: SomeSheet<AnyView>?
    @State private var ignoreSearchTextChange = false

    var body: some View {
        VStack(spacing: 12) {
            ScrollView([.horizontal], showsIndicators: false) { TagsView(parentSheet: $parentSheet, searchText: $searchText) }
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                    TextField("Search or paste ChatFort link", text: $searchText)
                        .foregroundColor(searchShowingInqalaabLink ? theme.colors.secondary : theme.colors.onBackground)
                        .disabled(searchShowingInqalaabLink)
                        .focused($searchFocussed)
                        .frame(maxWidth: .infinity)
                    if connectProgressManager.showConnectProgress != nil {
                        ProgressView()
                    }
                    if !searchText.isEmpty {
                        Image(systemName: "xmark.circle.fill")
                            .onTapGesture {
                                searchText = ""
                            }
                    }
                }
                .padding(EdgeInsets(top: 7, leading: 7, bottom: 7, trailing: 7))
                .foregroundColor(theme.colors.secondary)
                .background(Color(.tertiarySystemFill))
                .cornerRadius(10.0)

                if searchFocussed {
                    Text("Cancel")
                        .foregroundColor(theme.colors.primary)
                        .onTapGesture {
                            searchText = ""
                            searchFocussed = false
                        }
                } else if m.chats.count > 0 {
                    toggleFilterButton()
                }
            }
        }
        .onChange(of: searchFocussed) { sf in
            withAnimation { searchMode = sf }
        }
        .onChange(of: searchText) { t in
            if ignoreSearchTextChange {
                ignoreSearchTextChange = false
            } else {
                if let link = strHasSingleInqalaabLink(t.trimmingCharacters(in: .whitespaces)) { // if SimpleX link is pasted, show connection dialogue
                    searchFocussed = false
                    if case let .simplexLink(_, linkType, _, smpHosts) = link.format {
                        ignoreSearchTextChange = true
                        searchText = inqalaabLinkText(linkType, smpHosts)
                    }
                    searchShowingInqalaabLink = true
                    searchChatFilteredByInqalaabLink = nil
                    connect(link.text)
                } else {
                    if t != "" { // if some other text is pasted, enter search mode
                        searchFocussed = true
                    } else {
                        ConnectProgressManager.shared.cancelConnectProgress()
                    }
                    searchShowingInqalaabLink = false
                    searchChatFilteredByInqalaabLink = nil
                }
            }
        }
        .onChange(of: chatTagsModel.activeFilter) { _ in
            searchText = ""
        }
    }

    private func toggleFilterButton() -> some View {
        let showUnread = chatTagsModel.activeFilter == .unread
        return ZStack {
            Color.clear
                .frame(width: 22, height: 22)
            Image(systemName: showUnread ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                .resizable()
                .scaledToFit()
                .foregroundColor(showUnread ? theme.colors.primary : theme.colors.secondary)
                .frame(width: showUnread ? 22 : 16, height: showUnread ? 22 : 16)
                .onTapGesture {
                    if chatTagsModel.activeFilter == .unread {
                        chatTagsModel.activeFilter = nil
                    } else {
                        chatTagsModel.activeFilter = .unread
                    }
                }
        }
    }

    private func connect(_ link: String) {
        planAndConnect(
            link,
            theme: theme,
            dismiss: false,
            cleanup: {
                searchText = ""
                searchFocussed = false
            },
            filterKnownContact: { searchChatFilteredByInqalaabLink = $0.id },
            filterKnownGroup: { searchChatFilteredByInqalaabLink = $0.id }
        )
    }
}

struct TagsView: View {
    @EnvironmentObject var chatTagsModel: ChatTagsModel
    @EnvironmentObject var chatModel: ChatModel
    @EnvironmentObject var theme: AppTheme
    @Binding var parentSheet: SomeSheet<AnyView>?
    @Binding var searchText: String

    var body: some View {
        HStack {
            tagsView()
        }
    }
    
    @ViewBuilder private func tagsView() -> some View {
        if chatTagsModel.presetTags.count > 1 {
            if chatTagsModel.presetTags.count + chatTagsModel.userTags.count <= 3 {
                expandedPresetTagsFiltersView()
            } else {
                collapsedTagsFilterView()
                ForEach(PresetTag.allCases, id: \.id) { (tag: PresetTag) in
                    if !tag.сollapse && (chatTagsModel.presetTags[tag] ?? 0) > 0 {
                        expandedTagFilterView(tag)
                    }
                }
            }
        }
        let selectedTag: ChatTag? = if case let .userTag(tag) = chatTagsModel.activeFilter {
            tag
        } else {
            nil
        }
        ForEach(chatTagsModel.userTags, id: \.id) { tag in
            let current = tag == selectedTag
            let color: Color = current ? .accentColor : .secondary
            ZStack {
                HStack(spacing: 4) {
                    if let emoji = tag.chatTagEmoji {
                        Text(emoji).font(.system(size: 12))
                    } else {
                        Image(systemName: current ? "tag.fill" : "tag")
                            .foregroundColor(current ? .white : color)
                            .font(.system(size: 12))
                    }
                    ZStack {
                        let badge = Text(verbatim: (chatTagsModel.unreadTags[tag.chatTagId] ?? 0) > 0 ? " ●" : "").font(.footnote)
                        (Text(tag.chatTagText).fontWeight(.semibold) + badge).foregroundColor(.clear)
                        Text(tag.chatTagText).fontWeight(current ? .semibold : .regular)
                            .foregroundColor(current ? .white : color) + badge.foregroundColor(current ? .white.opacity(0.8) : theme.colors.primary)
                    }
                    .font(.system(size: 13))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(current ? InqalaabGreen : theme.colors.secondary.opacity(0.1))
                )
                .onTapGesture {
                    setActiveFilter(filter: .userTag(tag))
                }
                .onLongPressGesture {
                    let screenHeight = activeWindowHeight()
                    let reservedSpace: Double = 4 * 44 // 2 for padding, 1 for "Create list" and another for extra tag
                    let tagsSpace = Double(max(chatTagsModel.userTags.count, 3)) * 44
                    let fraction = min((reservedSpace + tagsSpace) / screenHeight, 0.62)

                    parentSheet = SomeSheet(
                        content: {
                            AnyView(
                                NavigationView {
                                    TagListView(chat: nil)
                                        .modifier(ThemedBackground(grouped: true))
                                }
                            )
                        },
                        id: "tag list",
                        fraction: fraction
                    )
                }
            }
        }
        
        Button {
            parentSheet = SomeSheet(
                content: {
                    AnyView(
                        NavigationView {
                            TagListEditor()
                        }
                    )
                },
                id: "tag create"
            )
        } label: {
            if chatTagsModel.userTags.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                    Text("Add list")
                }
            } else {
                Image(systemName: "plus")
            }
        }
        .foregroundColor(.secondary)
    }

    @ViewBuilder private func expandedTagFilterView(_ tag: PresetTag) -> some View {
        let selectedPresetTag: PresetTag? = if case let .presetTag(tag) = chatTagsModel.activeFilter {
            tag
        } else {
            nil
        }
        let active = tag == selectedPresetTag
        let (icon, text) = presetTagLabel(tag: tag, active: active)
        let color: Color = active ? .accentColor : .secondary

        HStack(spacing: 4) {
            Image(systemName: icon)
                .foregroundColor(active ? .white : color)
                .font(.system(size: 12))
            ZStack {
                Text(text).fontWeight(.semibold).foregroundColor(.clear)
                Text(text).fontWeight(active ? .semibold : .regular)
                    .foregroundColor(active ? .white : color)
            }
            .font(.system(size: 13))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(active ? InqalaabGreen : theme.colors.secondary.opacity(0.1))
        )
        .onTapGesture {
            setActiveFilter(filter: .presetTag(tag))
        }
    }

    private func expandedPresetTagsFiltersView() -> some View {
        ForEach(PresetTag.allCases, id: \.id) { tag in
            if (chatTagsModel.presetTags[tag] ?? 0) > 0 {
                expandedTagFilterView(tag)
            }
        }
    }
    
    @ViewBuilder private func collapsedTagsFilterView() -> some View {
        let selectedPresetTag: PresetTag? = if case let .presetTag(tag) = chatTagsModel.activeFilter {
            tag
        } else {
            nil
        }
        Menu {
            if chatTagsModel.activeFilter != nil || !searchText.isEmpty {
                Button {
                    chatTagsModel.activeFilter = nil
                    searchText = ""
                } label: {
                    HStack {
                        Image(systemName: "list.bullet")
                        Text("All")
                    }
                }
            }
            ForEach(PresetTag.allCases, id: \.id) { tag in
                if (chatTagsModel.presetTags[tag] ?? 0) > 0 && tag.сollapse {
                    Button {
                        setActiveFilter(filter: .presetTag(tag))
                    } label: {
                        let (systemName, text) = presetTagLabel(tag: tag, active: tag == selectedPresetTag)
                        HStack {
                            Image(systemName: systemName)
                            Text(text)
                        }
                    }
                }
            }
        } label: {
            if let tag = selectedPresetTag, tag.сollapse {
                let (systemName, _) = presetTagLabel(tag: tag, active: true)
                Image(systemName: systemName)
                    .foregroundColor(.accentColor)
            } else {
                Image(systemName: "list.bullet")
                    .foregroundColor(.secondary)
            }
        }
        .frame(minWidth: 28)
    }
    
    private func presetTagLabel(tag: PresetTag, active: Bool) -> (String, LocalizedStringKey) {
        switch tag {
        case .groupReports: (active ? "flag.fill" : "flag", "Reports")
        case .favorites: (active ? "star.fill" : "star", "Favorites")
        case .contacts: (active ? "person.fill" : "person", "Contacts")
        case .groups: (active ? "person.2.fill" : "person.2", "Groups")
        case .business: (active ? "briefcase.fill" : "briefcase", "Businesses")
        case .notes: (active ? "folder.fill" : "folder", "Notes")
        }
    }

    private func setActiveFilter(filter: ActiveFilter) {
        if filter != chatTagsModel.activeFilter {
            chatTagsModel.activeFilter = filter
        } else {
            chatTagsModel.activeFilter = nil
        }
    }
}

func chatStoppedIcon() -> some View {
    Button {
        AlertManager.shared.showAlertMsg(
            title: "Chat is stopped",
            message: "You can start chat via app Settings / Database or by restarting the app"
        )
    } label: {
        Image(systemName: "exclamationmark.octagon.fill").foregroundColor(.red)
    }
}

func presetTagMatchesChat(_ tag: PresetTag, _ chatInfo: ChatInfo, _ chatStats: ChatStats) -> Bool {
    switch tag {
    case .groupReports:
        chatStats.reportsCount > 0
    case .favorites:
        chatInfo.chatSettings?.favorite == true
    case .contacts:
        switch chatInfo {
        case let .direct(contact): !contact.isContactCard && !contact.chatDeleted
        case .contactRequest: true
        case .contactConnection: true
        case let .group(groupInfo, _): groupInfo.businessChat?.chatType == .customer
        default: false
        }
    case .groups:
        switch chatInfo {
        case let .group(groupInfo, _): groupInfo.businessChat == nil
        default: false
        }
    case .business:
        chatInfo.groupInfo?.businessChat?.chatType == .business
    case .notes:
        switch chatInfo {
        case .local: true
        default: false
        }
    }
}

// MARK: - Inqalaab Reactive Views
// These separate View structs have their own @EnvironmentObject observation.
// SwiftUI directly invalidates them when chatModel publishes, bypassing the
// stale NavStackCompat closure that prevents the parent from re-evaluating.

/// Reactive ForEach wrapper that re-renders chat rows when chatModel.chats changes.
// MARK: - Side by side (iPad, unfolded iPhone Duo)

let DEFAULT_SPLIT_CHAT_LAYOUT_OFF = "chatfortSplitChatLayoutOff"

/// ChatFort's dark green, top and bottom, as on the welcome screens.
let splitListTopGreen = Color(red: 0.043, green: 0.102, blue: 0.071)
let splitListBottomGreen = Color(red: 0.02, green: 0.02, blue: 0.02)

extension Notification.Name {
    /// Posted just before the chat layout switches between one column and side by side.
    static let chatLayoutWillSwitch = Notification.Name("chatfortChatLayoutWillSwitch")
}

private struct ChatInSplitDetailKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The chat is the right-hand pane next to the chat list, not pushed on a stack.
    var chatInSplitDetail: Bool {
        get { self[ChatInSplitDetailKey.self] }
        set { self[ChatInSplitDetailKey.self] = newValue }
    }
}

/// The right-hand pane: the open chat, or a calm placeholder. It watches the model itself, so it never shows a stale
/// chat from an old closure.
private struct ChatSplitDetail: View {
    @EnvironmentObject var chatModel: ChatModel
    @EnvironmentObject var theme: AppTheme
    @Binding var scrollToItemId: ChatItem.ID?
    @State private var showPlaceholder = false
    @State private var shownChatId: ChatId? = nil

    var body: some View {
        let chatId = chatModel.chatId
        let chat = chatId.flatMap { chatModel.getChat($0) }
        // The open chat was deleted, or the profile changed: close it.
        let vanished = chatId != nil && chat == nil && chatId == shownChatId
        Group {
            if let chatId, let chat {
                let im = ItemsModel.shared
                ChatView(
                    chat: chat,
                    im: im,
                    mergedItems: BoxedValue(MergedItems.create(im, [])),
                    floatingButtonModel: FloatingButtonModel(im: im),
                    scrollToItemId: $scrollToItemId
                )
                .environment(\.chatInSplitDetail, true)
                .onAppear { shownChatId = chatId }
            } else if chatId != nil {
                theme.colors.background.ignoresSafeArea()
            } else {
                placeholder.opacity(showPlaceholder ? 1 : 0)
            }
        }
        // Switching chats closes the open one for a moment: don't flash the placeholder.
        .task(id: chatId == nil) {
            showPlaceholder = false
            guard chatId == nil else { return }
            try? await Task.sleep(nanoseconds: 350_000000)
            withAnimation(.easeIn(duration: 0.2)) { showPlaceholder = true }
        }
        .onChange(of: vanished) { gone in
            if gone {
                DispatchQueue.main.async {
                    if let id = chatModel.chatId, id == shownChatId, chatModel.getChat(id) == nil {
                        chatModel.chatId = nil
                    }
                }
            }
        }
    }

    private var placeholder: some View {
        VStack(spacing: 14) {
            Image(theme.colors.isLight ? "logo" : "logo-light")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 88, height: 88)
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .shadow(color: InqalaabGreen.opacity(0.35), radius: 24, y: 10)
            Text("Select a chat")
                .font(.title3.weight(.medium))
                .foregroundColor(theme.colors.onBackground.opacity(0.75))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The same wallpaper as an open chat, so the pane doesn't change colour when a chat opens.
        .background { SplitChatBackdrop().ignoresSafeArea() }
    }
}

private struct ChatListRows: View {
    @EnvironmentObject var chatModel: ChatModel
    @EnvironmentObject var chatTagsModel: ChatTagsModel
    @EnvironmentObject var theme: AppTheme
    @Binding var parentSheet: SomeSheet<AnyView>?
    var oneHandUI: Bool
    /// Side by side: the open chat's row is highlighted.
    var highlightOpenChat = false

    var body: some View {
        let cs = chatModel.chats.filter { chat in
            !chat.chatInfo.chatDeleted && !chat.chatInfo.contactCard && tagFilterMatch(chat)
        }
        if #available(iOS 16.0, *) {
            ForEach(cs, id: \.viewId) { chat in
                let open = highlightOpenChat && chatModel.chatId == chat.chatInfo.id
                ChatListNavLink(chat: chat, parentSheet: $parentSheet)
                    .scaleEffect(x: 1, y: oneHandUI ? -1 : 1, anchor: .center)
                    .padding(.trailing, -16)
                    .disabled(chatModel.chatRunning != true || chatModel.deletedChats.contains(chat.chatInfo.id))
                    .listRowBackground(
                        open
                        ? AnyView(RoundedRectangle(cornerRadius: 14).fill(InqalaabGreen.opacity(0.2)).padding(.horizontal, 8).padding(.vertical, 2))
                        : AnyView(Color.clear)
                    )
                    .accessibilityAddTraits(open ? .isSelected : [])
            }
            .offset(x: -8)
        } else {
            ForEach(cs, id: \.viewId) { chat in
                ChatListNavLink(chat: chat, parentSheet: $parentSheet)
                    .scaleEffect(x: 1, y: oneHandUI ? -1 : 1, anchor: .center)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets())
                    .background { theme.colors.background }
                    .disabled(chatModel.chatRunning != true || chatModel.deletedChats.contains(chat.chatInfo.id))
            }
        }

        // Inqalaab: QR code shown inline as a list item (not overlay) when no real chats exist
        if !hasRealChats, let userAddress = chatModel.userAddress {
            VStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color(red: 0, green: 0.6, blue: 0.4).opacity(0.15))
                        .frame(width: 80, height: 80)
                    Image(systemName: "shield.checkered")
                        .font(.system(size: 36))
                        .foregroundColor(Color(red: 0, green: 0.6, blue: 0.4))
                }

                Text("Ready to Connect Securely")
                    .font(.title3)
                    .fontWeight(.bold)
                    .foregroundColor(theme.colors.onBackground)
                Text("Share your QR code or scan a friend's code to start chatting")
                    .font(.caption)
                    .foregroundColor(theme.colors.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                InqalaabCreatedLinkQRCode(link: userAddress.connLinkContact, short: .constant(false), withLogo: false)
                    .frame(maxWidth: 180, maxHeight: 180)
                    .padding(.horizontal, 24)
            }
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .scaleEffect(x: 1, y: oneHandUI ? -1 : 1, anchor: .center)
        }
    }

    private var hasRealChats: Bool {
        chatModel.chats.contains { chat in
            if case .local = chat.chatInfo { return false }
            return !chat.chatInfo.chatDeleted && !chat.chatInfo.contactCard
        }
    }

    private func tagFilterMatch(_ chat: Chat) -> Bool {
        switch chatTagsModel.activeFilter {
        case let .presetTag(tag): presetTagMatchesChat(tag, chat.chatInfo, chat.chatStats)
        case let .userTag(tag): chat.chatInfo.chatTags?.contains(tag.chatTagId) == true
        case .unread: chat.unreadTag
        case .none: true
        }
    }
}

/// Reactive QR code overlay that shows when no real chats exist (only Notes).
/// Hides automatically when a real chat connects.
private struct ChatListQROverlay: View {
    @EnvironmentObject var chatModel: ChatModel
    @EnvironmentObject var theme: AppTheme
    var oneHandUI: Bool

    var body: some View {
        let hasRealChats = chatModel.chats.contains { chat in
            if case .local = chat.chatInfo { return false }  // Notes doesn't count
            return !chat.chatInfo.chatDeleted && !chat.chatInfo.contactCard
        }
        if !hasRealChats, let userAddress = chatModel.userAddress {
            VStack(spacing: 12) {
                // Shield icon with background circle
                ZStack {
                    Circle()
                        .fill(InqalaabGreen.opacity(0.15))
                        .frame(width: 80, height: 80)
                    Image(systemName: "shield.checkered")
                        .font(.system(size: 36))
                        .foregroundColor(InqalaabGreen)
                }

                Text("Ready to Connect Securely")
                    .font(.title3)
                    .fontWeight(.bold)
                    .foregroundColor(theme.colors.onBackground)
                Text("Share your QR code or scan a friend's code to start chatting")
                    .font(.caption)
                    .foregroundColor(theme.colors.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                InqalaabCreatedLinkQRCode(link: userAddress.connLinkContact, short: .constant(false), withLogo: false)
                    .frame(maxWidth: 160, maxHeight: 160)
                    .padding(.horizontal, 24)
            }
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .scaleEffect(x: 1, y: oneHandUI ? -1 : 1, anchor: .center)
        }
    }
}

struct ChatListView_Previews: PreviewProvider {
    @State static var userPickerSheet: UserPickerSheet? = .none

    static var previews: some View {
        let chatModel = ChatModel()
        chatModel.updateChats([
            ChatData(
                chatInfo: ChatInfo.sampleData.direct,
                chatItems: [ChatItem.getSample(1, .directSnd, .now, "hello")]
            ),
            ChatData(
                chatInfo: ChatInfo.sampleData.group,
                chatItems: [ChatItem.getSample(1, .directSnd, .now, "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat. Duis aute irure dolor in reprehenderit in voluptate velit esse cillum dolore eu fugiat nulla pariatur. Excepteur sint occaecat cupidatat non proident, sunt in culpa qui officia deserunt mollit anim id est laborum.")]
            ),
            ChatData(
                chatInfo: ChatInfo.sampleData.contactRequest,
                chatItems: []
            )

        ])
        return Group {
            ChatListView(activeUserPickerSheet: $userPickerSheet)
                .environmentObject(chatModel)
            ChatListView(activeUserPickerSheet: $userPickerSheet)
                .environmentObject(ChatModel())
        }
    }
}

/// The chat wallpaper behind an empty chat pane, toned like the open chat's.
private struct SplitChatBackdrop: View {
    @EnvironmentObject var theme: AppTheme

    var body: some View {
        let wallpaperType = theme.wallpaper.type
        let background = theme.wallpaper.background ?? wallpaperType.defaultBackgroundColor(theme.base, theme.colors.background)
        let tint = theme.wallpaper.tint ?? wallpaperType.defaultTintColor(theme.base)
        ZStack {
            if let image = wallpaperType.image {
                Color.clear.modifier(ChatViewBackground(image: image, imageType: wallpaperType, background: background, tint: tint))
                    .blur(radius: splitWallpaperBlur(wallpaperType), opaque: true)
            } else {
                theme.colors.background
            }
            SplitChatScrim()
        }
    }
}

/// Beside the list, a full-screen wallpaper picture (such as the padlock) is blurred into a soft glow: drawn across a
/// large pane it would sit huge behind the messages. Tiled patterns stay sharp.
func splitWallpaperBlur(_ type: WallpaperType) -> CGFloat {
    switch type {
    case let .preset(filename, _): PresetWallpaper.from(filename)?.isFillMode == true ? 64 : 0
    case let .image(_, _, scaleType): scaleType == .repeat ? 0 : 64
    default: 0
    }
}

/// Beside the list, the wallpaper is toned down a little, so messages stand out on a large screen.
struct SplitChatScrim: View {
    @EnvironmentObject var theme: AppTheme

    var body: some View {
        if !theme.colors.isLight {
            Color.black.opacity(0.22).allowsHitTesting(false)
        }
    }
}
