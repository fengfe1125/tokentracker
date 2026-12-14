import SwiftUI
import TokenTrackerCore

struct AgentHandoff: Identifiable {
    let id = UUID()
    let row: SessionRowModel
    let target: String
}

struct AgentHandoffSheet: View {
    let item: AgentHandoff
    let terminal: String
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var busy = true
    @State private var errorMessage = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(item.row.toolName + "  →  " + toolDisplayName(item.target)).font(.title2.bold())
            Text(item.row.title).lineLimit(1)
            Text(L10n.text("预览最近 8 条用户和助手消息，每条最多 1500 字。确认后复制到剪贴板，在新 Agent 中按 ⌘V 粘贴并发送。"))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $draft)
                .font(.body).padding(8).disabled(busy)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                .overlay { if busy { ProgressView() } }
            if !errorMessage.isEmpty { Text(errorMessage).foregroundStyle(.orange) }
            HStack {
                Button(L10n.text("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L10n.text("仅复制")) { SessionFileActions.copy(draft); dismiss() }
                    .disabled(busy || draft.isEmpty)
                Button(L10n.text("复制并启动")) { start() }
                    .keyboardShortcut(.defaultAction).disabled(busy || draft.isEmpty)
            }
        }
        .padding(24).frame(width: 560, height: 460)
        .task {
            let row = item.row
            draft = await Task.detached {
                let transcript = SessionTranscriptReader.load(tool: row.tool, sessionID: row.sessionID,
                                                              filePath: row.filePath)
                return Resume.handoffText(transcript.entries)
            }.value
            if draft.isEmpty { errorMessage = L10n.text("未找到可用对话，可手动填写交接内容。") }
            busy = false
        }
    }

    private func start() {
        busy = true
        let directory = item.row.workspaceExists ? item.row.workspacePath : ""
        let tool = item.target
        Task {
            defer { busy = false }
            guard let command = await Task.detached(operation: {
                Resume().newAgentCommand(tool: tool, directory: directory)
            }).value else {
                errorMessage = L10n.text("未找到目标 Agent 命令，可仅复制交接内容。")
                return
            }
            SessionFileActions.copy(draft)
            let opened = await Task.detached { Resume().openTerminal(command, pref: terminal) }.value
            if opened { dismiss() } else { errorMessage = L10n.text("终端打开失败，交接内容已复制。") }
        }
    }
}
