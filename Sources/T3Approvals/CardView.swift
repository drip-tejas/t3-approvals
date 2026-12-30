import ApprovalsCore
import SwiftUI

struct CardView: View {
    let model: CardModel
    let onResize: (CGSize) -> Void
    @State private var textHeight: CGFloat = 0
    @State private var actionsHeight: CGFloat = 0
    @State private var openCommand: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let request = model.queue.current {
                header(request)
                if let progress = model.progress { bar(progress) }
                details(request).id(request.id)
                if let error = model.answerError { warning(error) }
                buttons(request)
            }
            if let error = model.readError {
                warning(error)
                if model.queue.current == nil { Button("Open T3 Code") { model.openInT3() } }
            }
        }
        .padding(14)
        .frame(width: 400, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.12)))
        .onGeometryChange(for: CGSize.self, of: \.size, action: onResize)
    }

    private func header(_ request: ApprovalRequest) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(.orange).frame(width: 8, height: 8).padding(.top, 5).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(visible(request.threadTitle)).font(.headline).lineLimit(2)
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    let times = times(run: request.runStartedAt, asked: request.createdAt, now: .now)
                    HStack(spacing: 4) {
                        if !request.projectTitle.isEmpty { Text(visible(request.projectTitle)).lineLimit(1) }
                        if !request.projectTitle.isEmpty, !times.isEmpty { Text("·") }
                        Text(times).lineLimit(1).layoutPriority(1)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if model.queue.requests.count > 1 {
                HStack(spacing: 2) {
                    Button { model.step(-1) } label: { Image(systemName: "chevron.left") }.accessibilityLabel("Previous request")
                    Text("\(model.queue.position) of \(model.queue.requests.count)").monospacedDigit()
                    Button { model.step(1) } label: { Image(systemName: "chevron.right") }.accessibilityLabel("Next request")
                }
                .font(.caption).buttonStyle(.borderless).disabled(model.sending)
            }
        }
    }

    private func bar(_ progress: PlanProgress) -> some View {
        HStack(spacing: 8) {
            ProgressView(value: Double(progress.done), total: Double(progress.total))
            Text("Plan: \(progress.done) of \(progress.total) steps").font(.caption).foregroundStyle(.secondary).monospacedDigit().fixedSize()
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func details(_ request: ApprovalRequest) -> some View {
        let summary = model.explanation?.summary
        let explained = summary.map { $0.complete && !$0.actions.isEmpty } ?? false
        if let note = model.explanation?.note, !note.isEmpty {
            Text("Claude says: \(visible(note))").font(.callout).lineLimit(3)
        }
        if let summary, !summary.actions.isEmpty {
            box("What it does (\(summary.actions.count) \(summary.actions.count == 1 ? "step" : "steps"))", height: $actionsHeight) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(summary.actions.enumerated()), id: \.offset) { ActionRow(action: $0.element) }
                }
            }
        }
        if let summary, !summary.complete { warning("Part of this command couldn't be read, so the list may be missing something.") }
        if let reason = request.reason, !reason.isEmpty {
            Text("Why it's asking: \(visible(reason))").font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if request.canAnswer, model.explanation?.isShell == false {
            warning("This may not be a plain shell command, so the card can't show all of it. Answer in T3 Code.")
        }
        let text = visible(request.text.isEmpty ? "Open T3 Code to see this request." : request.text)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
        if explained {
            Button {
                openCommand = openCommand == request.id ? nil : request.id
            } label: {
                Label(openCommand == request.id ? "Hide full command" : "Show full command (\(lines) \(lines == 1 ? "line" : "lines"))",
                      systemImage: openCommand == request.id ? "chevron.down" : "chevron.right")
            }
            .buttonStyle(.borderless).font(.callout)
        }
        if !explained || openCommand == request.id {
            box(explained ? nil : label(request.kind), height: $textHeight) {
                Text(text)
                    .font(request.kind == "user_input" ? .body : .system(.callout, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
    }

    private func box(_ title: String?, height: Binding<CGFloat>, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title { Text(title).font(.caption).foregroundStyle(.secondary) }
            ScrollView {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { height.wrappedValue = $0 }
            }
            .scrollIndicators(.visible)
            .frame(height: min(max(height.wrappedValue, 30), 260))
            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func buttons(_ request: ApprovalRequest) -> some View {
        HStack {
            Button("Open in T3") { model.openInT3() }.buttonStyle(.link)
            Spacer()
            if model.sending { ProgressView().controlSize(.small) }
            if model.offersAnswer(request) {
                Group {
                    Button("Deny") { model.answer(.decline, request) }
                        .buttonStyle(AnswerStyle(width: 64, fill: .primary.opacity(0.2), text: .primary))
                    Button("Allow") { model.answer(.accept, request) }
                        .buttonStyle(AnswerStyle(width: 110, fill: .blue, text: .white)).fontWeight(.semibold)
                }
                .disabled(!model.clickable || model.sending)
            }
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red)
    }

    private func label(_ kind: String) -> String {
        switch kind {
        case "command": "Wants to run a command"
        case "file-change": "Wants to change files"
        case "file-read": "Wants to read files"
        case "user_input": "Has a question for you"
        default: "Needs your approval"
        }
    }
}

/// The system's prominent button turns grey here, because the panel never becomes active.
private struct AnswerStyle: ButtonStyle {
    let width: CGFloat
    let fill: Color
    let text: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(text)
            .frame(width: width, height: 36)
            .background(fill, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .opacity(!isEnabled ? 0.5 : configuration.isPressed ? 0.7 : 1)
    }
}

private struct ActionRow: View {
    let action: Action

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 16).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(Text(action.verb).bold().foregroundStyle(action.level == .danger ? color : .primary)) \(Text(visible(action.target)))")
                    .fixedSize(horizontal: false, vertical: true)
                if let note = action.note { Text(visible(note)).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .foregroundStyle(action.level == .read ? .secondary : .primary)
        .accessibilityElement(children: .combine)
    }

    private var color: Color {
        switch action.level {
        case .danger: .red
        case .change: .orange
        case .run: .blue
        case .read: .secondary
        }
    }

    private var icon: String {
        switch action.verb {
        case "Delete", "Discard", "Remove": "trash"
        case "Write", "Replace", "Edit", "Add to", "Create": "pencil"
        case "Create folder": "folder.badge.plus"
        case "Copy", "Move", "Link": "arrow.right.doc.on.clipboard"
        case "Push", "Force push", "Send data", "Publish": "arrow.up.circle"
        case "Download", "Install": "arrow.down.circle"
        case "Commit", "Stage", "Merge", "Switch": "arrow.triangle.branch"
        case "Run": "play.circle"
        case "Only read:": "eye"
        default: "gearshape"
        }
    }
}
