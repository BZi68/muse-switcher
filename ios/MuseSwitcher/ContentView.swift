import SwiftUI
import UIKit
import WebKit

/// Root navigation, redesigned for the iPhone this app actually runs on.
///
/// The old NavigationSplitView is an iPad pattern: on a phone it collapses
/// into a sidebar list you have to go back to for every switch, and the
/// dashboard hid inside it as just another row. Now the dashboard IS the
/// root of a NavigationStack, an account pushes on top of it (so the native
/// back button and edge-swipe return to the dashboard), and switching
/// accounts from inside an account is one tap on the name pill in the
/// navigation bar, which opens the switcher sheet with mini quota bars.
///
/// `store.selection` stays the single source of truth — it is already
/// persisted, and the add-account flow drives it — and the navigation path
/// simply mirrors it. Both directions are guarded by equality checks, so
/// syncing settles instead of looping.
struct ContentView: View {
    @EnvironmentObject private var store: AccountStore
    @ObservedObject private var webViewManager = WebViewManager.shared
    @State private var showAddAccount = false
    @State private var currentWebView: WKWebView?
    @State private var currentAccountID: UUID?
    @State private var showDownloadShare = false
    @AppStorage("keepAwakeForAutoApprove") private var keepAwake = false
    /// Observed so overlay text re-renders when the language changes.
    @AppStorage(Lang.preferenceKey) private var appLanguage = "auto"
    @State private var watchRefreshTask: Task<Void, Never>?
    @Environment(\.scenePhase) private var scenePhase
    /// Hidden watcher web views for auto-approve accounts (max 4 at a
    /// time, rotating every 60s when more accounts are ON), kept in
    /// the view hierarchy behind the UI so their pages stay alive and
    /// laid out while the user is on the dashboard or another account.
    /// The manager owns the WKWebViews; this only mounts them.
    @State private var watchedWebViews: [UUID: WKWebView] = [:]
    @State private var watchRotation = 0

    var body: some View {
        // State-driven root, NOT a NavigationStack path. Switching
        // accounts used to replace the single path element in place
        // ([old] -> [new], same depth); SwiftUI swallowed that more
        // often than not — the switcher sheet closed and the old
        // account stayed on screen. Now store.selection directly
        // picks the root screen, so a switch is a plain re-render
        // that cannot be lost in a navigation transition. Each
        // screen keeps its own NavigationStack for its toolbar.
        Group {
            if case let .account(id) = store.selection {
                NavigationStack {
                    accountDestination(id: id)
                }
            } else {
                NavigationStack {
                    DashboardView(onAddAccount: { showAddAccount = true })
                }
            }
        }
        .background {
            // Behind the (opaque) dashboard / account page: real size
            // so approval buttons have geometry, never hit-testable,
            // never shown. The on-screen account is excluded — its own
            // page is already mounted visibly.
            ZStack {
                ForEach(Array(watchedWebViews.keys), id: \.self) { id in
                    if let webView = watchedWebViews[id] {
                        MuseWebView(webView: webView)
                            .frame(width: 393, height: 852)
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .onAppear {
            applySelection(store.selection)
            applyKeepAwake()
            refreshWatchedAccounts()
        }
        .onChange(of: store.accounts) { _, _ in scheduleWatchedRefresh() }
        .onChange(of: store.selection) { _, _ in scheduleWatchedRefresh() }
        .task(id: scenePhase) {
            // Native watcher tick: JS timers in a hidden WKWebView can
            // be throttled, so scan + drain from here every 5s, and
            // rotate the watched batch every 60s when more than 4
            // accounts have auto-approve on.
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard scenePhase == .active else { continue }
                ticks += 1
                if ticks % 12 == 0 {
                    watchRotation += 1
                    refreshWatchedAccounts()
                }
                let onScreenID = currentAccountID
                for account in store.accounts where account.autoApprove {
                    WebViewManager.shared.scanAutoApprove(
                        accountID: account.id, hidden: account.id != onScreenID)
                    WebViewManager.shared.drainAutoApproveLog(accountID: account.id)
                }
            }
        }
        .onChange(of: keepAwake) { _, _ in applyKeepAwake() }
        .onChange(of: scenePhase) { _, phase in
            applyKeepAwake()
            if phase == .active { refreshWatchedAccounts() }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: store.selection) { _, newSelection in
            applySelection(newSelection)
        }
        .sheet(isPresented: $showAddAccount) {
            AddAccountView()
        }
        // Login popup, at the root so it shows above whichever screen
        // opened it (account, dashboard, group chat). It is driven by
        // WebViewManager.popupWebView and nothing else: it appears when
        // a login popup is created and disappears when the manager
        // clears it, so it can never be a hidden window.
        .fullScreenCover(isPresented: popupBinding) {
            if let popup = webViewManager.popupWebView {
                PopupWebView(popup: popup)
            }
        }
        // Keep-awake reminder pill. It sits BELOW the navigation bar
        // (44pt inline bar + gap), not on top of it: at the very top it
        // covered the back button and the account-switch pill and ate
        // their taps. It is also non-interactive, so even where it
        // overlaps page content every tap passes through to the page,
        // the back button, and the switch pill underneath.
        .overlay(alignment: .top) {
            if keepAwake && scenePhase == .active {
                Text(tr("☀️ Keep-awake on — screen stays on for auto-approve"))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.orange.opacity(0.9), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.top, 54)
                    .allowsHitTesting(false)
                    .accessibilityLabel(tr("Keep-awake on, screen stays on for auto-approve"))
            }
        }
        // Download + upstream-error banners share ONE bottom overlay
        // stack: as two separate overlays they sat at the exact same
        // spot and the later one covered the earlier one's buttons.
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                if let message = webViewManager.upstreamMessage {
                    HStack(spacing: 12) {
                        Text(message)
                            .font(.footnote)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                        Button(tr("Reload")) { webViewManager.reloadUpstreamAccount() }
                            .font(.footnote.bold())
                        Button {
                            webViewManager.dismissUpstreamMessage()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .accessibilityLabel(tr("Dismiss"))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .shadow(radius: 8, y: 2)
                }
                if let message = webViewManager.downloadMessage {
                    HStack(spacing: 12) {
                        Text(message)
                            .font(.footnote)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                        if webViewManager.downloadedFileURL != nil {
                            Button(tr("Share")) { showDownloadShare = true }
                                .font(.footnote.bold())
                        }
                        Button {
                            webViewManager.dismissDownloadMessage()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .accessibilityLabel(tr("Dismiss"))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .shadow(radius: 8, y: 2)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .sheet(isPresented: $showDownloadShare) {
            if let fileURL = webViewManager.downloadedFileURL {
                ShareSheet(items: [fileURL])
            }
        }
    }

    /// Binding for the login popup cover. Clearing it from the UI side
    /// (there is no swipe-to-dismiss on a full-screen cover, so this is
    /// only the programmatic path) closes the popup in the manager.
    private var popupBinding: Binding<Bool> {
        Binding(
            get: { webViewManager.popupWebView != nil },
            set: { showing in
                if !showing, let popup = webViewManager.popupWebView {
                    webViewManager.dismissPopup(popup)
                }
            }
        )
    }

    // MARK: - Destination

    /// Picks the auto-approve accounts watched right now (max 4,
    /// rotating window when more are ON), creates their web views if
    /// needed — a never-opened account loads muse.ai root, whose
    /// global Approvals panel the hidden watcher can open itself —
    /// and mounts the ones not on screen. Existing pages are never
    /// navigated or reloaded here.
    /// Delayed watcher refresh: mounting the leaving account's web
    /// view in the background layer during the navigation transition
    /// reparents it out of the sliding-out page (blank page, size
    /// jump). Wait for the transition to finish first.
    private func scheduleWatchedRefresh() {
        watchRefreshTask?.cancel()
        watchRefreshTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            refreshWatchedAccounts()
        }
    }

    private func refreshWatchedAccounts() {
        let on = store.accounts.filter { $0.autoApprove }
        guard !on.isEmpty else {
            watchedWebViews = [:]
            return
        }
        let start = on.count > 4 ? (watchRotation * 4) % on.count : 0
        var batch: [MuseAccount] = []
        for i in 0..<min(4, on.count) {
            batch.append(on[(start + i) % on.count])
        }
        var mounted: [UUID: WKWebView] = [:]
        for account in batch where account.id != currentAccountID {
            mounted[account.id] = WebViewManager.shared.webView(for: account)
        }
        watchedWebViews = mounted
    }

    /// Keep-awake for auto-approve: iOS suspends background apps, so
    /// the honest mobile mode is "app in front, screen stays on".
    /// The idle timer is restored the moment the toggle goes off or
    /// the app leaves the foreground.
    private func applyKeepAwake() {
        UIApplication.shared.isIdleTimerDisabled = keepAwake && scenePhase == .active
    }

    @ViewBuilder
    private func accountDestination(id: UUID) -> some View {
        if let account = store.account(id: id),
           currentAccountID == id,
           let webView = currentWebView,
           WebViewManager.shared.existingWebView(for: id) === webView {
            // The id pins the screen to this account: switching accounts
            // rebuilds the SwiftUI wrapper so it shows the other account's
            // web view, while WebViewManager keeps owning the WKWebView
            // itself — the page is never recreated or reloaded.
            AccountScreenView(account: account, webView: webView)
                .id(id)
        } else if store.account(id: id) != nil {
            // Path arrived before the web view was prepared; prepare it now.
            ProgressView(tr("Opening account…"))
                .onAppear { applySelection(.account(id)) }
        } else {
            // The account was deleted while its screen was on the stack.
            VStack(spacing: 16) {
                Image(systemName: "person.crop.circle.badge.xmark")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(tr("This account no longer exists."))
                    .foregroundStyle(.secondary)
                Button(tr("Back to dashboard")) {
                    store.selectDashboard()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding()
        }
    }

    // MARK: - Switching

    private func applySelection(_ selection: SidebarSelection?) {
        guard case let .account(id) = selection,
              let account = store.account(id: id) else {
            // Dashboard: save the leaving account's cookies. The web view
            // reference is kept (the manager retains it anyway) so the pop
            // animation still shows the page instead of a spinner, and
            // reopening the same account is instant.
            if let previous = currentAccountID {
                WebViewManager.shared.saveCookies(for: previous, into: store)
            }
            currentAccountID = nil
            return
        }
        if let previous = currentAccountID, previous != id {
            WebViewManager.shared.saveCookies(for: previous, into: store)
        }
        // Also recreate when the manager discarded this account's
        // view under us (proxy change, group-chat memory cleanup):
        // currentWebView would otherwise point at a torn-down
        // about:blank page and reopening would show it forever.
        if currentAccountID != id || currentWebView == nil
            || WebViewManager.shared.existingWebView(for: id) !== currentWebView {
            currentAccountID = id
            currentWebView = WebViewManager.shared.webView(for: account)
        }
        store.recordOpened(id: id)
    }
}

// MARK: - Account screen

/// The real desktop muse.ai, full screen. The only chrome is the thin
/// navigation bar: native back to the dashboard on the left, a tappable
/// account pill (avatar, name, quota left) in the middle that opens the
/// switcher, reload and a small menu on the right. Nothing is drawn over
/// the page itself.
struct AccountScreenView: View {
    let account: MuseAccount
    let webView: WKWebView

    @EnvironmentObject private var store: AccountStore
    @ObservedObject private var quota = QuotaService.shared
    @State private var showSwitcher = false
    @State private var showAutoApproveConfirmation = false

    private var autoApproveOn: Bool {
        store.account(id: account.id)?.autoApprove ?? false
    }

    private var autoApproveFull: Bool {
        store.account(id: account.id)?.autoApproveFull ?? false
    }

    var body: some View {
        MuseWebView(webView: webView)
            // WKWebView already insets its scroll view for the keyboard
            // and scrolls the focused field into view. If SwiftUI also
            // shrinks the web view's frame for the keyboard safe area,
            // the desktop page relayouts at the smaller height AND gets
            // scrolled — the double adjustment made the page jump and
            // stutter every time the composer was tapped.
            // Container bottom too: stopping at the home-indicator safe
            // area left a pure-black strip below the page's dark tab
            // bar. The web view now fills to the physical bottom edge
            // and the page background runs under the home indicator.
            .ignoresSafeArea([.container, .keyboard], edges: .bottom)
            .background(Color(uiColor: MuseWebView.pageBackground))
            .navigationTitle(account.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        store.selectDashboard()
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "chevron.backward")
                                .font(.body.weight(.semibold))
                            Text("Muse Switcher")
                        }
                    }
                }
                ToolbarItem(placement: .principal) {
                    switcherPill
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button {
                        webView.reload()
                    } label: {
                        Label(tr("Reload"), systemImage: "arrow.clockwise")
                    }
                    Menu {
                        Button {
                            showSwitcher = true
                        } label: {
                            Label(tr("Switch account"), systemImage: "person.2")
                        }
                        Button {
                            QuotaService.shared.refresh(accountID: account.id, webView: webView, force: true)
                        } label: {
                            Label(tr("Refresh quota"), systemImage: "gauge")
                        }
                        Button {
                            webView.reload()
                        } label: {
                            Label(tr("Reload page"), systemImage: "arrow.clockwise")
                        }
                        if autoApproveOn {
                            Button {
                                store.setAutoApprove(id: account.id, enabled: false)
                            } label: {
                                Label(L("Auto-approve \(autoApproveFull ? "Full" : "Filtered") — turn off", "", "自动批准（\(autoApproveFull ? "全部" : "过滤")）— 关闭"), systemImage: "checkmark.shield.fill")
                            }
                            Button {
                                showAutoApproveConfirmation = true
                            } label: {
                                Label(tr("Change auto-approve mode…"), systemImage: "checkmark.shield")
                            }
                        } else {
                            Button {
                                showAutoApproveConfirmation = true
                            } label: {
                                Label(tr("Turn on auto-approve…"), systemImage: "checkmark.shield")
                            }
                        }
                        Divider()
                        Button {
                            store.selectDashboard()
                        } label: {
                            Label(tr("Dashboard"), systemImage: "square.grid.2x2")
                        }
                    } label: {
                        Label(tr("More actions"), systemImage: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $showSwitcher) {
                // Apply the pick immediately: the root screen is
                // driven by store.selection, so switching swaps this
                // whole screen (and its sheet) for the other account
                // in one re-render — nothing waits on dismissal.
                AccountSwitcherView(currentAccountID: account.id) { selection in
                    switch selection {
                    case .dashboard:
                        store.selectDashboard()
                    case .account(let id):
                        if id != account.id {
                            store.selectAccount(id: id)
                        }
                    }
                }
            }
            .confirmationDialog(L("Auto-approve for \(account.name)?", "", "为 \(account.name) 开启自动批准？"), isPresented: $showAutoApproveConfirmation, titleVisibility: .visible) {
                Button(tr("Filtered — danger cards stay manual")) {
                    store.setAutoApprove(id: account.id, enabled: true, full: false)
                }
                Button(tr("Full — allow everything"), role: .destructive) {
                    store.setAutoApprove(id: account.id, enabled: true, full: true)
                }
                Button(tr("Cancel"), role: .cancel) {}
            } message: {
                Text(tr("Filtered: one-time tool “Allow” buttons for this account are clicked automatically, including publish/post/upload/schedule content. Payment/purchase, sending email or messages to people, cards whose main purpose is deleting, password/credential/security changes, “Always allow”, and anything ambiguous stay manual.\n\nFull: EVERY standard one-time “Allow”/“Approve” card is clicked automatically, whatever the task — including payment, deleting and password cards. Only “Always allow” (permanent permission) is never clicked. Full is dangerous: only choose it for an account where that is really what you want. Detection is text-based and cannot be perfect in either mode."))
            }
            .task {
                // Collect auto-approve clicks into the audit log while this
                // account is on screen.
                while !Task.isCancelled {
                    WebViewManager.shared.drainAutoApproveLog(accountID: account.id)
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
    }

    private var switcherPill: some View {
        Button {
            showSwitcher = true
        } label: {
            HStack(spacing: 8) {
                AccountAvatar(account: account, size: 28, showsStatus: false)
                VStack(alignment: .leading, spacing: 0) {
                    Text(account.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let quotaText = quotaPillText {
                        Text(quotaText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(quotaPillColor)
                            .lineLimit(1)
                    }
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 4)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color(uiColor: .secondarySystemFill)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("Switch account, currently \(account.name)", "", "切换账号，当前账号为 \(account.name)"))
        .accessibilityHint(quotaPillText ?? tr("Quota not checked yet"))
    }

    private var quotaPillText: String? {
        guard let snapshot = quota.snapshots[account.id] else { return nil }
        if let remaining = snapshot.displayPlanRemainingPercent {
            return L("\(remaining)% left", "", "剩余 \(remaining)%")
        }
        return snapshot.planValue.isEmpty ? nil : trQuota(snapshot.planValue)
    }

    private var quotaPillColor: Color {
        if let snapshot = quota.snapshots[account.id],
           let remaining = snapshot.displayPlanRemainingPercent {
            return AppTheme.quotaColor(remainingPercent: remaining)
        }
        return .secondary
    }
}

// MARK: - Login popup

/// The in-app login popup (Meta / Google / Apple sign-in): the auth page
/// in the account's own cookie store, full screen. The title shows the
/// page's host so the user can see they are on the real
/// accounts.google.com / Meta page, and Close is always visible — the
/// popup is only ever on screen while WebViewManager.popupWebView is
/// non-nil, and every close path (Close button, window.close from the
/// page, the muse.ai redirect after a finished login) clears that same
/// state.
struct PopupWebView: View {
    let popup: WKWebView

    @ObservedObject private var webViewManager = WebViewManager.shared

    var body: some View {
        NavigationStack {
            MuseWebView(webView: popup)
                .ignoresSafeArea([.container, .keyboard], edges: .bottom)
                .background(Color(uiColor: MuseWebView.pageBackground))
                .navigationTitle(webViewManager.popupHost ?? tr("Sign in"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(tr("Close")) {
                            WebViewManager.shared.dismissPopup(popup)
                        }
                    }
                }
        }
    }
}

// MARK: - Account switcher sheet

/// Fast switching without leaving the account screen: every account with
/// its mini quota bar, the current one checked, and the dashboard one row
/// away. Quota shown here is whatever was last checked — opening this sheet
/// never spins up web views for accounts that are not already live.
struct AccountSwitcherView: View {
    let currentAccountID: UUID
    /// Reports the picked destination; the presenter applies it
    /// immediately (root screen follows store.selection).
    var onSelect: (SidebarSelection) -> Void = { _ in }

    @EnvironmentObject private var store: AccountStore
    @ObservedObject private var quota = QuotaService.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        onSelect(.dashboard)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "square.grid.2x2.fill")
                                .font(.title3)
                                .foregroundStyle(Color.indigo)
                                .frame(width: 40, height: 40)
                                .background(Circle().fill(Color.indigo.opacity(0.12)))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tr("Dashboard"))
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(tr("All accounts and quota"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                Section(tr("Accounts")) {
                    ForEach(store.accounts) { account in
                        accountRow(account)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(tr("Switch account"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tr("Cancel")) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func accountRow(_ account: MuseAccount) -> some View {
        let isCurrent = account.id == currentAccountID
        return Button {
            if !isCurrent {
                onSelect(.account(account.id))
            }
            dismiss()
        } label: {
            HStack(spacing: 12) {
                AccountAvatar(account: account, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(account.email ?? (account.isLoggedIn ? tr("Logged in") : tr("Not logged in")))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let proxy = account.proxy {
                        Label(proxy.badgeText, systemImage: "network")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(proxy.enabled ? Color.indigo : Color.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if quota.refreshing.contains(account.id) {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    QuotaMiniReadout(snapshot: quota.snapshots[account.id])
                }
                if isCurrent {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityLabel(tr("Current account"))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
