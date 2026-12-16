import AppKit
import SwiftUI

/// Shared by the notch and the menu bar popover, so both show the same search and selection.
final class DeckViewState: ObservableObject {
    @Published var query = ""
    /// The row the arrow keys moved to (the pointer only highlights).
    @Published var selectedId: String?
    /// Bumped to move the keyboard focus into the search field.
    @Published var focusToken = 0

    /// `persist: false` for the demo, the pictures and the self-test; kept so they do not change.
    init(persist: Bool = true) {}
}

/// The deck's own height, summed from its parts: the title bar, the filters, the hairlines, the list at its
/// natural height and the footer. The notch island follows it so the shape is as tall as the sessions in it.
struct DeckHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value += nextValue() }
}

extension View {
    /// Adds this view's laid-out height to the deck's. Measuring beats arithmetic here: a row is one or two
    /// lines depending on its detail text, and the title bar is as tall as this Mac's notch.
    func addingToDeckHeight() -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(key: DeckHeightKey.self, value: proxy.size.height)
        })
    }
}

struct DeckActions {
    var open: (Session) -> Void
    var bringToFront: (Instance) -> Void
}

// MARK: - Layout

struct DeckRow: Identifiable {
    let session: Session
    let depth: Int
    let parentTitle: String?
    let isLastChild: Bool
    var id: String { session.id }
}

/// What the deck shows: one flat list. Sessions that need you come first, then the running ones, then the rest,
/// newest first inside each. Closed terminal sessions, and idle ones untouched for over an hour, only show
/// up in a search.
/// The keyboard walks `rows`, so it always matches what is on screen.
struct DeckLayout {
    let rows: [DeckRow]

    var isEmpty: Bool { rows.isEmpty }

    init(store: Store, viewState: DeckViewState) {
        let query = viewState.query.trimmingCharacters(in: .whitespaces).lowercased()
        let current = store.current
        let titles = Dictionary(current.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        let stale = Date().addingTimeInterval(-3600)
        let shown = current.filter {
            query.isEmpty ? $0.cli?.isOpen != false && !($0.priority == 2 && $0.lastActivity < stale) : $0.searchText.contains(query)
        }
        rows = shown
            .sorted { ($0.priority, $1.lastActivity) < ($1.priority, $0.lastActivity) }
            .map { DeckRow(session: $0, depth: 0, parentTitle: $0.parentId.flatMap { titles[$0] }, isLastChild: true) }
    }
}

extension Session {
    var needsAttention: Bool { state == .needsYou || state == .error }

    /// 0 needs you, 1 running, 2 the rest: the order of the deck.
    var priority: Int {
        switch state {
        case .needsYou, .error: return 0
        case .running: return 1
        default: return 2
        }
    }
}

// MARK: - Deck

struct DashboardView: View {
    @ObservedObject var store: Store
    @ObservedObject var viewState: DeckViewState
    let actions: DeckActions
    /// In the notch the title bar shares the menu bar row, on both sides of the camera.
    var notchSize: CGSize?
    /// Called with the height the deck wants, as the list changes. The notch island follows it; the popover
    /// and the renderers leave it nil and set a frame of their own.
    var onNaturalHeight: ((CGFloat) -> Void)?
    @FocusState private var searchFocused: Bool

    var body: some View {
        let layout = DeckLayout(store: store, viewState: viewState)
        VStack(spacing: 0) {
            titleBar.addingToDeckHeight()
            Rectangle().fill(Theme.hairline).frame(height: 1).addingToDeckHeight()
            if let prompt = store.prompts.first {
                PromptCard(prompt: prompt) { store.reply(to: prompt, with: $0) }
                    .id(prompt.id)
                    .frame(height: PromptCard.height(for: prompt))
                    .addingToDeckHeight()
                Rectangle().fill(Theme.hairline).frame(height: 1).addingToDeckHeight()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(layout.rows.enumerated()), id: \.element.id) { index, row in
                            // A hairline where the sessions that need you end and the rest begin.
                            if index > 0, layout.rows[index - 1].session.priority == 0, row.session.priority > 0 {
                                Rectangle().fill(Theme.hairline).frame(height: 1).padding(.vertical, 6)
                            }
                            SessionRow(
                                session: row.session,
                                depth: row.depth,
                                parentTitle: row.parentTitle,
                                isLastChild: row.isLastChild,
                                selected: row.id == viewState.selectedId,
                                onOpen: actions.open
                            )
                            .id(row.id)
                        }
                        if layout.isEmpty {
                            emptyState
                        }
                    }
                    .padding(10)
                    .addingToDeckHeight()
                }
                .onChange(of: viewState.selectedId) { _, id in
                    guard let id else { return }
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) }
                }
            }
            Rectangle().fill(Theme.hairline).frame(height: 1).addingToDeckHeight()
            footer.addingToDeckHeight()
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onChange(of: viewState.focusToken) { _, _ in searchFocused = true }
        .onPreferenceChange(DeckHeightKey.self) { height in
            onNaturalHeight?(height)
        }
    }

    private var titleBar: some View {
        HStack(spacing: 8) {
            DeckIcon(size: 19)
            Text("Session Deck")
                .font(Theme.rounded(13.5, .bold))
            if let notchSize {
                Spacer(minLength: notchSize.width + 24)
            } else {
                Spacer()
            }
            SearchField(text: $viewState.query, focused: $searchFocused)
                .frame(width: 170)
            SettingsMenu(store: store)
        }
        .padding(.horizontal, 14)
        .frame(height: max(notchSize?.height ?? 46, 30))
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: viewState.query.isEmpty ? "checkmark.seal.fill" : "magnifyingglass")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(viewState.query.isEmpty ? SessionState.done.color : Theme.text3)
            Text(viewState.query.isEmpty ? "All clear" : "No session matches “\(viewState.query)”")
                .font(Theme.rounded(14, .bold))
            if viewState.query.isEmpty {
                Text("Nothing needs you right now.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text3)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 48)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            hint(["↑", "↓"], "Select")
            hint(["↩"], "Open")
            hint(["esc"], "Close")
            Spacer()
            if let label = store.hotkey?.label {
                hint([label], "Anywhere")
            }
            HStack(spacing: 5) {
                Circle().fill(SessionState.done.color).frame(width: 6, height: 6)
                    .shadow(color: SessionState.done.color, radius: 3)
                Text(verbatim: liveLabel)
            }
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(Theme.text3)
        .padding(.horizontal, 14)
        .frame(height: 32)
    }

    private var liveLabel: String {
        let profiles = store.snapshot.instances.filter { !$0.isTerminal }.count
        let terminal = store.snapshot.instances.contains { $0.isTerminal } ? " + terminal" : ""
        return "Live · \(profiles) profile\(profiles == 1 ? "" : "s")\(terminal)"
    }

    private func hint(_ keys: [String], _ label: String) -> some View {
        HStack(spacing: 3) {
            ForEach(keys, id: \.self) { Keycap(text: $0) }
            Text(label).padding(.leading, 2)
        }
    }
}

// MARK: - Header pieces

private struct SearchField: View {
    @Binding var text: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Theme.text3)
            TextField("Search sessions", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .focused(focused)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 10.5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.text3)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(Capsule().fill(Color.white.opacity(focused.wrappedValue ? 0.12 : 0.08)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(focused.wrappedValue ? 0.2 : 0.06), lineWidth: 1))
    }
}

private struct SettingsMenu: View {
    @ObservedObject var store: Store
    @State private var launchAtLogin = LoginItem.isEnabled

    var body: some View {
        Menu {
            Toggle("Show sessions idle over \(store.recentDays) days", isOn: $store.showOlder)
            Toggle("Notify when a session finishes or needs you", isOn: $store.notifies)
                // config.json outranks the toggle, so do not offer a switch that cannot move.
                .disabled(store.config.notifications != nil)
            soundPicker("Sound when a session finishes", for: .finished)
            soundPicker("Sound when a session needs you", for: .needsYou)
            Toggle("Open at login", isOn: Binding(
                get: { launchAtLogin },
                set: { launchAtLogin = LoginItem.set($0) }
            ))
            if let label = store.hotkey?.label {
                Text("Open from anywhere: \(label)")
            }
            Divider()
            if HookInstaller.isInstalled {
                Button("Stop answering from the island") { HookSetup.remove() }
            } else {
                Button("Answer Claude from the island…") { HookSetup.offer() }
            }
            Button("Edit config…") {
                DeckConfig.ensureFileExists()
                NSWorkspace.shared.open(DeckConfig.fileURL)
            }
            Button("Reload config") { store.reloadConfig() }
            Divider()
            Button("Quit Session Deck") { NSApp.terminate(nil) }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Theme.text2)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.white.opacity(0.08)))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    /// A submenu of every sound by name. Picking one plays it, so you hear what you chose.
    private func soundPicker(_ title: String, for kind: Notifier.Kind) -> some View {
        Picker(title, selection: Binding(
            get: { store.sound(for: kind) },
            set: { name in
                store.pickedSounds[kind.configKey] = name
                AlertSound.play(name)
            }
        )) {
            ForEach(AlertSound.names, id: \.self) { Text($0).tag($0) }
            Divider()
            Text("None").tag(AlertSound.silent)
        }
        // config.json outranks the menu, as for the toggle above.
        .disabled(store.config.sounds?[kind.configKey] != nil)
    }
}

// MARK: - Row

struct SessionRow: View {
    let session: Session
    var depth = 0
    var parentTitle: String?
    var isLastChild = true
    var selected = false
    let onOpen: (Session) -> Void
    @State private var hovering = false

    private static let indent: CGFloat = 20

    /// An open terminal session that finished a moment ago: the row to jump to.
    private var justFinished: Bool {
        session.cli?.isOpen == true && session.state == .idle && -session.lastActivity.timeIntervalSinceNow < 900
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusBadge(state: session.state, size: 16)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(session.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    trailing
                }
                if let detail = session.detail {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(detailColor)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let activity = session.activity {
                    Text(activity)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SessionState.running.color)
                        .lineLimit(1)
                } else if justFinished {
                    Text("Done — click to jump")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SessionState.done.color)
                }
                meta
            }
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 8)
        .padding(.leading, CGFloat(depth) * Self.indent)
        .background(alignment: .topLeading) {
            if depth > 0 {
                TreeConnector(depth: depth, isLast: isLastChild, indent: Self.indent)
                    .stroke(Color.white.opacity(0.16), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Theme.rowSelected : hovering ? Theme.rowHover : justFinished ? Color.white.opacity(0.05) : .clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? Color.white.opacity(0.18) : .clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { onOpen(session) }
        .help(session.cli == nil ? "Open in Claude" : session.cli?.isOpen == true ? "Show its terminal" : "Resume in a terminal")
        .contextMenu { contextMenu }
    }

    @ViewBuilder private var trailing: some View {
        if hovering || selected {
            HStack(spacing: 3) {
                Text(session.cli?.isOpen == false ? "Resume" : "Open")
                Image(systemName: session.cli?.isOpen == false ? "arrow.counterclockwise" : "arrow.up.right")
                    .font(.system(size: 8.5, weight: .bold))
            }
            .font(.system(size: 10.5, weight: .semibold))
            .padding(.horizontal, 7)
            .frame(height: 18)
            .background(Capsule().fill(Color.white.opacity(0.14)))
            .transition(.opacity)
        } else {
            HStack(spacing: 6) {
                if let host = session.cli?.hostName, session.cli?.isOpen == true {
                    Text(host)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.text2)
                        .padding(.horizontal, 6)
                        .frame(height: 16)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.white.opacity(0.1)))
                }
                Text(session.lastActivity.compactAgo)
                    .font(Theme.rounded(10.5, .medium))
                    .monospacedDigit()
                    .foregroundStyle(Theme.text3)
            }
        }
    }

    private var detailColor: Color {
        switch session.state {
        // Unread only: the summary is not a question, so it keeps the plain color. Under the orange dot,
        // that gray line is what tells these rows apart.
        case .needsYou: return session.isUnread ? Theme.text2 : SessionState.needsYou.color
        case .error: return SessionState.error.color.opacity(0.9)
        default: return Theme.text2
        }
    }

    private var meta: some View {
        HStack(spacing: 8) {
            MetaItem(symbol: "folder.fill", text: session.project)
            ForEach(session.pullRequests.prefix(3), id: \.self) { pr in
                PRChip(pr: pr)
            }
            if session.pullRequests.count > 3 {
                Text(verbatim: "+\(session.pullRequests.count - 3)")
                    .font(Theme.rounded(10, .semibold))
            }
            if let parentTitle {
                MetaItem(symbol: "arrow.turn.down.right", text: parentTitle)
            } else if let branch = session.branch {
                MetaItem(symbol: "arrow.triangle.branch", text: branch)
                    .truncationMode(.middle)
                    .layoutPriority(-1)
            }
        }
        .font(.system(size: 10.5))
        .foregroundStyle(Theme.text3)
        .lineLimit(1)
    }

    @ViewBuilder private var contextMenu: some View {
        Button(session.cli == nil ? "Open in Claude" : session.cli?.isOpen == true ? "Show its terminal" : "Resume in a terminal") { onOpen(session) }
        ForEach(session.pullRequests.prefix(8), id: \.self) { pr in
            if let url = pr.url {
                Button("Open PR \(pr.repo.split(separator: "/").last ?? "")#\(pr.number) (\(pr.state.lowercased()))" as String) {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        Divider()
        Button("Show folder in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.cwd)])
        }
        Button(session.cli == nil ? "Copy link" : "Copy resume command") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(session.cli.map { "cd '\($0.cwd)' && \($0.resumeCommand)" } ?? session.deepLink.absoluteString, forType: .string)
        }
    }
}

/// The elbow from a parent's status badge down to a side session's badge.
private struct TreeConnector: Shape {
    let depth: Int
    let isLast: Bool
    let indent: CGFloat

    func path(in rect: CGRect) -> Path {
        let x = 8 + CGFloat(depth - 1) * indent + 8
        let badgeY: CGFloat = 16
        let endX = 8 + CGFloat(depth) * indent - 3
        var path = Path()
        path.move(to: CGPoint(x: x, y: -3))
        path.addLine(to: CGPoint(x: x, y: badgeY - 6))
        path.addQuadCurve(to: CGPoint(x: x + 6, y: badgeY), control: CGPoint(x: x, y: badgeY))
        path.addLine(to: CGPoint(x: endX, y: badgeY))
        if !isLast {
            path.move(to: CGPoint(x: x, y: badgeY - 6))
            path.addLine(to: CGPoint(x: x, y: rect.maxY + 3))
        }
        return path
    }
}

private struct MetaItem: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 8.5))
            Text(text)
        }
    }
}

private struct PRChip: View {
    let pr: PullRequest
    @State private var hovering = false

    var body: some View {
        Button {
            if let url = pr.url { NSWorkspace.shared.open(url) }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: pr.state == "MERGED" ? "arrow.triangle.merge" : "arrow.triangle.pull")
                    .font(.system(size: 8, weight: .bold))
                Text(verbatim: "#\(pr.number)")
                    .font(Theme.rounded(10.5, .semibold))
                    .monospacedDigit()
            }
            .padding(.horizontal, 6)
            .frame(height: 17)
            .background(Capsule().fill(pr.color.opacity(hovering ? 0.3 : 0.16)))
            .foregroundStyle(pr.color)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(pr.repo)#\(pr.number) · \(pr.state.lowercased())")
    }
}

/// The banner under the notch when a session stops running or starts waiting for you.
struct PeekCard: View {
    let session: Session
    let instance: Instance?
    let onOpen: (Session) -> Void

    var body: some View {
        HStack(spacing: 12) {
            StatusBadge(state: session.state, size: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.state.headline.uppercased())
                    .font(.system(size: 9.5, weight: .heavy))
                    .tracking(0.9)
                    .foregroundStyle(session.state == .idle ? SessionState.done.color : session.state.color)
                Text(session.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                if let detail = session.detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if let instance {
                ProfileAvatar(instance: instance, size: 20)
            }
            Button { onOpen(session) } label: {
                Text("Open")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .frame(height: 24)
                    .background(Capsule().fill(Color.white))
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { onOpen(session) }
    }
}

extension Session {
    var searchText: String {
        ([title, project, detail ?? "", branch ?? ""] + pullRequests.map { "#\($0.number) \($0.repo)" })
            .joined(separator: " ")
            .lowercased()
    }
}

extension Date {
    var compactAgo: String {
        let seconds = max(0, -timeIntervalSinceNow)
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86_400: return "\(Int(seconds / 3600))h"
        default: return "\(Int(seconds / 86_400))d"
        }
    }
}
