/// OpenCode has no hook settings. It loads files from its plugins folder, so
/// Arrive adds this one. It only reports, and works in versions 1 and 2:
/// version 1 calls `server`, version 2 calls `setup`.
enum OpenCodePlugin {
    static let marker = "// Arrive: shows OpenCode in the notch. Disconnect OpenCode in Arrive to remove this file."

    static let source = marker + #"""

    import { spawn, spawnSync } from "node:child_process"
    import { homedir } from "node:os"

    const command = homedir() + "/Library/Application Support/Arrive/arrivectl"
    const names = {
      bash: "Bash", shell: "Bash", read: "Read", edit: "Edit", write: "Write", apply_patch: "apply_patch",
      grep: "Grep", glob: "Glob", list: "List", webfetch: "WebFetch", websearch: "WebSearch",
      task: "Task", subagent: "Task", question: "AskUserQuestion", todowrite: "TodoWrite",
    }
    const sessions = new Map()
    const calls = new Map()
    const seen = new Set()
    const waiting = []
    let sending = Promise.resolve()
    let idle = true
    let running
    let line = Promise.resolve()

    // One at a time, so events arrive in order. OpenCode never waits for it.
    const later = (work) => { line = line.then(work).catch(() => {}) }
    const within = (promise) => Promise.race([promise, new Promise((done) => setTimeout(done, 1000))])
    const remember = (map, key, value) => {
      if (map.size >= 256) map.delete(map.keys().next().value)
      map.set(key, value)
    }

    const send = (body) => within(new Promise((done) => {
      // In a group of its own: "opencode run" ends by stopping its whole group.
      const child = spawn(command, ["agent-hook", "opencode"], { stdio: ["pipe", "ignore", "ignore"], detached: true })
      running = child
      child.on("error", done)
      child.on("exit", done)
      child.stdin.on("error", () => {})
      child.stdin.end(body)
    }))
    async function drain() {
      while (waiting.length) {
        await send(waiting[0]).catch(() => {})
        waiting.shift()
      }
      idle = true
    }
    function tell(body) {
      waiting.push(JSON.stringify(body))
      if (!idle) return
      idle = false
      sending = drain()
    }
    // "opencode run" quits as soon as it has an answer. Send what is left, or
    // the turn would look stopped instead of finished. All of it within a second.
    process.on("exit", () => {
      if (!idle) running?.kill("SIGKILL")
      const limit = Date.now() + 1000
      for (const input of waiting.splice(0).slice(-12)) {
        const timeout = limit - Date.now()
        if (timeout <= 0) break
        try { spawnSync(command, ["agent-hook", "opencode"], { input, stdio: ["pipe", "ignore", "ignore"], timeout }) } catch {}
      }
    })

    async function session(id, look) {
      if (!sessions.has(id)) {
        const info = await within(Promise.resolve().then(() => look(id)).catch(() => {}))
        remember(sessions, id, {
          title: info?.title, folder: info?.location?.directory ?? info?.directory, parent: info?.parentID,
        })
      }
      return sessions.get(id)
    }

    const helper = {
      UserPromptSubmit: "SubagentStart", Stop: "SubagentStop", StopFailure: "SubagentStop", Interrupt: "SubagentStop",
    }
    async function report(id, event, look, extra) {
      let root = id
      let top = await session(id, look)
      for (let depth = 0; top.parent && depth < 8; depth++) {
        root = top.parent
        top = await session(root, look)
      }
      const child = root !== id
      const named = !child && top.title && !/^(New|Child) session/.test(top.title)
      tell({
        session_id: root, hook_event_name: (child && helper[event]) || event, cwd: top.folder,
        title: named ? top.title : undefined, agent_id: child ? id : undefined, ...extra,
      })
    }

    async function begin(id, look) {
      const now = await session(id, look)
      if (now.busy) return
      now.busy = true
      now.problem = undefined
      await report(id, "UserPromptSubmit", look)
    }
    async function end(id, event, look) {
      const now = await session(id, look)
      if (!now.busy) return
      now.busy = false
      await report(id, now.problem ?? event, look)
    }
    const use = (id, event, tool, call, look) =>
      report(id, event, look, { tool_name: names[tool], tool_use_id: call })

    // A question is a tool, so its start and end already say everything. A
    // permission has its own ID: one tool can ask for two of them.
    async function asked(data, look) {
      const tool = data.permission ?? data.action
      remember(calls, data.id, tool)
      await use(data.sessionID, "PermissionRequest", tool, data.id, look)
    }
    async function answered(data, look) {
      const tool = calls.get(data.requestID)
      calls.delete(data.requestID)
      await use(data.sessionID, "PostToolUse", tool, data.requestID, look)
    }

    const current = {
      "session.execution.started": (data, look) => begin(data.sessionID, look),
      "session.execution.succeeded": (data, look) => end(data.sessionID, "Stop", look),
      "session.execution.failed": (data, look) => end(data.sessionID, "StopFailure", look),
      "session.execution.interrupted": (data, look) => end(data.sessionID, "Interrupt", look),
      "session.renamed": async (data, look) => { (await session(data.sessionID, look)).title = data.title },
      "session.tool.input.started": async (data) => { remember(calls, data.id, data.name) },
      "session.tool.called": (data, look) => use(data.sessionID, "PreToolUse", calls.get(data.id), data.id, look),
      "session.tool.success": (data, look) => use(data.sessionID, "PostToolUse", calls.get(data.id), data.id, look),
      "session.tool.failed": (data, look) => use(data.sessionID, "PostToolUse", calls.get(data.id), data.id, look),
      "permission.asked": asked,
      "permission.replied": answered,
    }

    const note = async ({ info }) => {
      const now = { title: info.title, folder: info.directory, parent: info.parentID }
      if (sessions.has(info.id)) Object.assign(sessions.get(info.id), now)
      else remember(sessions, info.id, now)
    }
    const first = {
      "session.created": note,
      "session.updated": note,
      "session.status": async (data, look) => { if (data.status?.type === "busy") await begin(data.sessionID, look) },
      "session.idle": (data, look) => end(data.sessionID, "Stop", look),
      "session.error": async (data, look) => {
        if (!data.sessionID) return
        const stopped = data.error?.name === "MessageAbortedError"
        ;(await session(data.sessionID, look)).problem = stopped ? "Interrupt" : "StopFailure"
      },
      // How many entries there are and which are done, not what they say.
      "todo.updated": (data, look) => report(data.sessionID, "PostToolUse", look, {
        tool_name: "TodoWrite", tool_input: { todos: data.todos.map(({ status }) => ({ status })) },
      }),
      "permission.asked": asked,
      "permission.replied": answered,
      "question.asked": async (data) => { if (data.tool?.callID) remember(calls, data.id, data.tool.callID) },
      "question.rejected": (data, look) =>
        use(data.sessionID, "PostToolUse", "question", calls.get(data.requestID), look),
    }

    export default {
      id: "arrive",
      setup(ctx) {
        const stop = new AbortController()
        const look = (sessionID) => ctx.session.get({ sessionID })
        // Every open folder loads this file, and each copy hears about all
        // sessions. Only the first copy to see an event reports it.
        void (async () => {
          for await (const event of ctx.event.subscribe({ signal: stop.signal })) {
            const handle = current[event.type]
            if (!handle || seen.has(event.id)) continue
            if (seen.size >= 512) seen.delete(seen.values().next().value)
            seen.add(event.id)
            later(() => handle(event.data, look))
          }
        })().catch(() => {})
        return async () => {
          stop.abort()
          await within(line.then(() => sending))
        }
      },
      async server({ client }) {
        const look = async (id) => (await client.session.get({ path: { id } })).data
        return {
          event: async ({ event }) => {
            const handle = first[event.type]
            if (handle) later(() => handle(event.properties, look))
          },
          "tool.execute.before": async ({ tool, sessionID, callID }) => {
            later(() => use(sessionID, "PreToolUse", tool, callID, look))
          },
          "tool.execute.after": async ({ tool, sessionID, callID }) => {
            later(() => use(sessionID, "PostToolUse", tool, callID, look))
          },
        }
      },
    }

    """#
}
