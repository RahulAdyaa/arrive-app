import ArriveIPC
import SwiftUI

/// One request, word for word, with the only buttons that can answer it. A
/// request that doesn't fit has none.
/// No "always allow" and no shortcut: each request needs its own click.
struct AnswerCard: View {
    let ask: AgentAsk
    let row: AgentRow?
    let answers: AgentAnswers
    let open: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var height: CGFloat = 0
    private static let box: CGFloat = 200
    private var fits: Bool { height > 0 && height <= Self.box }

    private var name: String { row?.name ?? ask.provider.displayName + " chat" }
    private var command: Bool { ask.fields.first?.name == "command" }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                AgentBadge(provider: ask.provider)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(verbatim: (row?.title == nil && row?.project == nil ? "" : ask.provider.displayName + " · ") +
                         (command ? "Wants to run a command" : "Wants to use " + AnswerText.visible(ask.tool)))
                        .font(.system(size: 12)).foregroundStyle(.second).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let row, row.canOpen {
                    Button { open(row.id) } label: {
                        Label("Open", systemImage: "arrow.up.right").labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.plain).foregroundStyle(.second).font(.system(size: 12))
                    .accessibilityLabel("Open \(row.spokenName)")
                }
            }
            ScrollView {
                request.background(GeometryReader { proxy in
                    Color.clear.onAppear { measured(proxy.size.height) }
                        .onChange(of: proxy.size.height) { measured($1) }
                })
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(max(height, 30), Self.box))
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
            .accessibilityLabel("The whole request")
            if height > Self.box {
                Text("Too long to answer here. Read it all in \(ask.provider.displayName).")
                    .font(.caption).foregroundStyle(scheme == .dark ? AgentBadge.amber : Color(red: 0.55, green: 0.26, blue: 0))
            }
            if fits {
                HStack(spacing: 8) {
                    button("Deny", allow: false)
                    button("Allow", allow: true)
                }
            }
        }
        .onDisappear { answers.show(ask.id, whole: false) }
        .padding(10)
        .background(AgentBadge.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        .background(GeometryReader { proxy in
            Color.clear.onAppear { answers.hold() }
                .onChange(of: proxy.frame(in: .global)) { answers.hold() }
        })
        .accessibilityElement(children: .contain)
    }

    private func measured(_ new: CGFloat) {
        height = new
        answers.show(ask.id, whole: fits)
    }

    private var request: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(ask.fields.enumerated()), id: \.offset) { index, field in
                VStack(alignment: .leading, spacing: 1) {
                    if !(command && index == 0) {
                        Text(verbatim: AnswerText.visible(field.name)).font(.system(size: 10)).foregroundStyle(.second)
                    }
                    Text(verbatim: field.value.isEmpty ? "(empty)" : AnswerText.visible(field.value))
                        .font(.system(size: 12, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if ask.fields.isEmpty { Text("No details").font(.system(size: 12)).foregroundStyle(.second) }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
    }

    private func button(_ title: String, allow: Bool) -> some View {
        Button { answers.answer(ask.id, allow: allow) } label: {
            Text(title).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(allow ? Color.black : .primary)
                .frame(maxWidth: .infinity).frame(height: 30)
                .background(allow ? AnyShapeStyle(AgentBadge.amber) : AnyShapeStyle(.primary.opacity(0.12)),
                            in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Space or Return meant for something else must not answer.
        .focusable(false)
        .accessibilityLabel("\(title) this request from \(name)")
    }
}
