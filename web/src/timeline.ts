// A session's conversation as display items: built from its stored branch,
// then extended live from /events while a turn runs.

import type { StoredEvent, Update } from "./api"

export interface UserItem {
  type: "user"
  id: string
  text: string
  images: number
  /** The stored user event (absent until the turn starts). */
  eventId?: string
  /** The event before it: rewinding there takes this message back. */
  parentId?: string
  steer?: boolean
}

export interface AssistantItem {
  type: "assistant"
  id: string
  text: string
  thinking: string
  /** Still receiving deltas. */
  open?: boolean
}

export interface ToolItem {
  type: "tool"
  /** The tool_use id. */
  id: string
  name: string
  title: string
  input: any
  output?: string
  isError?: boolean
  done: boolean
  /** A sub-agent's session. */
  child?: string
  /** A sub-agent's latest progress line. */
  activity?: string
}

export interface NoteItem {
  type: "note"
  id: string
  text: string
  tone: "info" | "error"
}

export interface TurnItem {
  type: "turn"
  id: string
  stopReason: string
  tokensIn: number
  tokensOut: number
  costUsd?: number
}

export type Item = UserItem | AssistantItem | ToolItem | NoteItem | TurnItem

const TAINT_OPEN = '<untrusted-data source="'
const TAINT_CLOSE = "</untrusted-data>"

/** A tool result without the frame oi wraps untrusted output in. */
export function stripTaint(s: string): string {
  if (!s.startsWith(TAINT_OPEN)) return s
  const nl = s.indexOf("\n")
  if (nl < 0) return s
  const end = s.lastIndexOf(TAINT_CLOSE)
  let body = end > nl ? s.slice(nl + 1, end) : s.slice(nl + 1)
  if (body.endsWith("\n")) body = body.slice(0, -1)
  const after = end > nl ? s.slice(end + TAINT_CLOSE.length) : ""
  return body + after
}

function firstLine(s: string, max = 200): string {
  const line = (s ?? "").split("\n", 1)[0]
  return line.length > max ? `${line.slice(0, max)}…` : line
}

/** The one-line summary oi shows for a tool call (dispatch.preview). */
export function toolPreview(name: string, input: any): string {
  const i = input ?? {}
  switch (name) {
    case "read":
    case "write":
    case "edit":
      return i.path ?? ""
    case "bash":
      return firstLine(i.command ?? "")
    case "grep":
      return `${i.pattern ?? ""}${i.path ? ` in ${i.path}` : ""}`
    case "glob":
      return i.pattern ?? ""
    case "web_fetch":
      return i.url ?? ""
    case "web_search":
    case "tool_search":
      return i.query ?? ""
    case "bash_output":
    case "bash_kill":
      return i.id ?? ""
    case "codemode":
      return firstLine(i.code ?? "")
    case "agent":
      if (i.to) return `→ ${i.to}${i.stop ? " (stop)" : ""}`
      return `${i.type ?? "general"}${i.background ? " (background)" : ""} · ${i.description || firstLine(i.task ?? "", 80)}`
    default:
      return firstLine(JSON.stringify(i))
  }
}

/** The model a session last used ("provider/model"), from its assistant events. */
export function lastModel(path: StoredEvent[]): string {
  for (let i = path.length - 1; i >= 0; i--) {
    const ev = path[i]
    if (ev.kind !== "assistant") continue
    const src: string = ev.payload?.src ?? ""
    const bar = src.indexOf("|")
    if (bar >= 0) return src.slice(bar + 1)
    if (ev.payload?.model) return `anthropic/${ev.payload.model}`
    return ""
  }
  return ""
}

/** Display items for a stored branch (root to head). */
export function fromHistory(path: StoredEvent[]): Item[] {
  const items: Item[] = []
  const tools = new Map<string, ToolItem>()
  let tokensIn = 0
  let tokensOut = 0
  let inTurn = false
  const closeTurn = (id: string) => {
    if (!inTurn) return
    items.push({ type: "turn", id: `turn:${id}`, stopReason: "", tokensIn, tokensOut })
    inTurn = false
    tokensIn = 0
    tokensOut = 0
  }
  path.forEach((ev, idx) => {
    const v = ev.payload ?? {}
    switch (ev.kind) {
      case "user":
        closeTurn(ev.id)
        inTurn = true
        items.push({
          type: "user",
          id: ev.id,
          eventId: ev.id,
          parentId: idx > 0 ? path[idx - 1].id : undefined,
          text: v.text ?? "",
          images: Array.isArray(v.blocks) ? v.blocks.filter((b: any) => b?.type === "image").length : 0,
        })
        break
      case "steer":
        items.push({ type: "user", id: ev.id, eventId: ev.id, text: v.text ?? "", images: 0, steer: true })
        break
      case "assistant": {
        tokensIn = ev.tokens_in || tokensIn
        tokensOut += ev.tokens_out || 0
        let text = ""
        let thinking = ""
        for (const blk of v.content ?? []) {
          if (blk.type === "text") text += blk.text ?? ""
          else if (blk.type === "thinking") thinking += blk.thinking ?? ""
        }
        if (text || thinking) items.push({ type: "assistant", id: ev.id, text, thinking })
        for (const blk of v.content ?? []) {
          if (blk.type !== "tool_use") continue
          const t: ToolItem = {
            type: "tool",
            id: blk.id,
            name: blk.name,
            title: toolPreview(blk.name, blk.input),
            input: blk.input,
            done: false,
          }
          tools.set(blk.id, t)
          items.push(t)
        }
        if (v.stop_reason === "refusal") items.push({ type: "note", id: `${ev.id}:refusal`, text: "The model declined to answer.", tone: "error" })
        break
      }
      case "tool_result": {
        const t = tools.get(v.tool_use_id)
        if (!t) break
        t.output = stripTaint(v.content ?? "")
        t.isError = !!v.is_error
        t.done = true
        if (v.child) t.child = v.child
        break
      }
      case "compaction":
        items.push({ type: "note", id: ev.id, text: "Earlier messages were summarized to free up context.", tone: "info" })
        break
      case "agent_report":
        items.push({
          type: "note",
          id: ev.id,
          text: `Background agent ${v.agent ?? ""} ${v.status ?? "finished"}: ${firstLine(stripTaint(v.report ?? ""), 300)}`,
          tone: "info",
        })
        break
    }
  })
  if (inTurn) closeTurn("end")
  // calls that never got a result were interrupted
  for (const t of tools.values()) if (!t.done) Object.assign(t, { done: true, isError: true, output: "No result was recorded (interrupted)." })
  return items
}

let seq = 0
const localId = (p: string) => `${p}:${++seq}`

function openAssistant(items: Item[]): AssistantItem {
  const last = items[items.length - 1]
  if (last?.type === "assistant" && last.open) return last
  const a: AssistantItem = { type: "assistant", id: localId("live"), text: "", thinking: "", open: true }
  items.push(a)
  return a
}

function closeAssistant(items: Item[]) {
  const last = items[items.length - 1]
  if (last?.type === "assistant" && last.open) last.open = false
}

function findTool(items: Item[], id: string): ToolItem | undefined {
  for (let i = items.length - 1; i >= 0; i--) {
    const it = items[i]
    if (it.type === "tool" && it.id === id) return it
  }
}

/** Applies an update for this session (or one of its sub-agents) to `items`. */
export function applyUpdate(items: Item[], sessionId: string, u: Update): void {
  if (u.session_id !== sessionId) {
    // a direct sub-agent's progress shows on the call that started it
    if (u.parent_session_id !== sessionId || !u.parent_tool_id) return
    const t = findTool(items, u.parent_tool_id)
    if (!t) return
    if (u.kind === "tool_call") t.activity = `${u.tool_name} ${u.text}`.trim()
    else if (u.kind === "agent_status") t.activity = u.text
    else if (u.kind === "agent_start") t.activity = "started"
    else if (u.kind === "agent_end") t.activity = u.text ? `finished (${u.text})` : "finished"
    return
  }
  switch (u.kind) {
    case "text":
      openAssistant(items).text += u.text
      break
    case "thinking":
      openAssistant(items).thinking += u.text
      break
    case "tool_call": {
      closeAssistant(items)
      let input: any = {}
      try {
        input = u.raw ? JSON.parse(u.raw) : {}
      } catch {}
      items.push({ type: "tool", id: u.tool_id || localId("tool"), name: u.tool_name, title: u.text, input, done: false })
      break
    }
    case "tool_result": {
      const t = findTool(items, u.tool_id)
      if (t) {
        t.output = stripTaint(u.text)
        t.isError = u.is_error
        t.done = true
      }
      break
    }
    case "agent_start": {
      // tool_id is the parent's agent call
      const t = findTool(items, u.tool_id)
      if (t) t.activity = "started"
      break
    }
    case "error":
      closeAssistant(items)
      items.push({ type: "note", id: localId("err"), text: u.text, tone: "error" })
      break
    case "notice":
      // permission requests are shown by the approvals panel
      if (u.raw.includes('"permission_id"')) break
      closeAssistant(items)
      items.push({ type: "note", id: localId("note"), text: u.text, tone: u.is_error ? "error" : "info" })
      break
    case "turn_end":
      closeAssistant(items)
      items.push({
        type: "turn",
        id: localId("turn"),
        stopReason: u.text,
        tokensIn: u.tokens_in,
        tokensOut: u.tokens_out,
        costUsd: u.cost_usd,
      })
      break
  }
}
