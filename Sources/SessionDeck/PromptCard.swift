import SwiftUI

/// A permission request or a question from Claude, answered in place. Buttons carry their shortcut
/// (⌘Y, ⌘N, ⌘1…) which works while the island has the keyboard.
struct PromptCard: View {
    let prompt: PendingPrompt
    /// What the hook prints, or nil to let Claude Code ask in the terminal.
    let onReply: (Data?) -> Void

    @State private var step = 0
    @State private var answers: [String: String] = [:]
    @State private var picked: [String] = []

    static let width: CGFloat = 460

    /// The island's height for this card, below the camera. Matches the layout below, so nothing is left over.
    static func height(for prompt: PendingPrompt) -> CGFloat {
        switch prompt.kind {
        case .permission(_, _, let lines):
            let diff = lines.isEmpty ? 0 : 8 + CGFloat(min(lines.count, 5)) * 16 + 8
            return 106 + diff
        case .questions(let questions):
            let tallest = questions.map { question -> CGFloat in
                let n = CGFloat(question.options.count)
                return (question.text.count > 52 ? 36 : 18) + n * 34 + (n - 1) * 4 + (question.multiSelect ? 40 : 0)
            }.max() ?? 0
            return 10 + 18 + 8 + tallest + 8 + 12
        }
    }

    /// Whether ⌘1…⌘9 choose an option: one single-choice question.
    static func answersByKey(_ prompt: PendingPrompt) -> PendingPrompt.Question? {
        guard case .questions(let questions) = prompt.kind, questions.count == 1, !questions[0].multiSelect else { return nil }
        return questions[0]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch prompt.kind {
            case .permission(let tool, let target, let lines):
                permission(tool: tool, target: target, lines: lines)
            case .questions(let questions):
                question(questions)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .frame(width: Self.width, alignment: .top)
        .frame(maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
    }

    // MARK: Permission

    private func permission(tool: String, target: String, lines: [PendingPrompt.Line]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle().fill(SessionState.needsYou.color).frame(width: 7, height: 7)
                Text("Permission Request")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.text2)
                Spacer(minLength: 6)
                Text(prompt.sessionTitle ?? prompt.project)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
                terminalLink
            }
            .frame(height: 18)
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(SessionState.needsYou.color)
                Text(tool)
                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(SessionState.needsYou.color)
                Text(target)
                    .font(.system(size: 12.5, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if prompt.added + prompt.removed > 0 {
                    HStack(spacing: 6) {
                        Text(verbatim: "+\(prompt.added)").foregroundStyle(Color(rgb: 0x30D158))
                        Text(verbatim: "−\(prompt.removed)").foregroundStyle(Color(rgb: 0xFF6B60))
                    }
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                }
            }
            .frame(height: 18)
            if !lines.isEmpty {
                diff(lines)
            }
            HStack(spacing: 8) {
                button("Deny", key: "⌘N", dark: true) { onReply(prompt.permissionReply(allow: false)) }
                button("Allow", key: "⌘Y", dark: false) { onReply(prompt.permissionReply(allow: true)) }
            }
        }
    }

    private func diff(_ lines: [PendingPrompt.Line]) -> some View {
        ScrollView(.vertical, showsIndicators: lines.count > 5) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .top, spacing: 8) {
                        Text(line.op == .add ? "+" : line.op == .remove ? "-" : " ")
                            .frame(width: 10)
                        Text(line.text.isEmpty ? " " : line.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(color(line.op))
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: 16, maxHeight: 16, alignment: .leading)
                    .background(background(line.op))
                }
            }
            .padding(.vertical, 4)
        }
        .frame(height: CGFloat(min(lines.count, 5)) * 16 + 8)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.07)))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func color(_ op: PendingPrompt.Line.Op) -> Color {
        switch op {
        case .add: return Color(rgb: 0x5FE08A)
        case .remove: return Color(rgb: 0xFF8A80)
        case .context: return Color.white.opacity(0.82)
        }
    }

    private func background(_ op: PendingPrompt.Line.Op) -> Color {
        switch op {
        case .add: return Color(rgb: 0x30D158, opacity: 0.14)
        case .remove: return Color(rgb: 0xFF453A, opacity: 0.16)
        case .context: return .clear
        }
    }

    // MARK: Questions

    private func question(_ questions: [PendingPrompt.Question]) -> some View {
        let current = questions[min(step, questions.count - 1)]
        let keyed = Self.answersByKey(prompt) != nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left.fill")
                    .font(.system(size: 11))
                Text(questions.count > 1 ? "Claude asks · \(step + 1) of \(questions.count)" : "Claude asks")
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 6)
                Text(prompt.sessionTitle ?? prompt.project)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
                terminalLink
            }
            .frame(height: 18)
            .foregroundStyle(Color(rgb: 0x5AC8E8))
            Text(current.text)
                .font(.system(size: 13.5, weight: .medium))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 4) {
                ForEach(Array(current.options.enumerated()), id: \.offset) { index, option in
                    OptionRow(
                        label: option.label,
                        detail: option.detail,
                        key: keyed && index < 9 ? "⌘\(index + 1)" : nil,
                        marked: current.multiSelect ? picked.contains(option.label) : nil
                    ) {
                        choose(option.label, in: current, of: questions)
                    }
                }
            }
            if current.multiSelect {
                button("Send", key: nil, dark: false) {
                    finish(question: current, with: picked.joined(separator: ", "), of: questions)
                }
                .opacity(picked.isEmpty ? 0.4 : 1)
                .disabled(picked.isEmpty)
            }
        }
    }

    private func choose(_ label: String, in question: PendingPrompt.Question, of questions: [PendingPrompt.Question]) {
        if question.multiSelect {
            if let index = picked.firstIndex(of: label) { picked.remove(at: index) } else { picked.append(label) }
        } else {
            finish(question: question, with: label, of: questions)
        }
    }

    private func finish(question: PendingPrompt.Question, with answer: String, of questions: [PendingPrompt.Question]) {
        answers[question.text] = answer
        picked = []
        if step + 1 < questions.count {
            step += 1
        } else {
            onReply(prompt.answerReply(answers))
        }
    }

    // MARK: Pieces

    private var terminalLink: some View {
        Button { onReply(nil) } label: {
            Text("Ask in terminal")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Theme.text3)
                .underline()
        }
        .buttonStyle(.plain)
        .help("Let Claude Code ask in its own terminal instead")
    }

    private func button(_ title: String, key: String?, dark: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 13, weight: .medium))
                if let key {
                    Text(key).font(.system(size: 10.5, weight: .medium)).opacity(0.45)
                }
            }
            .foregroundStyle(dark ? Color.white : Color.black)
            .frame(maxWidth: .infinity)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(dark ? Color.white.opacity(0.14) : Color.white.opacity(0.92)))
        }
        .buttonStyle(.plain)
    }
}

private struct OptionRow: View {
    let label: String
    let detail: String?
    let key: String?
    /// nil for single choice; for multiple choice whether this one is ticked.
    let marked: Bool?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if let key {
                    Text(key)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(rgb: 0x5AC8E8))
                        .frame(width: 30, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color(rgb: 0x5AC8E8, opacity: 0.18)))
                } else if let marked {
                    Image(systemName: marked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 15))
                        .foregroundStyle(marked ? Color(rgb: 0x5AC8E8) : Theme.text3)
                        .frame(width: 30)
                }
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(hovering ? 0.17 : 0.09)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
