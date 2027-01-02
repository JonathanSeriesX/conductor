import SwiftUI

struct ProjectChoice: Hashable {
    let project: Project
    let accountID: UUID
}

extension Priority {
    /// One of the values a create or edit screen offers for the priority.
    init?(allowed value: JSONValue) {
        guard let o = value.object, let id = o["id"]?.string, let name = o["name"]?.string else { return nil }
        self.init(id: id, name: name, iconUrl: o["iconUrl"]?.string.flatMap(URL.init))
    }
}

/// What a New Issue window opens with: the list's project, or an issue's project and key for a subtask or a clone.
struct CreateRequest: Hashable, Codable {
    /// Every New Issue is a window of its own; Go > Drafts brings a closed one back under the same id.
    var id = UUID()
    var accountID: UUID?
    var projectKey: String?
    var parentKey: String?
    /// The parent's hierarchy level: 1 for an epic, whose children are standard issues; nil for subtasks.
    var parentLevel: Int?
    var cloneKey: String?
}

@MainActor @Observable
final class CreateIssueModel {
    var choice: ProjectChoice? {
        didSet {
            guard let id = choice?.accountID else { return }
            if let owner, owner != id { (assignee, parentKey, clonedPriority, mentions) = (nil, "", nil, [:]) }
            owner = id
            awaited = nil
        }
    }
    /// The project a saved draft is in while its account does not have it yet, as at a launch before the account has
    /// signed in. What is typed meanwhile is saved there, until another project is picked (CON-542).
    @ObservationIgnored private(set) var awaited: (accountID: UUID, projectKey: String?)?
    /// The account whose people and issues `assignee`, `mentions` and `parentKey` name, also while no project is
    /// picked: another one's site knows none of them.
    @ObservationIgnored private var owner: UUID?
    var state: AccountState?
    var project: Project? { choice?.project }
    var types: [IssueType] = []
    var type: IssueType?
    var fields: [CreateField] = []
    var summary = ""
    var text = ""
    var mentions: [String: String] = [:]
    var assignee: JiraUser?
    var priority: Priority?
    /// The cloned issue's, until the create screen is there to say whether it takes it (`setFields`).
    @ObservationIgnored var clonedPriority: Priority?
    var labels: [String] = []
    var parentKey = ""
    /// The issue cloned last, on the web, when its description held what the editor can't keep.
    var lossyClone: URL?
    var cloned: ClonedText?
    /// The text whose issue would lack something of the cloned one, once the window has said so.
    var lossyText: String?
    var warnsOfClone: Bool {
        lossyClone != nil && (cloned?.isWhole != true || cloned?.accountID != state?.id || lossyText != nil)
    }
    /// See `CreateRequest.parentLevel`; nil when the window was not opened under a parent.
    let parentLevel: Int?
    var error: String?
    var isWorking = false
    var isLoadingMeta = false
    /// Bumped by every lookup, so only the newest answer lands: two projects can share a type, two accounts a key.
    /// `metaGeneration` also owns the fields and the spinner; a project change bumps both.
    private var typesGeneration = 0
    private var metaGeneration = 0

    /// The form as the window's first frame shows it, so the window lays itself out once rather than again when its
    /// task fills it a frame later (CON-244): the draft's project (a window reopened, or restored after a relaunch),
    /// else the request's, else the one used last time, else a starred one, else the first; then the draft itself.
    init(request: CreateRequest, session: Session) {
        parentLevel = request.parentKey.map { _ in request.parentLevel ?? 0 }
        let saved = Drafts.shared.creates.first { $0.id == request.id }
        let last = UserDefaults.conductor.string(forKey: "lastCreateProject")
        if let saved, let id = saved.accountID, let st = session.state(id),
            let p = st.projects.first(where: { $0.key == saved.projectKey })
        {
            choice = ProjectChoice(project: p, accountID: st.id)
        } else if let id = saved?.accountID {
            // The saved project is unavailable. Never open its contents under a different account.
            choice = nil
            awaited = (id, saved?.projectKey)
        } else if let id = request.accountID, let st = session.state(id),
            let p = st.projects.first(where: { $0.key == request.projectKey })
        {
            choice = ProjectChoice(project: p, accountID: st.id)
        } else if let last, let st = session.states.first(where: { last.hasPrefix("\($0.id)|") }),
            let p = st.projects.first(where: { "\(st.id)|\($0.key)" == last })
        {
            choice = ProjectChoice(project: p, accountID: st.id)
        } else if let st = session.states.first(where: { !$0.starredProjects.isEmpty }),
            let p = st.starredProjects.first
        {
            choice = ProjectChoice(project: p, accountID: st.id)
        } else if let st = session.states.first, let p = st.projects.first {
            choice = ProjectChoice(project: p, accountID: st.id)
        }
        state = choice.flatMap { session.state($0.accountID) }
        parentKey = request.parentKey ?? ""
        if let saved {
            // The type is kept by `loadTypes` as long as the project still offers it.
            type = saved.type
            summary = saved.summary
            text = saved.text
            mentions = saved.mentions
            assignee = saved.assignee
            priority = saved.priority
            labels = saved.labels
            parentKey = saved.parentKey
            lossyClone = saved.lossyClone
            cloned = saved.cloned
        }
        owner = saved?.accountID ?? choice?.accountID
    }

    /// The project waited for, once its account has it.
    func arrived(in session: Session) -> ProjectChoice? {
        guard let awaited, let st = session.state(awaited.accountID),
            let p = st.projects.first(where: { $0.key == awaited.projectKey })
        else { return nil }
        return ProjectChoice(project: p, accountID: st.id)
    }

    /// Fields this window knows how to fill.
    private static let handled: Set<String> = [
        "project", "issuetype", "summary", "description", "assignee", "priority", "labels", "parent", "reporter",
    ]

    var priorities: [Priority] {
        fields.first { $0.fieldId == "priority" }?.allowedValues?.compactMap(Priority.init(allowed:)) ?? []
    }
    /// Before the create screen is known the usual fields are assumed, so the window opens at its full height
    /// rather than growing as they arrive.
    func has(_ id: String) -> Bool { fields.isEmpty || fields.contains { $0.fieldId == id } }
    var parentRequired: Bool { type?.isSubtask == true || fields.first { $0.fieldId == "parent" }?.required == true }
    /// Required fields on this site that the window cannot fill; creation would be rejected.
    var unsupportedRequired: [String] {
        fields.filter { $0.required && !Self.handled.contains($0.fieldId) }.map(\.name)
    }
    /// Jira's limit, checked here so a long summary never goes out to come back as an error. Jira counts a Java
    /// string's length, in UTF-16 units: an emoji is two of them, a flag four.
    var summaryTooLong: Bool { summary.utf16.count > 255 }

    var canSubmit: Bool {
        project != nil && type != nil && !summary.trimmingCharacters(in: .whitespaces).isEmpty && !summaryTooLong
            && unsupportedRequired.isEmpty
            && (!parentRequired || !parentKey.trimmingCharacters(in: .whitespaces).isEmpty)
            && !isWorking && !isLoadingMeta
    }

    /// The types the pop-up offers: under a parent, the ones a level below it (standard issues in an epic, subtasks
    /// in a task), as Jira takes no other there; every type in a window with no parent.
    var offeredTypes: [IssueType] { Self.types(types, under: parentLevel) }

    /// Server's types may lack a level and carry only the subtask flag. Nothing goes under a subtask, so a window
    /// restored from a draft opened under one offers nothing; elsewhere, when nothing fits, every type is offered,
    /// so the pop-up is never empty and Jira's own answer says why.
    static func types(_ all: [IssueType], under parentLevel: Int?) -> [IssueType] {
        guard let parentLevel else { return all }
        if parentLevel < 0 { return [] }
        let fit = all.filter { ($0.hierarchyLevel ?? ($0.isSubtask ? -1 : 0)) == parentLevel - 1 }
        return fit.isEmpty ? all : fit
    }

    /// The project's issue types, from the account's cache at once and from the network behind it, once a session:
    /// every later window opens on the same answer.
    func loadTypes(_ st: AccountState) async {
        guard let p = project else { return }
        typesGeneration += 1
        metaGeneration += 1  // the fields of the project left behind are not wanted either
        let (tgen, gen) = (typesGeneration, metaGeneration)
        let (c, key) = (st.client, p.key)
        let (now, fresh) = await st.memoOnce("createmeta-\(key)") { try await c.createIssueTypes(project: key) }
        guard tgen == typesGeneration else { return }  // another project or account was picked during the disk read
        if gen == metaGeneration { isLoadingMeta = now == nil }
        if let now { await setTypes(now, st) }
        let list = await fresh.value
        if list == nil, now == nil, tgen == typesGeneration, !types.isEmpty {
            (types, type, fields) = ([], nil, [])  // those of the project picked before
        }
        if let list {
            if tgen == typesGeneration { await setTypes(list, st) }
        } else if tgen == typesGeneration, !Connectivity.shared.offlineHosts.contains(st.host) {
            // Jira answers 404 for a project deleted since the sidebar listed it. The catalog says whether it is
            // gone, and takes it out of the sidebar and this window's pop-up.
            await st.refreshCatalog()
            if tgen == typesGeneration {
                if !st.projects.contains(where: { $0.key == key }) {
                    (types, type, fields, choice) = ([], nil, [], nil)
                    error = String(localized: "Can't find \(p.name) in Jira")
                } else if types.isEmpty {
                    error = String(localized: "Couldn't load \(p.name)")
                }
            }
        }
        if gen == metaGeneration { isLoadingMeta = false }  // else a fields lookup since owns the spinner
    }

    private func setTypes(_ list: [IssueType], _ st: AccountState) async {
        if types != list { types = list }
        let before = type?.id
        // The pop-up shows only what it offers: a type outside it (a draft's, a parent's other level) would show blank.
        if !offeredTypes.contains(where: { $0.id == type?.id }) {
            // A child sits one level under its parent: a subtask under a standard issue, a task under an epic.
            let candidates = parentLevel == nil ? types.filter { !$0.isSubtask } : offeredTypes
            // Task is the everyday default; Epic is rarely what someone means by ⌘N.
            type =
                candidates.first { $0.name.caseInsensitiveCompare("Task") == .orderedSame }
                ?? candidates.first { $0.name.caseInsensitiveCompare("Epic") != .orderedSame } ?? candidates.first
        }
        // A changed type loads its fields through the window's onChange; an unchanged one is asked for here.
        if type?.id == before { await loadFields(st) }
    }

    /// The fields of the chosen type, cached the same way.
    func loadFields(_ st: AccountState) async {
        metaGeneration += 1
        let gen = metaGeneration
        guard let p = project, let t = type else {
            isLoadingMeta = false
            return
        }
        let (c, key, typeID) = (st.client, p.key, t.id)
        let (now, fresh) = await st.memoOnce("createmeta-\(key)-\(typeID)") {
            try await c.createFields(project: key, issueType: typeID)
        }
        guard gen == metaGeneration else { return }  // another type, project or account was picked during the disk read
        if let now { setFields(now) } else { isLoadingMeta = true }
        let list = await fresh.value
        guard gen == metaGeneration else { return }
        if let list {
            setFields(list)
        } else {
            if now == nil { fields = [] }  // those of the type picked before
            if fields.isEmpty, !Connectivity.shared.offlineHosts.contains(st.host) {
                // `has` assumes the usual fields while none are known, which would hide that these failed to load.
                error = String(localized: "Couldn't load the fields for \(t.name).")
            }
        }
        isLoadingMeta = false
    }

    private func setFields(_ list: [CreateField]) {
        if fields != list { fields = list }
        if let p = clonedPriority { (priority, clonedPriority) = (priorities.first { $0.id == p.id }, nil) }
        if let pr = priority, !priorities.contains(pr) { priority = nil }
    }

    /// The description typed, in the cloned one where that is from the same account.
    private var document: (ADFNode, lost: Bool) {
        guard let cloned, cloned.accountID == state?.id else {
            return (.document(markdown: text, mentions: mentions), false)
        }
        return cloned.document.editing(markdown: text, mentions: mentions)
    }

    /// Holds the first Create back where the edits cost the cloned description something: the window says so.
    func holdsBack() -> Bool {
        guard lossyClone != nil, lossyText != text, document.lost else { return false }
        lossyText = text
        return true
    }

    func payload() throws -> [String: JSONValue] {
        var f: [String: JSONValue] = [
            "project": .object(["key": .string(project!.key)]),
            "issuetype": .object(["id": .string(type!.id)]),
            "summary": .string(summary.trimmingCharacters(in: .whitespacesAndNewlines)),
        ]
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, has("description") {
            f["description"] = try JSONValue(document.0.asSent)
        }
        if let a = assignee, has("assignee") {
            f["assignee"] = .object([state?.account.isServer == true ? "name" : "accountId": .string(a.accountId)])
        }
        if let p = priority, has("priority") { f["priority"] = .object(["id": .string(p.id)]) }
        if !labels.isEmpty, has("labels") { f["labels"] = .array(labels.map(JSONValue.string)) }
        let parent = parentKey.trimmingCharacters(in: .whitespaces).uppercased()
        if !parent.isEmpty, let c = state?.client {
            f.merge(c.parentFields(parent, subtask: type?.isSubtask == true)) { $1 }
        }
        return f
    }
}

struct CreateIssueView: View {
    let request: CreateRequest
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var m: CreateIssueModel
    @State private var showAssign = false
    @State private var showParent = false
    @State private var labelDraft = ""
    /// Every label on the site, for suggestions under the field.
    @State private var allLabels: [String] = []
    /// Server's labels starting with the draft, which `allLabels` may lack there.
    @State private var fetchedLabels: [String] = []
    @FocusState private var summaryFocused: Bool
    @State private var showClone = false
    @State private var cloneRequest = 0
    private var parentKey: String? { request.parentKey }
    private var title: LocalizedStringKey {
        guard let parentKey else { return "New Issue" }
        return (m.parentLevel ?? 0) >= 1 ? "New Child Issue of \(parentKey)" : "New Subtask of \(parentKey)"
    }

    /// `session` fills the form before the first frame; the environment's is not there yet.
    init(request: CreateRequest, session: Session) {
        self.request = request
        _m = State(initialValue: CreateIssueModel(request: request, session: session))
    }

    private var hasDraft: Bool { hasText(m.summary) || hasText(m.text) }
    /// The form as the drafts store keeps it; written on every change, read back when the window opens.
    private var draft: CreateDraft {
        CreateDraft(
            request: request, accountID: m.choice?.accountID ?? m.awaited?.accountID,
            projectKey: m.project?.key ?? m.awaited?.projectKey, type: m.type,
            summary: m.summary, text: m.text, mentions: m.mentions, assignee: m.assignee, priority: m.priority,
            labels: m.labels, parentKey: m.parentKey, lossyClone: m.lossyClone, cloned: m.cloned)
    }
    private var labelMatches: [String] {
        labelDraft.isEmpty
            ? [] : Labels.matches(labelDraft, in: allLabels + fetchedLabels, excluding: m.labels)
    }
    /// One line in the footer: the summary limit before the request, else what Jira answered. It takes no
    /// room of its own, so the window keeps its height.
    private var footerError: String? {
        m.summaryTooLong
            ? String(localized: "A summary can be 255 characters at most; this one is \(m.summary.utf16.count).")
            : m.error
    }

    /// `spoken`: the value is one control, which VoiceOver then reads with the field's name ("Assignee, Unassigned").
    private func formField<Value: View>(
        _ name: LocalizedStringKey, spoken: Bool = false, @ViewBuilder _ value: () -> Value
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.caption.weight(.medium)).foregroundStyle(.secondary).accessibilityHidden(spoken)
            if spoken {
                value().accessibilityLabel { value in
                    Text(name)
                    value
                }
            } else {
                value()
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                ProjectPopUp(
                    choice: $m.choice,
                    sections: session.states.map { .init(title: $0.title, accountID: $0.id, projects: $0.projects) }
                )
                .disabled(parentKey != nil)

                if let state = m.state, session.accounts.count > 1 {
                    SiteBadge(name: state.title, color: state.color)
                }
                Picker("Type", selection: $m.type) {
                    if m.type == nil { Text("Type").tag(IssueType?.none) }
                    ForEach(m.offeredTypes) { t in
                        Label {
                            Text(t.name)
                        } icon: {
                            RemoteImage(url: t.iconUrl).frame(width: 14, height: 14)
                        }.tag(Optional(t))
                    }
                }
                .labelsHidden()
                if m.isLoadingMeta { ProgressView().controlSize(.small) }
                Spacer()
                // Start from an issue of yours: its type, summary, description, assignee, priority, labels and parent.
                Button("Clone from an issue…", systemImage: "doc.on.doc") { showClone = true }
                    .buttonStyle(.link)
                    .fixedSize()
                    .disabled(m.project == nil)
                    .popover(isPresented: $showClone, arrowEdge: .bottom) {
                        ParentPicker(
                            current: nil,
                            jql:
                                "project = \"\(m.project?.key ?? "")\" AND reporter = currentUser() ORDER BY created DESC",
                            title: "Clone", verb: "Clone"
                        ) { picked in
                            showClone = false
                            if let picked { clone(picked) }
                        }
                    }
            }

            namedField("Summary", text: $m.summary, axis: .vertical)
                .font(.title3)
                .textFieldStyle(.plain)
                .focused($summaryFocused)
                .lineLimit(1...3)
                // The text's height, never what the window has left: from 1...3 lines the field takes any height
                // from one line up, the window does not grow for a field that can still shrink, and a wrapped summary
                // got 1.5 lines. The field editor draws past its frame but the unfocused cell draws only lines that
                // fit whole, so line 2 vanished on leaving the field, in any script (CON-257). Rigid, as the
                // description's editor is, the field grows the window instead.
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                // The padding is part of the field: a click anywhere in the box focuses it.
                .background {
                    RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.4))
                        .onTapGesture { summaryFocused = true }
                }
                // The same ring the description gets, so the focus is always visible.
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.accentColor.opacity(summaryFocused ? 0.5 : 0), lineWidth: 3)
                        .padding(-1.5)
                )
                .animation(.easeOut(duration: 0.1), value: summaryFocused)

            if m.has("description") {
                Composer(
                    text: $m.text, mentions: $m.mentions, placeholder: "Description", minHeight: 120,
                    keep: { Drafts.shared.keep(request.id, text: $0) }
                )
                if m.warnsOfClone, let web = m.lossyClone,
                    !m.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    let key = web.lastPathComponent
                    LossyNote(
                        text:
                            "The description of \(key) has images, panels or other content the editor can't keep; the new issue gets the text shown here.",
                        url: web, link: "Open \(key) on the web…")
                }
            }

            HStack(alignment: .top, spacing: 18) {
                if m.has("assignee") {
                    formField("Assignee", spoken: true) {
                        Button {
                            showAssign = true
                        } label: {
                            HStack(spacing: 6) {
                                Avatar(user: m.assignee, size: 18).accessibilityHidden(true)
                                Text(m.assignee?.displayName ?? String(localized: "Unassigned")).foregroundStyle(
                                    m.assignee == nil ? .secondary : .primary)
                            }
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: $showAssign, arrowEdge: .bottom) {
                            PeoplePicker(scope: .project(m.project?.key ?? ""), current: m.assignee) {
                                m.assignee = $0
                                showAssign = false
                            }
                        }
                    }
                    // Room for a name, so the columns after it stay put when "Unassigned" becomes one.
                    .frame(minWidth: 180, alignment: .leading)
                }
                // Assumed with the other usual fields, Default alone until the screen's priorities arrive: the row
                // stands at its full height from the first frame instead of growing when they land (CON-244).
                if m.has("priority") {
                    formField("Priority") {
                        Picker("Priority", selection: $m.priority) {
                            Text("Default").tag(Optional<Priority>.none)
                            // A draft's priority, tagged until the list holding it arrives (`setFields` drops it then).
                            if let p = m.priority, !m.priorities.contains(p) { Text(p.name).tag(Optional(p)) }
                            ForEach(m.priorities, id: \.id) { p in Text(p.name).tag(Optional(p)) }
                        }
                        .labelsHidden().frame(maxWidth: 160, alignment: .leading)
                    }
                }
                if m.has("parent") || m.parentRequired {
                    formField(m.parentRequired ? "Parent (required)" : "Parent / Epic", spoken: true) {
                        Button {
                            showParent = true
                        } label: {
                            Text(m.parentKey.isEmpty ? String(localized: "None") : m.parentKey)
                                .foregroundStyle(m.parentKey.isEmpty ? .secondary : .primary)
                        }
                        .buttonStyle(.plain)
                        .disabled(parentKey != nil)
                        .popover(isPresented: $showParent, arrowEdge: .bottom) {
                            ParentPicker(current: m.parentKey.isEmpty ? nil : m.parentKey, jql: parentJQL) { new in
                                showParent = false
                                m.parentKey = new ?? ""
                            }
                        }
                    }
                }
            }

            if m.has("labels") {
                formField("Labels") {
                    Wrap {
                        ForEach(m.labels, id: \.self) { l in Chip(text: l) { m.labels.removeAll { $0 == l } } }
                        namedField("Add label", text: $labelDraft)
                            .textFieldStyle(.plain).font(.caption).frame(width: 110)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.quaternary.opacity(0.3), in: .capsule)
                            .onSubmit { addLabel() }
                            // ⌫ in the empty field takes the last chip back, as in Mail's address field.
                            .onKeyPress("\u{7F}") {  // the key sends U+007F; `.delete` is U+0008
                                guard labelDraft.isEmpty, !m.labels.isEmpty else { return .ignored }
                                m.labels.removeLast()
                                return .handled
                            }
                            .task(id: labelDraft) {
                                if let found = await Labels.fetch(labelDraft, on: m.state?.client) {
                                    fetchedLabels = found
                                }
                            }
                    }
                    ForEach(labelMatches, id: \.self) { l in
                        Button {
                            m.labels.append(l)
                            labelDraft = ""
                        } label: {
                            Text(l).font(.callout).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                        }
                        .buttonStyle(.plain).padding(.horizontal, 6).padding(.vertical, 2)
                    }
                }
            }

            if !m.unsupportedRequired.isEmpty {
                Label(
                    "This type also requires \(m.unsupportedRequired.formatted(.list(type: .and))), which Conductor can't fill yet. Create it in the browser.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.callout).foregroundStyle(.orange)
            }

            HStack {
                // Closing the window keeps the draft (Go > Drafts), as Mail keeps an unsent message; the trash button
                // discards it.
                Button("Delete Draft", systemImage: "trash", role: .destructive) {
                    Drafts.shared.removeCreate(request.id)
                    dismiss()
                }
                .labelStyle(.iconOnly).glassButton().help("Delete this draft").disabled(!hasDraft)
                if let e = footerError {
                    Text(e).font(.callout).foregroundStyle(.red).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button(action: create) {
                    if m.isWorking {
                        ProgressView().controlSize(.small).frame(width: 60)
                    } else {
                        Text("Create").frame(width: 60)
                    }
                }
                .accessibilityLabel("Create")  // while busy it shows only the spinner
                .glassButton(prominent: true)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!m.canSubmit)
            }
        }
        .disabled(m.isWorking)
        .environment(\.jira, m.state)
        .padding(22)
        .frame(width: 640)
        .background(Backdrop())
        .background(NoCloseFade())
        // Off the other New Issue windows and clear of the Dock, also once a clone has grown it (CON-306).
        .background(ScreenFit())
        .writingToolsBehavior(.disabled)  // macOS 27 pins a Siri button beside every text view otherwise
        .zoomTitle(Text(title))
        .task(id: [session.isRestoring, session.isSignedIn]) {
            if !session.isRestoring, !session.isSignedIn { dismiss() }
        }
        .onChange(of: session.accounts.map(\.id)) { old, new in
            let awaited = m.awaited.map { old.contains($0.accountID) && !new.contains($0.accountID) } ?? false
            if awaited || m.state?.account.cacheAccess.isRemoved == true { dismiss() }
        }
        .onChange(of: m.arrived(in: session)) { _, choice in if let choice { m.choice = choice } }
        .background(
            WindowEventMonitor(mask: .keyDown) { e in
                // Escape only leaves the field it is in, never the window: a key that also dismisses popovers
                // must not close a form. ⌘W and the close button close it, and the draft stays.
                if e.keyCode == 53, e.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
                    e.window?.firstResponder is NSTextView
                {
                    e.window?.makeFirstResponder(nil)
                    return nil
                }
                return e
            }
        )
        .focusSoon($summaryFocused)
        .onReceive(Drafts.shared.completed) { id in
            if id == .create(request.id) { dismiss() }
        }
        .onChange(of: draft) { _, d in
            guard !m.isWorking, m.state?.account.cacheAccess.isRemoved != true else { return }
            if hasDraft {
                var saved = d
                saved.updated = .now
                Drafts.shared.set(saved)
            } else {
                Drafts.shared.removeCreate(request.id)
            }
        }
        .task {
            // A window restored after an interrupted create is already represented in Outbox.
            if Outbox.shared.items.contains(where: { $0.draftID == .create(request.id) }) {
                dismiss()
                return
            }
            // The project and the draft are in place from `init`.
            let reopened = Drafts.shared.creates.contains { $0.id == request.id }
            if let st = m.state { await m.loadTypes(st) }
            // After the types, which the clone picks from; a draft already holds the clone, maybe edited since.
            if !reopened, let key = request.cloneKey { clone(key) }
        }
        .onChange(of: m.choice) {
            syncState()
            if let st = m.state { Task { await m.loadTypes(st) } }
        }
        .onChange(of: m.type) { if let st = m.state { Task { await m.loadFields(st) } } }
        .task(id: m.state?.id) {
            guard let st = m.state else { return }
            let c = st.client
            let (now, fresh) = await st.memoOnce("labels") { try await c.labels() }
            if let now { allLabels = now }
            if let list = await fresh.value { allLabels = list }
        }
        // The assignee popover opens on this list from memory rather than after its own request; one request a
        // session per project, not one per window.
        .task(id: m.project?.key) {
            guard let st = m.state, let key = m.project?.key else { return }
            let c = st.client
            _ = await st.memoOnce("assignable-\(key)") { try await c.assignableUsers(project: key, query: "") }
        }
        // A fixed field loses its error.
        .onChange(of: m.summary) { m.error = nil }
        .onChange(of: m.parentKey) { m.error = nil }
        .onChange(of: m.type) { if m.type != nil { m.error = nil } }
    }

    private func syncState() { m.state = m.choice.flatMap { session.state($0.accountID) } }

    /// Fills the form from an existing issue.
    private func clone(_ key: String) {
        guard let c = m.state?.client else { return }
        cloneRequest += 1
        let request = cloneRequest
        let project = m.project?.key
        Task {
            @MainActor func current() -> Bool {
                request == cloneRequest && c.account.id == m.state?.id && m.project?.key == project
            }
            let i: Issue
            do { i = try await c.cloneSource(key) } catch {
                if current() { m.error = error.localizedDescription }
                return
            }
            guard current() else { return }
            let before = m.type?.id
            if let t = m.offeredTypes.first(where: { $0.id == i.fields.issuetype.id }) { m.type = t }
            m.summary = i.fields.summary
            var mentions: [String: String] = [:]
            let source = i.fields.description ?? .empty
            let document = c.account.isServer ? source : source.withoutFiles
            m.text = document.editorMarkdown(mentions: &mentions)
            m.cloned = ClonedText(document: document, accountID: c.account.id, isWhole: document == source)
            m.lossyClone = source.hasLossyNodes ? c.browseURL(key) : nil
            m.lossyText = nil
            m.mentions = mentions
            m.assignee = i.fields.assignee
            (m.priority, m.clonedPriority) = (nil, i.fields.priority)
            m.labels = i.fields.labels ?? []
            if parentKey == nil { m.parentKey = i.fields.parent?.key ?? "" }
            // For the priority. As in `setTypes`, a changed type loads its fields through the window's onChange.
            if let st = m.state, m.type != nil, m.type?.id == before { await m.loadFields(st) }
        }
    }

    /// Parents one level up in the same project: standard issues for a subtask, epics for the rest.
    private var parentJQL: String {
        let level = m.type?.isSubtask == true ? 0 : (m.type?.hierarchyLevel ?? 0) + 1
        let clause = m.state?.client.levelJQL(level) ?? "hierarchyLevel = \(level)"
        return "project = \"\(m.project?.key ?? "")\" AND \(clause) ORDER BY updated DESC"
    }

    private func addLabel() {
        for l in Labels.parse(labelDraft) where !m.labels.contains(l) { m.labels.append(l) }
        labelDraft = ""
    }

    private func create() {
        Composer.handOverTyping()
        guard let st = m.state, m.canSubmit, !m.holdsBack() else { return }
        let c = st.client
        addLabel()
        let fields: [String: JSONValue]
        do { fields = try m.payload() } catch {
            m.error = error.localizedDescription
            return
        }
        var snapshot = draft
        snapshot.updated = .now
        if let source = snapshot.request.accountID, source != st.id {
            snapshot.request = CreateRequest(id: request.id, accountID: st.id, projectKey: snapshot.projectKey)
            (snapshot.lossyClone, snapshot.cloned) = (nil, nil)
        }
        let attempt = OutboxItem(id: request.id, accountID: st.id, content: .create(snapshot, fields: fields))
        snapshot.pendingFields = fields
        Drafts.shared.set(snapshot)
        m.isWorking = true
        m.error = nil
        let id = OutgoingWrites.shared.begin([String(localized: "New Issue")], owner: c.account.writeOwner)
        Task {
            defer {
                m.isWorking = false
                OutgoingWrites.shared.end(id)
            }
            do {
                let created = try await c.createIssue(fields: fields)
                guard !c.account.cacheAccess.isRemoved else { return }
                UserDefaults.conductor.set("\(st.id)|\(m.project?.key ?? "")", forKey: "lastCreateProject")
                st.writes.committed(created.key, id: created.id)  // or the lists reload before Jira's search has it
                session.listTick += 1
                session.created.send(IssueTarget(accountID: st.id, key: created.key))
                // The parent's page lists its new subtask or child.
                let parent = m.parentKey.trimmingCharacters(in: .whitespaces).uppercased()
                if !parent.isEmpty { session.touched(parent) }
                Drafts.shared.removeCreate(request.id)
                dismiss()
                IssueWindows.open(IssueTarget(accountID: st.id, key: created.key))
                Speech.post(String(localized: "Created \(created.key)"))
            } catch {
                guard !c.account.cacheAccess.isRemoved else { return }
                OutgoingWrites.shared.refused([String(localized: "New Issue")], error, owner: c.account.writeOwner)
                Outbox.shared.failed(attempt, error: error, session: session)
                Drafts.shared.removeCreate(request.id)
                dismiss()
                if !OutgoingWrites.shared.quitting {
                    session.outboxRequested = attempt.id
                    showMain(openWindow)
                }
            }
        }
    }
}

/// The Project pop-up as AppKit's own. SwiftUI's Picker built and measured a Text per project of every account on
/// each layout pass, twice per window: most of a New Issue window's opening on a site of many projects (CON-244).
/// Menu items are not laid out until the menu opens. One section per account, titled when there are several.
private struct ProjectPopUp: NSViewRepresentable {
    @Binding var choice: ProjectChoice?
    let sections: [Projects]
    struct Projects: Equatable {
        let title: String
        let accountID: UUID
        let projects: [Project]
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let b = NSPopUpButton(frame: .zero, pullsDown: false)
        b.target = context.coordinator
        b.action = #selector(Coordinator.picked(_:))
        b.setAccessibilityLabel(String(localized: "Project"))
        return b
    }

    func updateNSView(_ b: NSPopUpButton, context: Context) {
        let c = context.coordinator
        c.choice = $choice
        b.isEnabled = context.environment.isEnabled
        // The menu is rebuilt only when the projects change, or the placeholder comes or goes.
        if c.sections != sections || c.placeholder != (choice == nil) {
            c.sections = sections
            c.placeholder = choice == nil
            let menu = NSMenu()
            // A row for the nil the window opens with when no project could be picked for it.
            if choice == nil { menu.addItem(withTitle: String(localized: "Project"), action: nil, keyEquivalent: "") }
            for (i, s) in sections.enumerated() {
                if i > 0 { menu.addItem(.separator()) }
                if sections.count > 1 { menu.addItem(.sectionHeader(title: s.title)) }
                for p in s.projects {
                    let item = NSMenuItem(title: p.name, action: nil, keyEquivalent: "")
                    item.representedObject = ProjectChoice(project: p, accountID: s.accountID)
                    menu.addItem(item)
                }
            }
            b.menu = menu
            c.size = nil
        }
        // A star can change while this window is open. The project still has the same identity.
        func matches(_ item: NSMenuItem) -> Bool {
            let value = item.representedObject as? ProjectChoice
            return value?.accountID == choice?.accountID && value?.project.id == choice?.project.id
        }
        if b.selectedItem.map(matches) != true {
            b.select(choice == nil ? b.item(at: 0) : b.itemArray.first(where: matches))
            c.size = nil
        }
    }

    /// As wide as AppKit makes the pop-up (its widest item), measured once per menu and selection, within the proposal.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView b: NSPopUpButton, context: Context) -> CGSize? {
        let size = context.coordinator.size ?? b.intrinsicContentSize
        context.coordinator.size = size
        return CGSize(width: min(size.width, proposal.width ?? size.width), height: size.height)
    }

    @MainActor final class Coordinator: NSObject {
        var choice: Binding<ProjectChoice?> = .constant(nil)
        var sections: [Projects]?
        var placeholder = false
        var size: CGSize?

        @objc func picked(_ sender: NSPopUpButton) {
            if let p = sender.selectedItem?.representedObject as? ProjectChoice { choice.wrappedValue = p }
        }
    }
}
