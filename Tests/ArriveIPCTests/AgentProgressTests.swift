import Foundation
import Testing
@testable import ArriveIPC

/// How far an agent is, and which command it hasn't finished. Only two
/// numbers and one short known name may leave the helper.
struct AgentProgressTests {
    private func packet(_ provider: AgentProvider, _ event: String, _ tool: String, _ input: String, _ more: String = "") -> AgentPacket? {
        let json = #"{"session_id":"s1","hook_event_name":"\#(event)","tool_use_id":"c1","tool_name":"\#(tool)","tool_input":\#(input)\#(more)}"#
        return AgentPacket.extract(Data(json.utf8), provider: provider, origin: AgentOrigin())
    }

    /// The form of each list is from that tool's own source or documentation.
    @Test(arguments: [
        (AgentProvider.claude, "PostToolUse", "TodoWrite", #"{"todos":[{"content":"private","status":"completed","activeForm":"private"},{"content":"private","status":"in_progress","activeForm":"private"},{"content":"private","status":"pending","activeForm":"private"}]}"#),
        (.codex, "PostToolUse", "update_plan", #"{"explanation":"private","plan":[{"step":"private","status":"completed"},{"step":"private","status":"in_progress"},{"step":"private","status":"pending"}]}"#),
        (.gemini, "AfterTool", "write_todos", #"{"todos":[{"description":"private","status":"completed"},{"description":"private","status":"blocked"},{"description":"private","status":"pending"},{"description":"private","status":"cancelled"}]}"#),
        (.qwen, "PostToolUse", "todo_write", #"{"todos":[{"id":"1","content":"private","status":"completed"},{"id":"2","content":"private","status":"in_progress"},{"id":"3","content":"private","status":"pending"}]}"#),
        (.kimi, "PostToolUse", "TodoList", #"{"todos":[{"title":"private","status":"done"},{"title":"private","status":"in_progress"},{"title":"private","status":"pending"}]}"#),
        (.kimi, "PostToolUse", "SetTodoList", #"{"todos":[{"title":"private","status":"done"},{"title":"private","status":"in_progress"},{"title":"private","status":"pending"}]}"#),
        (.droid, "PostToolUse", "TodoWrite", #"{"todos":"1. [completed] private\n2. [in_progress] private\n3. [pending] private"}"#),
        (.copilot, "PostToolUse", "TodoWrite", ##"{"todos":"# private\n- [x] private\n- [ ] private\n* [ ] private [x]"}"##),
        (.opencode, "PostToolUse", "TodoWrite", #"{"todos":[{"status":"completed"},{"status":"in_progress"},{"status":"pending"},{"status":"cancelled"}]}"#),
    ]) func onlyTheTwoNumbersOfAListAreSent(provider: AgentProvider, event: String, tool: String, input: String) throws {
        let row = try #require(packet(provider, event, tool, input))
        #expect(row.steps == AgentSteps(done: 1, total: 3), "\(provider) \(tool)")
        let wire = try JSONEncoder().encode(row)
        #expect(!String(decoding: wire, as: UTF8.self).contains("private"))
        #expect(try JSONDecoder().decode(AgentPacket.self, from: wire) == row && row.valid)
    }

    @Test func aListThatIsNotWholeOrNotUnderstoodSaysNothing() throws {
        for input in [#"{"merge":true,"todos":[{"status":"completed"}]}"#, "{}", #"{"todos":7}"#, #"{"todos":["a","b"]}"#,
                      #"{"todos":[{"status":"completed"},{"content":"x"}]}"#, #"{"todos":[{"status":"surprise"}]}"#, #"{"todos":"just words"}"#] {
            #expect(try #require(packet(.claude, "PostToolUse", "TodoWrite", input)).steps == nil, "\(input)")
        }
        // Not yet carried out, another tool, and a helper's own list.
        #expect(packet(.claude, "PreToolUse", "TodoWrite", #"{"todos":[{"status":"completed"}]}"#)?.steps == nil)
        #expect(packet(.claude, "PostToolUse", "Bash", #"{"todos":[{"status":"completed"}]}"#)?.steps == nil)
        #expect(packet(.claude, "PostToolUse", "TodoWrite", #"{"todos":[{"status":"completed"}]}"#, #","agent_id":"h1""#)?.steps == nil)
        #expect(packet(.kimi, "PostToolUse", "TodoList", #"{"todos":[{"status":"done"}]}"#, #","agent_id":"h1""#)?.steps == nil)
        // An emptied list is news: there are no steps any more.
        #expect(packet(.claude, "PostToolUse", "TodoWrite", #"{"todos":[]}"#)?.steps == AgentSteps(done: 0, total: 0))
    }

    @Test func aDeletedTaskIsTakenOffTheList() throws {
        let gone = try #require(packet(.claude, "PostToolUse", "TaskUpdate", #"{"taskId":"4","status":"deleted"}"#))
        #expect(gone.task == "4" && gone.removed == true)
        let begun = try #require(packet(.claude, "PostToolUse", "TaskUpdate", #"{"taskId":"4","status":"in_progress"}"#))
        #expect(begun.task == "4" && begun.completed == false && begun.removed == nil)
    }

    @Test func impossibleNumbersAreRefusedOnArrival() {
        func valid(_ done: Int, _ total: Int) -> Bool {
            AgentPacket(provider: .claude, session: "s", event: "PostToolUse", steps: AgentSteps(done: done, total: total)).valid
        }
        #expect(valid(0, 0) && valid(3, 7) && valid(7, 7))
        #expect(!valid(8, 7) && !valid(-1, 7) && !valid(0, 100_000))
    }

    @Test(arguments: [
        (#""npm install""#, "npm install"), (#""npm run build -- --token abc""#, "npm run"), (#""git push origin main""#, "git push"),
        (#""cd /Users/me/private && npm install""#, "npm install"), (#""FOO=private npm ci""#, "npm ci"),
        (#""/opt/homebrew/bin/cargo test private""#, "cargo test"), (#""npm install && npm run private""#, "npm install …"),
        (#""npm install private 2>&1 | tail -20""#, "npm install …"), (#""python3 private.py""#, "python3"), (#""git -C /private status""#, "git"),
        (#""make private""#, "make"), (#"["bash","-lc","swift build --product private"]"#, "swift build"), (#"["git","commit","-m","private"]"#, "git commit"),
        (#""docker compose up""#, "docker compose"),
    ]) func aCommandIsOnlyAKnownProgramAndAKnownWord(command: String, name: String) throws {
        let row = try #require(packet(.claude, "PreToolUse", "Bash", #"{"command":\#(command)}"#))
        #expect(row.command == name && row.valid)
        #expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("private"))
    }

    @Test(arguments: [#""./private.sh""#, #""echo npm install""#, #""curl https://private.example""#, #""export TOKEN=private""#, #""cd /private""#,
                      #""\"npm\" install""#, #""$(private)""#, #""""#, "7", "[]", #""ssh private@example""#, #""psql -c 'private'""#])
    func anythingElseHasNoName(command: String) throws {
        let row = try #require(packet(.claude, "PreToolUse", "Bash", #"{"command":\#(command)}"#))
        #expect(row.command == nil)
        #expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("private"))
    }

    @Test func eachToolsOwnFieldAndNameForACommandIsRead() throws {
        #expect(packet(.codex, "PreToolUse", "exec_command", #"{"cmd":"npm install"}"#)?.command == "npm install")
        #expect(packet(.codex, "PreToolUse", "Bash", #"{"command":"npm install"}"#)?.command == "npm install")
        #expect(packet(.gemini, "BeforeTool", "run_shell_command", #"{"command":"npm install"}"#)?.command == "npm install")
        // Only while it runs, and only for commands.
        #expect(packet(.claude, "PostToolUse", "Bash", #"{"command":"npm install"}"#)?.command == nil)
        #expect(packet(.claude, "PreToolUse", "Read", #"{"command":"npm install"}"#)?.command == nil)
    }

    @Test func aMadeUpNameIsRefusedOnArrival() {
        func valid(_ command: String?, _ tool: String? = "Bash") -> Bool {
            AgentPacket(provider: .claude, session: "s", event: "PreToolUse", tool: tool, command: command).valid
        }
        #expect(valid(nil) && valid("npm install") && valid("npm") && valid("npm install …"))
        for bad in ["npm secret", "rm", "npm install x", "", "…", "npm  install", "npm install ……"] { #expect(!valid(bad), "\(bad)") }
        #expect(!valid("npm install", "Read"))
    }
}
