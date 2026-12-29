import SwiftUI
import UIKit

/// Group Chats, desktop parity: persistent groups of Muse accounts with a
/// workflow mode (parallel / review flow / A2A handoff), shared context,
/// per-member roles and group skills. This file owns the cover, the group
/// list, the group editor and the knowledge & skills screen; the thread
/// itself is `GroupChatThreadView`, the data is `GroupChatStore`, and all
/// sending is `GroupChatEngine`.
///
/// The load-bearing layout detail is the ZStack, and its order: the web
/// view host sits OUTSIDE the NavigationStack, behind it. While a round
/// runs, the current wave's WKWebViews stay mounted at full size behind
/// this cover's opaque UI — the desktop trick (unhidden behind the UI),
/// and it matters more on iOS, where a web view outside the hierarchy, or
/// squeezed to 0x0, or hidden, can have its timers, rendering and
/// geometry throttled or suspended. Putting the host inside the root
/// screen would break exactly when it counts: pushing the thread takes
/// the root screen out of the window, and the pages would go with it.
/// Outside the stack, the pages stay mounted on every screen of the
/// cover — list, thread, and under any sheet.
///
/// Consequences, enforced here rather than discovered by the user:
/// - Close is disabled while a round runs; leaving would unmount the
///   pages mid-answer. Cancel lives in the thread instead.
/// - One round at a time, across all groups. Other groups stay readable
///   while one runs, and the list says plainly that sending there waits.
/// - A running group cannot be edited, deleted or given a new topic from
///   here. The engine is appending to its messages; saving a snapshot
///   taken before the round would clobber them. (Saves also re-read the
///   group fresh and touch only their own fields, belt and braces.)
/// - "Continue in account" waits until the round is over, for the same
///   unmounting reason.
enum GroupChatsSection: String, CaseIterable, Identifiable {
    case teams
    case groups
    var id: String { rawValue }
}

private struct TeamRef: Identifiable {
    let id: UUID
}

struct GroupChatsView: View {
    @EnvironmentObject private var store: AccountStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var engine = GroupChatEngine()
    @StateObject private var groupStore = GroupChatStore()

    @State private var path: [UUID] = []
    @State private var editorRequest: GroupEditorRequest?
    @State private var knowledgeRequest: GroupKnowledgeRequest?
    @State private var pendingDeletion: GroupChatGroup?
    @State private var pendingNewTopic: GroupChatGroup?
    @State private var section: GroupChatsSection
    @State private var showNewTeam = false
    @State private var manageTeam: TeamRef?
    @State private var pendingTeamDeletion: GroupChatGroup?

    init(initialSection: GroupChatsSection = .groups) {
        _section = State(initialValue: initialSection)
    }

    var body: some View {
        ZStack {
            GroupWebViewHost(webViews: engine.mountedWebViews)
            NavigationStack(path: $path) {
                groupList
                    .navigationDestination(for: UUID.self) { groupID in
                        if let group = groupStore.group(id: groupID), group.isTeam {
                            TeamRoomView(
                                groupID: groupID,
                                engine: engine,
                                groupStore: groupStore,
                                onContinue: continueInAccount,
                                onDeleted: { path.removeAll { $0 == groupID } }
                            )
                        } else if groupStore.group(id: groupID) != nil {
                            GroupChatThreadView(
                                groupID: groupID,
                                engine: engine,
                                groupStore: groupStore,
                                onContinue: continueInAccount
                            )
                        } else {
                            // Deleted out from under the push — say so
                            // instead of showing an empty thread.
                            ContentUnavailableView(tr("This group is gone"),
                                systemImage: "person.2.slash",
                                description: Text(tr("It was deleted, so there is no thread to show."))
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(uiColor: .systemGroupedBackground))
                        }
                    }
            }
            // Opaque, always: the pages behind this cover must never show
            // through, including mid-push or on a screen that forgot its
            // own background.
            .background(Color(uiColor: .systemGroupedBackground))
        }
        .interactiveDismissDisabled(engine.isRunning)
        .sheet(item: $editorRequest) { request in
            GroupEditorView(
                existing: request.group,
                groupStore: groupStore,
                engine: engine,
                onCreated: { groupID in
                    // Let the sheet finish leaving before pushing, or the
                    // push and the dismissal fight and the push loses.
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        if path.isEmpty, groupStore.group(id: groupID) != nil {
                            path = [groupID]
                        }
                    }
                }
            )
        }
        .sheet(item: $knowledgeRequest) { request in
            GroupKnowledgeView(group: request.group, groupStore: groupStore, engine: engine)
        }
        .sheet(isPresented: $showNewTeam) {
            TeamSettingsView(
                existingID: nil, engine: engine, groupStore: groupStore,
                onSaved: { groupID in
                    showNewTeam = false
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        if path.isEmpty, groupStore.group(id: groupID) != nil {
                            path = [groupID]
                        }
                    }
                })
        }
        .sheet(item: $manageTeam) { ref in
            TeamSettingsView(
                existingID: ref.id, engine: engine, groupStore: groupStore,
                onSaved: { _ in manageTeam = nil })
        }
        .confirmationDialog(tr("Delete this group?"),
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeletion
        ) { group in
            Button(L("Delete “\(group.name)”", "", "删除“\(group.name)”"), role: .destructive) {
                groupStore.deleteGroup(id: group.id)
                path.removeAll { $0 == group.id }
                pendingDeletion = nil
            }
            Button(tr("Cancel"), role: .cancel) { pendingDeletion = nil }
        } message: { group in
            Text(L("The group and its whole message history (\(group.messages.count) \(group.messages.count == 1 ? "message" : "messages")), shared context and skills are removed from this iPhone. The accounts themselves, and the chats inside muse.ai, are untouched. This cannot be undone.", "", "该群组及其全部消息记录（\(group.messages.count) 条）、共享上下文和 Skill 将从这台 iPhone 上移除。账号本身以及 muse.ai 内的聊天不受影响。此操作无法撤销。"))
        }
        .confirmationDialog(tr("Delete this team?"),
            isPresented: Binding(
                get: { pendingTeamDeletion != nil },
                set: { if !$0 { pendingTeamDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingTeamDeletion
        ) { group in
            Button(L("Delete \u{201c}\(group.name)\u{201d}", "", "删除\u{201c}\(group.name)\u{201d}"), role: .destructive) {
                groupStore.deleteGroup(id: group.id)
                path.removeAll { $0 == group.id }
                pendingTeamDeletion = nil
            }
            Button(tr("Cancel"), role: .cancel) { pendingTeamDeletion = nil }
        } message: { group in
            Text(L("The team, its room history (\(group.messages.count) \(group.messages.count == 1 ? "message" : "messages")), profiles, tasks and attachments are removed from this iPhone. The accounts themselves, and the chats inside muse.ai, are untouched. This cannot be undone.", "", "该团队及其房间记录（\(group.messages.count) 条消息）、资料、任务和附件将从这台 iPhone 上移除。账号本身以及 muse.ai 内的聊天不受影响。此操作无法撤销。"))
        }
        .confirmationDialog(tr("Start a new topic?"),
            isPresented: Binding(
                get: { pendingNewTopic != nil },
                set: { if !$0 { pendingNewTopic = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingNewTopic
        ) { group in
            Button(tr("Keep shared context")) {
                startNewTopic(groupID: group.id, keepContext: true)
                pendingNewTopic = nil
            }
            Button(tr("Clear shared context too"), role: .destructive) {
                startNewTopic(groupID: group.id, keepContext: false)
                pendingNewTopic = nil
            }
            Button(tr("Cancel"), role: .cancel) { pendingNewTopic = nil }
        } message: { group in
            Text(L("“\(group.name)” starts over: its messages here are cleared and every member is re-briefed on the next send. Members, roles and skills stay. Nothing is deleted inside the accounts' own muse.ai chats.", "", "“\(group.name)”将重新开始：这里的消息会被清空，每位成员在下次发送时都会重新收到说明。成员、角色和 Skill 保留。账号自己的 muse.ai 聊天中不会删除任何内容。"))
        }
    }

    // MARK: - Group list

    private var teams: [GroupChatGroup] {
        groupStore.groups
            .filter(\.isTeam)
            .sorted { lastActivity(of: $0) > lastActivity(of: $1) }
    }

    private var activeGroups: [GroupChatGroup] {
        groupStore.groups
            .filter { !$0.isArchive && !$0.isTeam }
            .sorted { lastActivity(of: $0) > lastActivity(of: $1) }
    }

    private var archivedGroups: [GroupChatGroup] {
        groupStore.groups
            .filter { $0.isArchive && !$0.isTeam }
            .sorted { lastActivity(of: $0) > lastActivity(of: $1) }
    }

    private func lastActivity(of group: GroupChatGroup) -> Date {
        group.messages.map(\.date).max() ?? group.createdAt
    }

    private var groupList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Picker(tr("Section"), selection: $section) {
                    Text(tr("Team Chat")).tag(GroupChatsSection.teams)
                    Text(tr("Group Chats")).tag(GroupChatsSection.groups)
                }
                .pickerStyle(.segmented)
                .frame(minHeight: 44)
                if engine.isRunning {
                    runningBanner
                }
                if section == .teams {
                    teamListContent
                } else if activeGroups.isEmpty && archivedGroups.isEmpty {
                    emptyState
                } else {
                    ForEach(activeGroups, id: \.id) { group in
                        groupCard(group)
                    }
                    if !archivedGroups.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(tr("Archive"))
                                .font(.headline)
                            Text(tr("Kept from the old one-prompt group chats. Read-only — open one to reread it, or delete it from its menu."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 8)
                        ForEach(archivedGroups, id: \.id) { group in
                            groupCard(group)
                        }
                    }
                    honestNotes
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(section == .teams ? tr("Team Chat") : tr("Group Chats"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color(uiColor: .systemGroupedBackground), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(tr("Close")) { dismiss() }
                    .disabled(engine.isRunning)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    if section == .teams {
                        showNewTeam = true
                    } else {
                        editorRequest = GroupEditorRequest(group: nil)
                    }
                } label: {
                    Label(section == .teams ? tr("New team") : tr("New group"),
                          systemImage: "plus")
                }
                .frame(minHeight: 44)
                .disabled(store.accounts.isEmpty)
            }
        }
    }

    @ViewBuilder
    private var teamListContent: some View {
        if teams.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(tr("One room, one team"))
                        .font(.title2.weight(.bold))
                    Text(tr("A team shares one Room. Members read each other's messages, mention and react to each other, and coordinate around a task board. The orchestrator you pick receives messages without an @mention and can delegate."))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if store.accounts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(tr("Add an account first"), systemImage: "person.3")
                            .font(.body.weight(.semibold))
                        Text(tr("A team is made of your Muse accounts, and there are none on this iPhone yet. Add one or two on the dashboard, then come back."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .appCard()
                } else {
                    Button {
                        showNewTeam = true
                    } label: {
                        Label(tr("Create your first team"), systemImage: "person.3.badge.plus")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                }
                honestNotes
            }
        } else {
            ForEach(teams, id: \.id) { team in
                teamCard(team)
            }
            honestNotes
        }
    }

    private func teamCard(_ team: GroupChatGroup) -> some View {
        let isRunningThis = engine.isRunning && engine.runningGroupID == team.id
        let live = teamMembers(team, store: store)
        let openTasks = team.tasks.filter {
            $0.status != "done" && $0.status != "cancelled"
        }.count
        let orchestratorName = teamMemberName(team, team.orchestratorID, store: store)
        return Button {
            if path.last != team.id { path.append(team.id) }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(team.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    badge(tr("Room"), color: .accentColor)
                    Spacer(minLength: 28)
                }
                HStack(spacing: 10) {
                    HStack(spacing: -10) {
                        ForEach(Array(live.prefix(5).enumerated()), id: \.element.id) { index, member in
                            TeamAvatarView(
                                group: team, accountID: member.id,
                                name: member.name, size: 34, groupStore: groupStore)
                                .overlay(Circle().stroke(
                                    Color(uiColor: .secondarySystemGroupedBackground),
                                    lineWidth: 2))
                                .zIndex(Double(live.count - index))
                        }
                        if live.isEmpty {
                            Circle()
                                .fill(Color.primary.opacity(0.08))
                                .frame(width: 34, height: 34)
                                .overlay(Image(systemName: "person.3")
                                    .font(.caption)
                                    .foregroundStyle(.secondary))
                        }
                    }
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(live.map(\.name).joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(L("\(openTasks) open \(openTasks == 1 ? "task" : "tasks") · \(team.messages.count) \(team.messages.count == 1 ? "message" : "messages")\(orchestratorName.isEmpty ? "" : " · @\(orchestratorName)")", "", "\(openTasks) 个待处理任务 · \(team.messages.count) 条消息\(orchestratorName.isEmpty ? "" : " · @\(orchestratorName)")"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if isRunningThis {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(tr("Running"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                if engine.isRunning, !isRunningThis {
                    Text(tr("Readable now; sending waits for the running round."))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .appCard()
        .overlay(alignment: .topTrailing) {
            teamMenu(team, isRunningThis: isRunningThis)
                .padding(6)
        }
        .accessibilityLabel(
            L("\(team.name), team room, \(live.count) members, \(openTasks) open tasks, \(team.messages.count) messages\(isRunningThis ? ", running" : "")", "", "\(team.name)，团队房间，\(live.count) 名成员，\(openTasks) 个待处理任务，\(team.messages.count) 条消息\(isRunningThis ? "，运行中" : "")"))
    }

    private func teamMenu(_ team: GroupChatGroup, isRunningThis: Bool) -> some View {
        Menu {
            Button {
                manageTeam = TeamRef(id: team.id)
            } label: {
                Label(tr("Manage team"), systemImage: "person.3.badge.gearshape")
            }
            .disabled(isRunningThis)
            Divider()
            Button(role: .destructive) {
                pendingTeamDeletion = team
            } label: {
                Label(tr("Delete team…"), systemImage: "trash")
            }
            .disabled(isRunningThis)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(L("Options for \(team.name)", "", "\(team.name) 的选项"))
    }

    /// One round at a time is an engine rule; the list states it up front
    /// so a refused send in another group is never a surprise.
    private var runningBanner: some View {
        let runningName = engine.runningGroupID.flatMap { groupStore.group(id: $0)?.name }
        return HStack(spacing: 10) {
            ProgressView()
            Text(runningName.map { L("“\($0)” is running — keep this screen open. You can read any group meanwhile, but sending waits until this round finishes, and Close is paused so the pages stay alive.", "", "“\($0)”正在运行 — 请保持此屏幕打开。你可以同时阅读任何群组，但发送需等这一轮结束，且“关闭”已暂停，以保持页面存活。") }
                 ?? tr("A round is running — keep this screen open. You can read any group meanwhile, but sending waits until it finishes."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .appCard()
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(tr("Several accounts, one room"))
                    .font(.title2.weight(.bold))
                Text(tr("A group keeps its members, its history and what they share: background context, a role for each member, and skills. Ask everyone at once, let one draft and the others review, or let members hand off to each other — the same collaboration modes as the Mac app."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if store.accounts.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Label(tr("Add an account first"), systemImage: "person.2")
                        .font(.body.weight(.semibold))
                    Text(tr("A group is made of your Muse accounts, and there are none on this iPhone yet. Add one or two on the dashboard, then come back."))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .appCard()
            } else {
                Button {
                    editorRequest = GroupEditorRequest(group: nil)
                } label: {
                    Label(tr("Create your first group"), systemImage: "person.2.badge.plus")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                honestNotes
            }
        }
    }

    /// The fine print, before the first send rather than after a surprise.
    private var honestNotes: some View {
        VStack(alignment: .leading, spacing: 8) {
            noteRow("bubble.left.and.bubble.right",
                    tr("Prompts go into each account's chat that is already open, like the Mac app — a group does not start new muse.ai chats. An account sitting on Spaces or settings is taken to muse.ai home first."))
            noteRow("pencil.slash",
                    tr("An account with an unsent draft in its chat box is skipped, never overwritten."))
            noteRow("iphone",
                    tr("No member limit, but accounts run in waves so the phone is never holding every desktop page at once — big groups simply take longer. Keep this screen open while a round runs; iOS can still reclaim a page under memory pressure, and that member will say so instead of hanging."))
            noteRow("gauge",
                    tr("Every account spends its own quota, and review chains and handoffs spend it more than once."))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .appCard()
    }

    private func noteRow(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 18)
                .padding(.top, 2)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Group card

    private func groupCard(_ group: GroupChatGroup) -> some View {
        let isRunningThis = engine.isRunning && engine.runningGroupID == group.id
        let liveMembers = group.members.compactMap { store.account(id: $0.accountID) }
        let missingCount = group.members.count - liveMembers.count
        let enabledSkills = group.skills.filter(\.enabled).count

        return Button {
            if path.last != group.id { path.append(group.id) }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(group.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if group.isArchive {
                        badge(tr("Archive · read-only"), color: .secondary)
                    } else {
                        badge(group.workflowMode.label, color: .accentColor)
                    }
                    Spacer(minLength: 28) // room for the menu button
                }
                HStack(spacing: 10) {
                    avatarStack(liveMembers)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(memberLine(live: liveMembers.count, missing: missingCount, archive: group.isArchive))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(L("\(group.messages.count) \(group.messages.count == 1 ? "message" : "messages")\(enabledSkills > 0 ? " · \(enabledSkills) \(enabledSkills == 1 ? "skill" : "skills") on" : "") · \(group.messages.isEmpty ? "created" : "active") \(AppTheme.relativeText(for: lastActivity(of: group)))", "", "\(group.messages.count) 条消息\(enabledSkills > 0 ? " · \(enabledSkills) 个 Skill 已启用" : "") · \(group.messages.isEmpty ? "创建于" : "活跃于") \(AppTheme.relativeText(for: lastActivity(of: group)))"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if isRunningThis {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(tr("Running"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                if engine.isRunning, !isRunningThis, !group.isArchive {
                    Text(tr("Readable now; sending waits for the running round."))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .appCard()
        .overlay(alignment: .topTrailing) {
            groupMenu(group, isRunningThis: isRunningThis)
                .padding(6)
        }
        .accessibilityLabel(L("\(group.name), \(group.isArchive ? "archived, read-only" : group.workflowMode.label), \(liveMembers.count) members, \(group.messages.count) messages\(isRunningThis ? ", running" : "")", "", "\(group.name)，\(group.isArchive ? "已归档，只读" : group.workflowMode.label)，\(liveMembers.count) 名成员，\(group.messages.count) 条消息\(isRunningThis ? "，运行中" : "")"))
    }

    private func memberLine(live: Int, missing: Int, archive: Bool) -> String {
        var line = L("\(live) \(live == 1 ? "member" : "members")", "", "\(live) 名成员")
        if missing > 0 {
            line += archive
                ? L(" · \(missing) no longer in the app", "", " · \(missing) 名已不在应用中")
                : L(" · \(missing) removed — edit to tidy up", "", " · \(missing) 名已被移除 — 编辑以清理")
        }
        if live == 0, !archive {
            line = tr("No members left — edit to add accounts")
        }
        return line
    }

    @ViewBuilder
    private func avatarStack(_ accounts: [MuseAccount]) -> some View {
        if accounts.isEmpty {
            Circle()
                .fill(Color.primary.opacity(0.08))
                .frame(width: 34, height: 34)
                .overlay(
                    Image(systemName: "person.2")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                )
        } else {
            HStack(spacing: -10) {
                ForEach(Array(accounts.prefix(5).enumerated()), id: \.element.id) { index, account in
                    AccountAvatar(account: account, size: 34, showsStatus: false)
                        .overlay(Circle().stroke(Color(uiColor: .secondarySystemGroupedBackground), lineWidth: 2))
                        .zIndex(Double(accounts.count - index))
                }
                if accounts.count > 5 {
                    Circle()
                        .fill(Color.primary.opacity(0.10))
                        .frame(width: 34, height: 34)
                        .overlay(
                            Text("+\(accounts.count - 5)")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                        )
                        .overlay(Circle().stroke(Color(uiColor: .secondarySystemGroupedBackground), lineWidth: 2))
                }
            }
            .accessibilityHidden(true)
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.13)))
    }

    private func groupMenu(_ group: GroupChatGroup, isRunningThis: Bool) -> some View {
        Menu {
            if group.isArchive {
                Button(role: .destructive) {
                    pendingDeletion = group
                } label: {
                    Label(tr("Delete group…"), systemImage: "trash")
                }
            } else {
                Button {
                    editorRequest = GroupEditorRequest(group: groupStore.group(id: group.id) ?? group)
                } label: {
                    Label(tr("Edit group"), systemImage: "person.2.badge.gearshape")
                }
                .disabled(isRunningThis)
                Button {
                    knowledgeRequest = GroupKnowledgeRequest(group: groupStore.group(id: group.id) ?? group)
                } label: {
                    Label(tr("Knowledge & skills"), systemImage: "book")
                }
                .disabled(isRunningThis)
                Button {
                    pendingNewTopic = group
                } label: {
                    Label(tr("New topic…"), systemImage: "sparkles")
                }
                .disabled(isRunningThis || group.messages.isEmpty)
                Divider()
                Button(role: .destructive) {
                    pendingDeletion = group
                } label: {
                    Label(tr("Delete group…"), systemImage: "trash")
                }
                .disabled(isRunningThis)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(L("Options for \(group.name)", "", "\(group.name) 的选项"))
    }

    /// Desktop's two-choice new topic: messages always go, the shared
    /// context only if asked. Either way every member must be re-briefed
    /// on the next send, which is what invalidating the knowledge means.
    private func startNewTopic(groupID: UUID, keepContext: Bool) {
        guard var fresh = groupStore.group(id: groupID) else { return }
        fresh.messages = []
        if !keepContext { fresh.sharedContext = "" }
        groupStore.updateGroup(fresh)
        engine.invalidateKnowledge(groupID: groupID)
    }

    /// Close the cover, then select the account. The delay is the point:
    /// selecting immediately would make ContentView push the account
    /// screen and grab a WKWebView that is still attached inside this
    /// cover's hierarchy mid-dismissal — UIKit would reparent it, but the
    /// dismissal animation and the navigation push would fight over the
    /// same view. Half a second lets the cover finish leaving first. The
    /// store is captured directly (it outlives this view), and the account
    /// is re-checked because it could have been deleted in the meantime.
    private func continueInAccount(_ accountID: UUID) {
        guard !engine.isRunning, store.account(id: accountID) != nil else { return }
        let store = self.store
        dismiss()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard store.account(id: accountID) != nil else { return }
            store.selectAccount(id: accountID)
        }
    }
}

// MARK: - Sheet requests

/// Snapshots taken at tap time, in a button action. The sheets seed their
/// editing state from the snapshot and re-read the store when saving, so
/// they never need the store inside `init` and never save stale messages.
private struct GroupEditorRequest: Identifiable {
    let id = UUID()
    let group: GroupChatGroup? // nil = create
}

private struct GroupKnowledgeRequest: Identifiable {
    let id = UUID()
    let group: GroupChatGroup
}

// MARK: - Group editor

/// Create or edit: name, members (no upper limit — the engine runs them
/// in waves), speaking order, and the collaboration mode. Order is shown
/// and editable because review flow is defined by it: first drafts, last
/// finalises.
private struct GroupEditorView: View {
    let existing: GroupChatGroup?
    @ObservedObject var groupStore: GroupChatStore
    @ObservedObject var engine: GroupChatEngine
    let onCreated: (UUID) -> Void

    @EnvironmentObject private var store: AccountStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var quota = QuotaService.shared

    @State private var name: String
    @State private var selectedOrder: [UUID]
    @State private var mode: GroupWorkflowMode
    @State private var hops: Int
    @State private var missingMemberCount = 0
    @State private var knowledgeRequest: GroupKnowledgeRequest?
    @State private var showDeleteConfirmation = false

    init(existing: GroupChatGroup?,
         groupStore: GroupChatStore,
         engine: GroupChatEngine,
         onCreated: @escaping (UUID) -> Void) {
        self.existing = existing
        self.groupStore = groupStore
        self.engine = engine
        self.onCreated = onCreated
        _name = State(initialValue: existing?.name ?? "")
        _selectedOrder = State(initialValue: existing?.members.map(\.accountID) ?? [])
        _mode = State(initialValue: existing?.workflowMode ?? .parallel)
        _hops = State(initialValue: min(max(existing?.maxRelayHops ?? 2, 1), 3))
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && !selectedOrder.isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    nameSection
                    membersSection
                    if selectedOrder.count > 1 {
                        orderSection
                    }
                    modeSection
                    if let existing {
                        knowledgeSection(existing)
                        deleteSection(existing)
                    }
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(existing == nil ? tr("New group") : tr("Edit group"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tr("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? tr("Create") : tr("Save")) { save() }
                        .disabled(!canSave)
                }
            }
            .onAppear {
                // Members whose accounts were deleted from the app are
                // dropped here, once, and said out loud below — saving
                // only ever writes accounts that still exist.
                let live = selectedOrder.filter { store.account(id: $0) != nil }
                missingMemberCount = selectedOrder.count - live.count
                selectedOrder = live
            }
        }
        .sheet(item: $knowledgeRequest) { request in
            GroupKnowledgeView(group: request.group, groupStore: groupStore, engine: engine)
        }
        .confirmationDialog(tr("Delete this group?"), isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
            if let existing {
                Button(L("Delete “\(existing.name)”", "", "删除“\(existing.name)”"), role: .destructive) {
                    groupStore.deleteGroup(id: existing.id)
                    dismiss()
                }
            }
            Button(tr("Cancel"), role: .cancel) {}
        } message: {
            Text(tr("The group and its whole message history, shared context and skills are removed from this iPhone. The accounts themselves are untouched. This cannot be undone."))
        }
    }

    private var nameSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(tr("Name")).font(.headline)
                Spacer()
                Text("\(name.count)/32")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            TextField(tr("e.g. Code review board"), text: $name)
                .font(.body)
                .padding(14)
                .appCard()
                .onChange(of: name) { _, newValue in
                    if newValue.count > 32 { name = String(newValue.prefix(32)) }
                }
        }
    }

    private var membersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(tr("Members")).font(.headline)
                Spacer()
                Text(selectedOrder.isEmpty ? tr("Pick at least one") : L("\(selectedOrder.count) picked", "", "已选 \(selectedOrder.count) 名"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                ForEach(Array(store.accounts.enumerated()), id: \.element.id) { index, account in
                    memberRow(account)
                    if index < store.accounts.count - 1 {
                        Divider().padding(.leading, 64)
                    }
                }
            }
            .appCard()
            if missingMemberCount > 0 {
                Label(L("\(missingMemberCount) former \(missingMemberCount == 1 ? "member was" : "members were") deleted from the app and will be dropped when you save. Their old messages stay in the thread under their name.", "", "\(missingMemberCount) 名前成员的账号已从应用中删除，保存时将被移除。他们以前的消息仍会保留在对话中，并显示其名称。"),
                      systemImage: "person.crop.circle.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Text(tr("No upper limit — but every member is a full desktop muse.ai, run in waves, so a big group takes a while and every account spends its own quota. Two to five is the sweet spot on a phone."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func memberRow(_ account: MuseAccount) -> some View {
        let position = selectedOrder.firstIndex(of: account.id)
        return Button {
            if let position {
                selectedOrder.remove(at: position)
            } else {
                selectedOrder.append(account.id)
            }
        } label: {
            HStack(spacing: 12) {
                AccountAvatar(account: account, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(account.email ?? (account.isLoggedIn ? tr("Logged in") : tr("Not logged in yet — it will be skipped until it is")))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                QuotaMiniReadout(snapshot: quota.snapshots[account.id])
                if let position {
                    Text("\(position + 1)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.accentColor))
                } else {
                    Image(systemName: "circle")
                        .font(.title3)
                        .foregroundStyle(Color(uiColor: .systemGray3))
                        .frame(width: 24, height: 24)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("\(account.name), \(position.map { "member number \($0 + 1)" } ?? "not a member")", "", "\(account.name)，\(position.map { "第 \($0 + 1) 名成员" } ?? "非成员")"))
    }

    private var orderSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("Speaking order")).font(.headline)
            VStack(spacing: 0) {
                ForEach(Array(selectedOrder.enumerated()), id: \.element) { index, accountID in
                    if let account = store.account(id: accountID) {
                        HStack(spacing: 12) {
                            Text("\(index + 1)")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 20)
                            AccountAvatar(account: account, size: 30, showsStatus: false)
                            Text(account.name)
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                            if mode == .review {
                                Text(index == 0 ? tr("drafts") : (index == selectedOrder.count - 1 ? tr("finalises") : tr("reviews")))
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.13)))
                            }
                            Spacer(minLength: 8)
                            Button {
                                selectedOrder.swapAt(index, index - 1)
                            } label: {
                                Image(systemName: "chevron.up").frame(width: 32, height: 32)
                            }
                            .disabled(index == 0)
                            .accessibilityLabel(L("Move \(account.name) earlier", "", "将 \(account.name) 前移"))
                            Button {
                                selectedOrder.swapAt(index, index + 1)
                            } label: {
                                Image(systemName: "chevron.down").frame(width: 32, height: 32)
                            }
                            .disabled(index == selectedOrder.count - 1)
                            .accessibilityLabel(L("Move \(account.name) later", "", "将 \(account.name) 后移"))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        if index < selectedOrder.count - 1 {
                            Divider().padding(.leading, 46)
                        }
                    }
                }
            }
            .appCard()
            Text(mode == .review
                 ? tr("Review flow is defined by this order: the first member drafts, the middle members cross-review, the last one finalises.")
                 : tr("Answers are shown in this order, and it is the order waves start in."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("Collaboration mode")).font(.headline)
            VStack(spacing: 0) {
                ForEach(Array(GroupWorkflowMode.allCases.filter { $0 != .room }.enumerated()), id: \.element) { index, candidate in
                    Button {
                        mode = candidate
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: modeIcon(candidate))
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(candidate.label)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(modeExplanation(candidate))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: mode == candidate ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(mode == candidate ? Color.accentColor : Color(uiColor: .systemGray3))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(candidate.label). \(modeExplanation(candidate))")
                    .accessibilityAddTraits(mode == candidate ? [.isSelected] : [])
                    if index < GroupWorkflowMode.allCases.count - 2 {
                        Divider().padding(.leading, 50)
                    }
                }
            }
            .appCard()

            if mode == .a2aRelay {
                VStack(alignment: .leading, spacing: 8) {
                    Text(tr("Handoff limit"))
                        .font(.subheadline.weight(.semibold))
                    Picker(tr("Handoff limit"), selection: $hops) {
                        ForEach(1...3, id: \.self) { value in
                            Text(value == 1 ? tr("1 hop") : L("\(value) hops", "", "\(value) 次交接")).tag(value)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(tr("How many times a reply may hand off to another member before the round stops on its own. Each hop is another full answer, on that account's quota."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .appCard()
            }
            if mode == .review, selectedOrder.count < 2 {
                Label(tr("Pick at least two members for a real draft-and-review chain."),
                      systemImage: "person.2")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if mode == .a2aRelay, selectedOrder.count < 2 {
                Label(tr("A handoff needs someone to hand off to — pick at least two members."),
                      systemImage: "person.2")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func modeIcon(_ mode: GroupWorkflowMode) -> String {
        switch mode {
        case .parallel: return "rectangle.split.3x1"
        case .review: return "checklist"
        case .a2aRelay: return "arrow.triangle.branch"
        case .room: return "person.3"
        }
    }

    private func modeExplanation(_ mode: GroupWorkflowMode) -> String {
        switch mode {
        case .parallel:
            return tr("All target members answer at the same time — best for comparing takes.")
        case .review:
            return tr("First member drafts → middle members cross-review → last member finalises.")
        case .a2aRelay:
            return tr("Members can @mention another member in a reply to hand off automatically.")
        case .room:
            return tr("Team room with an orchestrator. Create it from Team chat.")
        }
    }

    private func knowledgeSection(_ existing: GroupChatGroup) -> some View {
        Button {
            knowledgeRequest = GroupKnowledgeRequest(group: groupStore.group(id: existing.id) ?? existing)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "book")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("Knowledge & skills"))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(tr("Shared context, a role per member, group skills. Uses the saved members — save member changes first if you just made some."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .appCard()
    }

    private func deleteSection(_ existing: GroupChatGroup) -> some View {
        Button(role: .destructive) {
            showDeleteConfirmation = true
        } label: {
            Label(tr("Delete group"), systemImage: "trash")
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
        .buttonStyle(.bordered)
        .disabled(engine.isRunning && engine.runningGroupID == existing.id)
    }

    private func save() {
        // Re-check at tap time: an account deleted while this sheet was
        // open must not be written back in.
        let liveOrder = selectedOrder.filter { store.account(id: $0) != nil }
        guard !liveOrder.isEmpty, !trimmedName.isEmpty else { return }

        if let existing {
            guard var fresh = groupStore.group(id: existing.id) else {
                dismiss() // deleted meanwhile; nothing honest to save into
                return
            }
            let previousIDs = fresh.members.map(\.accountID)
            let previousMembers = fresh.members
            fresh.name = trimmedName
            // Roles ride along by account; a member who leaves takes
            // theirs with them, a new one starts without.
            fresh.members = liveOrder.map { accountID in
                GroupChatMember(
                    accountID: accountID,
                    role: previousMembers.first { $0.accountID == accountID }?.role
                )
            }
            fresh.workflowMode = mode
            fresh.maxRelayHops = hops
            groupStore.updateGroup(fresh)
            if previousIDs != liveOrder {
                // A new member has never seen the shared context, and the
                // roster every member was briefed with is now wrong.
                engine.invalidateKnowledge(groupID: fresh.id)
            }
            dismiss()
        } else {
            var created = groupStore.createGroup(name: trimmedName, memberIDs: liveOrder)
            created.workflowMode = mode
            created.maxRelayHops = hops
            groupStore.updateGroup(created)
            dismiss()
            onCreated(created.id)
        }
    }
}

// MARK: - Knowledge & skills

/// What the group shares: background context synced to every member, a
/// free-text role per member, and group skills. The Mac app imports
/// skills from a global library; iOS has no such library, so skills are
/// written (or pasted) per group here — the closest honest equivalent,
/// and the screen says so.
private struct GroupKnowledgeView: View {
    let group: GroupChatGroup
    @ObservedObject var groupStore: GroupChatStore
    @ObservedObject var engine: GroupChatEngine

    @EnvironmentObject private var store: AccountStore
    @Environment(\.dismiss) private var dismiss

    @State private var context: String
    @State private var roles: [UUID: String]
    @State private var skills: [GroupSharedSkill]
    @State private var skillRequest: GroupSkillRequest?

    private static let contextLimit = 8000

    init(group: GroupChatGroup, groupStore: GroupChatStore, engine: GroupChatEngine) {
        self.group = group
        self.groupStore = groupStore
        self.engine = engine
        _context = State(initialValue: group.sharedContext)
        _roles = State(initialValue: Dictionary(
            group.members.compactMap { member in member.role.map { (member.accountID, $0) } },
            uniquingKeysWith: { first, _ in first }
        ))
        _skills = State(initialValue: group.skills)
    }

    private var liveMembers: [MuseAccount] {
        group.members.compactMap { store.account(id: $0.accountID) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(tr("Folded into the next prompt each member receives after you save — once per account, inside its own open chat, so that first reply carries a little extra quota."))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    contextSection
                    rolesSection
                    skillsSection
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(tr("Knowledge & skills"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tr("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("Save")) { save() }
                        .disabled(context.count > Self.contextLimit)
                }
            }
        }
        .sheet(item: $skillRequest) { request in
            GroupSkillEditorView(existing: request.skill) { saved in
                if let index = skills.firstIndex(where: { $0.id == saved.id }) {
                    skills[index] = saved
                } else {
                    skills.append(saved)
                }
            }
        }
    }

    private var contextSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(tr("Shared context")).font(.headline)
                Spacer()
                Text("\(context.count)/\(Self.contextLimit)")
                    .font(.caption)
                    .foregroundStyle(context.count > Self.contextLimit ? Color.red : Color.secondary)
                    .monospacedDigit()
            }
            ZStack(alignment: .topLeading) {
                if context.isEmpty {
                    Text(tr("Project background, goals, constraints, or conclusions from past discussions…"))
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 16)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $context)
                    .font(.body)
                    .frame(minHeight: 150)
                    .padding(8)
                    .scrollContentBackground(.hidden)
            }
            .appCard()
            Text(context.count > Self.contextLimit
                 ? L("Over the \(Self.contextLimit)-character limit the Mac app uses — trim it to save. Nothing is cut off behind your back.", "", "已超过 Mac 应用使用的 \(Self.contextLimit) 字符上限 — 精简后才能保存。不会在你不知情时截断任何内容。")
                 : L("Background every member should know, up to \(Self.contextLimit) characters. It is sent into each account's open chat, so keep secrets you would not type there out of it.", "", "每位成员都应知道的背景，最多 \(Self.contextLimit) 个字符。它会发送到每个账号已打开的聊天中，因此不要放入你不会在那里输入的秘密。"))
                .font(.caption)
                .foregroundStyle(context.count > Self.contextLimit ? Color.red : Color.secondary)
        }
    }

    @ViewBuilder
    private var rolesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("Member roles")).font(.headline)
            if liveMembers.isEmpty {
                Text(tr("No members left in the app — edit the group to add accounts before giving anyone a role."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(liveMembers.enumerated()), id: \.element.id) { index, account in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 10) {
                                AccountAvatar(account: account, size: 30, showsStatus: false)
                                Text(account.name)
                                    .font(.body.weight(.semibold))
                                    .lineLimit(1)
                            }
                            TextField(tr("e.g. Senior architect / Security auditor / Product manager"),
                                text: Binding(
                                    get: { roles[account.id] ?? "" },
                                    set: { roles[account.id] = $0 }
                                )
                            )
                            .font(.subheadline)
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(uiColor: .tertiarySystemGroupedBackground)))
                        }
                        .padding(14)
                        if index < liveMembers.count - 1 {
                            Divider().padding(.leading, 14)
                        }
                    }
                }
                .appCard()
                Text(tr("Free text, told to that member and listed for the others — “you are the security auditor” genuinely changes the answers. Leave blank for no role."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var skillsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(tr("Group skills")).font(.headline)
                Spacer()
                Text(L("\(skills.filter(\.enabled).count) on", "", "\(skills.filter(\.enabled).count) 个已启用"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Text(tr("The Mac app imports these from a global skill library; this app has no library, so a skill here is written or pasted per group. Enabled skills are briefed to every member with the shared context."))
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(skills, id: \.id) { skill in
                skillCard(skill)
            }
            Button {
                skillRequest = GroupSkillRequest(skill: nil)
            } label: {
                Label(tr("Add a skill"), systemImage: "plus")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
        }
    }

    private func skillCard(_ skill: GroupSharedSkill) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(skill.name)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    if !skill.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(skill.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { skills.first { $0.id == skill.id }?.enabled ?? false },
                    set: { value in
                        if let index = skills.firstIndex(where: { $0.id == skill.id }) {
                            skills[index].enabled = value
                        }
                    }
                ))
                .labelsHidden()
                .accessibilityLabel(L("\(skill.name) enabled", "", "\(skill.name) 已启用"))
            }
            Text(skill.content)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 10) {
                Button {
                    skillRequest = GroupSkillRequest(skill: skills.first { $0.id == skill.id } ?? skill)
                } label: {
                    Label(tr("Edit"), systemImage: "pencil")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button(role: .destructive) {
                    skills.removeAll { $0.id == skill.id }
                } label: {
                    Label(tr("Remove"), systemImage: "trash")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
                if !skill.enabled {
                    Text(tr("Off — kept here, not briefed"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .appCard()
        .opacity(skill.enabled ? 1 : 0.75)
    }

    private func save() {
        guard var fresh = groupStore.group(id: group.id) else {
            dismiss() // deleted meanwhile
            return
        }
        fresh.sharedContext = context
        fresh.skills = skills
        // Roles land on the group's current members only; an account
        // removed since this sheet opened does not come back with a role.
        fresh.members = fresh.members.map { member in
            var member = member
            if store.account(id: member.accountID) != nil {
                let role = (roles[member.accountID] ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                member.role = role.isEmpty ? nil : role
            }
            return member
        }
        groupStore.updateGroup(fresh)
        // The briefing every member holds is now stale; the next send
        // re-syncs it before asking anything.
        engine.invalidateKnowledge(groupID: fresh.id)
        dismiss()
    }
}

private struct GroupSkillRequest: Identifiable {
    let id = UUID()
    let skill: GroupSharedSkill? // nil = new
}

/// One skill: a name, a one-line description, and the instructions
/// themselves. Pasting a SKILL.md body from the Mac app works fine.
private struct GroupSkillEditorView: View {
    let existing: GroupSharedSkill?
    let onSave: (GroupSharedSkill) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var skillDescription: String
    @State private var content: String
    @State private var enabled: Bool

    init(existing: GroupSharedSkill?, onSave: @escaping (GroupSharedSkill) -> Void) {
        self.existing = existing
        self.onSave = onSave
        _name = State(initialValue: existing?.name ?? "")
        _skillDescription = State(initialValue: existing?.description ?? "")
        _content = State(initialValue: existing?.content ?? "")
        _enabled = State(initialValue: existing?.enabled ?? true)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(tr("Skill name")).font(.headline)
                        TextField(tr("e.g. Code security review"), text: $name)
                            .font(.body)
                            .padding(14)
                            .appCard()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text(tr("Description")).font(.headline)
                        TextField(tr("One line: when should members use this?"), text: $skillDescription, axis: .vertical)
                            .font(.body)
                            .lineLimit(1...3)
                            .padding(14)
                            .appCard()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(tr("Instructions")).font(.headline)
                            Spacer()
                            Text(L("\(content.count) characters", "", "\(content.count) 个字符"))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .monospacedDigit()
                        }
                        ZStack(alignment: .topLeading) {
                            if content.isEmpty {
                                Text(tr("The skill itself — rules, checklists, house style. Pasting a SKILL.md body from the Mac app works."))
                                    .font(.body)
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 16)
                                    .allowsHitTesting(false)
                            }
                            TextEditor(text: $content)
                                .font(.body)
                                .frame(minHeight: 200)
                                .padding(8)
                                .scrollContentBackground(.hidden)
                        }
                        .appCard()
                    }
                    Toggle(isOn: $enabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tr("Enabled"))
                                .font(.body.weight(.semibold))
                            Text(tr("Off keeps the skill in the group without briefing it to anyone."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(14)
                    .appCard()
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(existing == nil ? tr("New skill") : tr("Edit skill"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tr("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("Save")) {
                        onSave(GroupSharedSkill(
                            id: existing?.id ?? UUID(),
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            description: skillDescription.trimmingCharacters(in: .whitespacesAndNewlines),
                            content: content,
                            enabled: enabled
                        ))
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }
}
