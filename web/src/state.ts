// App state: one store for the page, fed by the HTTP API and the /events stream.
// The app renders only in the browser, so the store lives at module scope.

import { createSignal, createStore, reconcile } from "solid-js"
import { api, ApiError, subscribe, type Command, type ImageInput, type Model, type Project, type ProjectList, type SessionInfo, type Update } from "./api"
import { applyUpdate, fromHistory, lastModel, type Item } from "./timeline"

export interface Permission {
  id: string
  sessionId: string
  rootId: string
  agent: string
  tool: string
  summary: string
  command: string
  diff: string
  rules: string[]
}

export interface Current {
  id: string
  title: string
  cwd: string
  items: Item[]
  lastModel: string
  loading: boolean
  error: string
}

interface State {
  auth: "checking" | "ok" | "needed"
  version: string
  /** The server runs without a token (anyone on this machine can use it). */
  open: boolean
  live: boolean
  sessions: SessionInfo[]
  projects: Project[]
  /** oi serve's directory: where sessions start without a project. */
  defaultCwd: string
  home: string
  /** The project the home page starts its session in. */
  project: string
  running: Record<string, boolean>
  permissions: Permission[]
  models: Model[]
  defaultModel: string
  defaultEffort: string
  defaultFast: boolean
  /** Effort and fast mode picked per session ("" = the home page's new session). */
  effortChoice: Record<string, string>
  fastChoice: Record<string, boolean>
  commands: Command[]
  /** Model picked per session ("" = the home page's new session). */
  modelChoice: Record<string, string>
  current: Current | null
  banner: string
}

export const [state, setState] = createStore<State>({
  auth: "checking",
  version: "",
  open: false,
  live: false,
  sessions: [],
  projects: [],
  defaultCwd: "",
  home: "",
  project: readPref("oi.project") ?? "",
  running: {},
  permissions: [],
  models: [],
  defaultModel: "",
  defaultEffort: "high",
  defaultFast: false,
  effortChoice: {},
  fastChoice: {},
  commands: [],
  modelChoice: {},
  current: null,
  banner: "",
})

// ---- per-browser preferences --------------------------------------------------

function readPref(key: string): string | null {
  try {
    return localStorage.getItem(key)
  } catch {
    return null
  }
}

function writePref(key: string, value: string) {
  try {
    localStorage.setItem(key, value)
  } catch {}
}

// ---- routing ------------------------------------------------------------------

const [pathname, setPathname] = createSignal(location.pathname)
export { pathname }

export function routeSession(path: string): string | null {
  const m = /^\/s\/([^/]+)/.exec(path)
  return m ? decodeURIComponent(m[1]) : null
}

/** Loads the session the URL names, or clears it on the home page. */
function syncRoute(): Promise<void> {
  const id = routeSession(location.pathname)
  if (id) return state.current?.id === id ? Promise.resolve() : loadSession(id)
  if (state.current)
    setState((s) => {
      s.current = null
    })
  return Promise.resolve()
}

export function navigate(path: string): Promise<void> {
  if (path !== location.pathname) {
    history.pushState(null, "", path)
    setPathname(path)
  }
  return syncRoute()
}

window.addEventListener("popstate", () => {
  setPathname(location.pathname)
  syncRoute()
})

// ---- composer draft (Edit from here fills it) -----------------------------------

export const [draft, setDraft] = createSignal("")

// ---- loading ----------------------------------------------------------------------

/** Running flags from a fresh session list (the stream keeps them current). */
function runningFrom(sessions: SessionInfo[]): Record<string, boolean> {
  return Object.fromEntries(sessions.filter((x) => x.running).map((x) => [x.id, true]))
}

function showError(e: unknown) {
  if (e instanceof ApiError && e.status === 401) {
    setState((s) => {
      s.auth = "needed"
    })
    return
  }
  setState((s) => {
    s.banner = e instanceof Error ? e.message : String(e)
  })
}

export function showBanner(message: string) {
  setState((s) => {
    s.banner = message
  })
}

export function dismissBanner() {
  setState((s) => {
    s.banner = ""
  })
}

let unsubscribe: (() => void) | null = null
let opened = false

/** Checks the token, then loads everything and starts the event stream. */
export async function connect() {
  try {
    const [sessions, models] = await Promise.all([api.sessions(), api.models()])
    const projects = await loadProjects(sessions)
    const health = await api.health()
    setState((s) => {
      s.auth = "ok"
      s.version = health.version
      s.open = health.token === false
      s.sessions = sessions
      s.projects = projects.projects
      s.defaultCwd = projects.default
      s.home = projects.home
      s.running = runningFrom(sessions)
      s.models = models.models
      s.defaultModel = models.current
      if (models.effort) s.defaultEffort = models.effort
      s.defaultFast = !!models.fast
    })
  } catch (e) {
    if (e instanceof ApiError && e.status === 401) {
      setState((s) => {
        s.auth = "needed"
      })
    } else {
      setState((s) => {
        s.auth = "ok"
        s.banner = `Cannot reach oi serve: ${e instanceof Error ? e.message : e}`
      })
    }
    return
  }
  syncRoute()
  api.commands().then(
    (commands) => setState((s) => void (s.commands = commands)),
    () => {},
  )
  unsubscribe?.()
  unsubscribe = subscribe(
    onUpdate,
    () => {
      const reconnect = opened
      opened = true
      setState((s) => {
        s.live = true
      })
      // after subscribing, so none falls between the list and the stream
      refreshPermissions()
      // catch up on what happened while the stream was down
      if (reconnect) {
        refreshSessions()
        const id = state.current?.id
        if (id) loadSession(id, { quiet: true })
      }
    },
    () =>
      setState((s) => {
        s.live = false
      }),
  )
}

/** Approval requests announced before this page connected. */
async function refreshPermissions() {
  try {
    const list = (await api.permissions()).map(parsePermission).filter((p): p is Permission => !!p)
    setState((s) => {
      s.permissions = list
    })
  } catch {}
}

/**
 * The project list. An oi serve from before projects has no /project: then
 * the directories of its sessions are the projects.
 */
async function loadProjects(sessions: SessionInfo[]): Promise<ProjectList> {
  try {
    return await api.projects()
  } catch (e) {
    if (e instanceof ApiError && e.status === 401) throw e
    const byCwd = new Map<string, Project>()
    for (const x of sessions) {
      const p = byCwd.get(x.cwd)
      if (p) {
        p.sessions++
        p.last_ns = Math.max(p.last_ns, x.created_ns)
      } else byCwd.set(x.cwd, { path: x.cwd, name: x.cwd.split(/[\\/]/).filter(Boolean).pop() ?? x.cwd, sessions: 1, last_ns: x.created_ns })
    }
    return { default: "", home: "", projects: [...byCwd.values()].sort((a, b) => b.last_ns - a.last_ns) }
  }
}

export async function refreshSessions() {
  try {
    const sessions = await api.sessions()
    const projects = await loadProjects(sessions)
    setState((s) => {
      reconcile(projects.projects, "path")(s.projects)
      reconcile(sessions, "id")(s.sessions)
      s.running = { ...runningFrom(sessions), ...pick(s.running, (id) => !sessions.some((x) => x.id === id)) }
    })
  } catch (e) {
    showError(e)
  }
}

function pick(r: Record<string, boolean>, keep: (id: string) => boolean): Record<string, boolean> {
  return Object.fromEntries(Object.entries(r).filter(([id]) => keep(id)))
}

let loadSeq = 0

export async function loadSession(id: string, opts: { quiet?: boolean } = {}) {
  const seq = ++loadSeq
  if (!opts.quiet || state.current?.id !== id) {
    // the list already knows the title and directory: the header stays put while the rest loads
    const known = state.sessions.find((x) => x.id === id)
    setState((s) => {
      s.current = { id, title: known?.title ?? "", cwd: known?.cwd ?? "", items: [], lastModel: "", loading: true, error: "" }
    })
  }
  try {
    const d = await api.session(id)
    if (seq !== loadSeq) return
    const next: Current = { id: d.id, title: d.title, cwd: d.cwd, items: fromHistory(d.path), lastModel: lastModel(d.path), loading: false, error: "" }
    setState((s) => {
      // same session: merge, so unchanged items keep their DOM (open tool calls stay open)
      if (s.current?.id === d.id) reconcile(next, "id")(s.current)
      else s.current = next
      if (d.running) s.running[d.id] = true
      else delete s.running[d.id]
    })
  } catch (e) {
    if (seq !== loadSeq) return
    if (e instanceof ApiError && e.status === 401) return showError(e)
    setState((s) => {
      if (s.current) {
        s.current.loading = false
        s.current.error = e instanceof Error ? e.message : String(e)
      }
    })
  }
}

// ---- live updates ---------------------------------------------------------------------

function parsePermission(u: Update): Permission | null {
  let raw: any
  try {
    raw = JSON.parse(u.raw)
  } catch {
    return null
  }
  if (!raw?.permission_id) return null
  // "permission p3: [label] summary (POST /permission/p3 ...)"
  let summary = u.text.replace(/^permission \S+: /, "")
  const post = summary.lastIndexOf(" (POST /permission/")
  if (post >= 0) summary = summary.slice(0, post)
  return {
    id: raw.permission_id,
    sessionId: u.session_id,
    rootId: u.root_session_id || u.session_id,
    agent: u.agent,
    tool: u.tool_name,
    summary,
    command: raw.command ?? "",
    diff: raw.diff ?? "",
    rules: Array.isArray(raw.rules) ? raw.rules.map(String) : [],
  }
}

function onUpdate(u: Update) {
  const root = u.root_session_id || u.session_id
  const isRoot = !u.parent_session_id
  const cur = state.current

  if (u.kind === "notice") {
    const p = parsePermission(u)
    if (p) {
      setState((s) => {
        if (!s.permissions.some((x) => x.id === p.id)) s.permissions.push(p)
      })
      return
    }
  }
  if (u.kind === "title" && isRoot) {
    const known = state.sessions.some((x) => x.id === u.session_id)
    setState((s) => {
      for (const x of s.sessions) if (x.id === u.session_id) x.title = u.text
      if (s.current?.id === u.session_id) s.current.title = u.text
    })
    if (!known) refreshSessions()
    return
  }
  if (u.kind === "turn_start" && isRoot) {
    setState((s) => {
      s.running[u.session_id] = true
    })
    if (cur?.id === u.session_id && !cur.loading) {
      // our own prompt: the stored event id arrives now; another client's: fetch it
      const pending = cur.items.findLast((it) => it.type === "user" && !it.eventId)
      if (pending && u.text) {
        setState((s) => {
          const it = s.current!.items.findLast((x) => x.type === "user" && !x.eventId)
          if (it && it.type === "user") it.eventId = u.text
        })
      } else if (!pending) {
        loadSession(u.session_id, { quiet: true })
      }
    }
    return
  }
  if (u.kind === "turn_end" && isRoot) {
    setState((s) => {
      delete s.running[u.session_id]
      // a finished turn answers nothing more
      s.permissions = s.permissions.filter((p) => p.rootId !== u.session_id)
    })
    refreshSessions()
  }
  if (cur && !cur.loading && (u.session_id === cur.id || root === cur.id)) {
    setState((s) => {
      if (s.current) applyUpdate(s.current.items, s.current.id, u)
    })
    if (u.kind === "turn_end" && isRoot && u.session_id === cur.id) {
      // the stored branch is the source of truth: event ids for rewinding
      loadSession(cur.id, { quiet: true })
    }
  }
}

// ---- actions ----------------------------------------------------------------------------

export function chosenModel(sessionId: string): string {
  return state.modelChoice[sessionId] || (state.current?.id === sessionId ? state.current.lastModel : "") || state.defaultModel
}

export function chooseModel(sessionId: string, model: string) {
  setState((s) => {
    s.modelChoice[sessionId] = model
  })
}

const EFFORT_ORDER = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]

/** The effort a model runs at: the wanted level, or the nearest one below it that the model accepts (as oi clamps it). */
export function clampEffort(want: string, efforts: string[] | null | undefined): string {
  if (!efforts) return want
  if (efforts.length === 0 || efforts.includes(want)) return efforts.length ? want : ""
  const w = EFFORT_ORDER.indexOf(want)
  let best = ""
  for (const e of efforts) if (EFFORT_ORDER.indexOf(e) <= w && EFFORT_ORDER.indexOf(e) > EFFORT_ORDER.indexOf(best)) best = e
  return best || efforts[0]
}

export function chosenEffort(sessionId: string): string {
  return state.effortChoice[sessionId] || state.defaultEffort
}

export function chooseEffort(sessionId: string, effort: string) {
  setState((s) => {
    s.effortChoice[sessionId] = effort
  })
}

export function chosenFast(sessionId: string): boolean {
  return state.fastChoice[sessionId] ?? state.defaultFast
}

export function chooseFast(sessionId: string, on: boolean) {
  setState((s) => {
    s.fastChoice[sessionId] = on
  })
}

export async function sendPrompt(sessionId: string, text: string, images: ImageInput[] = []) {
  const model = state.modelChoice[sessionId]
  // what the composer shows is what is sent (the server clamps effort per model)
  const effort = state.effortChoice[sessionId]
  const fast = state.fastChoice[sessionId]
  setState((s) => {
    s.running[sessionId] = true
    if (s.current?.id === sessionId) {
      s.current.items.push({ type: "user", id: `local:${Date.now()}`, text, images: images.length })
    }
  })
  try {
    await api.prompt(sessionId, text, { model, effort, fast, images })
  } catch (e) {
    const busy = e instanceof ApiError && e.status === 409
    setState((s) => {
      if (!busy) delete s.running[sessionId]
      if (s.current?.id === sessionId) {
        // take the message back so it can be sent again
        const i = s.current.items.findLastIndex((x) => x.type === "user" && !x.eventId)
        if (i >= 0) s.current.items.splice(i, 1)
      }
    })
    setDraft(text)
    showError(busy ? new Error("A turn is already running in this session. Stop it or wait.") : e)
  }
}

/**
 * The project the home page starts in: the one picked last if it is still
 * listed, else the most recently used one, else oi serve's directory.
 */
export function homeProject(): string {
  const p = state.project
  if (p && (p === state.defaultCwd || state.projects.some((x) => x.path === p))) return p
  return state.projects[0]?.path ?? state.defaultCwd
}

export function chooseProject(path: string) {
  writePref("oi.project", path)
  setState((s) => {
    s.project = path
  })
}

/** Adds a directory as a project and makes it the home page's choice. */
export async function addProject(path: string): Promise<boolean> {
  try {
    const r = await api.addProject(path)
    chooseProject(r.path)
    await refreshSessions()
    return true
  } catch (e) {
    showError(e)
    return false
  }
}

/** Hides a project from the sidebar; its sessions are kept. */
export async function removeProject(path: string) {
  try {
    await api.removeProject(path)
    await refreshSessions()
    if (state.current?.cwd === path) navigate("/")
  } catch (e) {
    showError(e)
  }
}

/** Opens the home page to start a session, in `project` when given. */
export function newSession(project?: string) {
  if (project) chooseProject(project)
  navigate("/")
}

export async function startSession(text: string, images: ImageInput[], cwd = homeProject()) {
  try {
    const { id } = await api.createSession(cwd)
    const model = state.modelChoice[""]
    if (model) chooseModel(id, model)
    if (state.effortChoice[""]) chooseEffort(id, state.effortChoice[""])
    if (state.fastChoice[""] !== undefined) chooseFast(id, state.fastChoice[""])
    await navigate(`/s/${encodeURIComponent(id)}`)
    refreshSessions()
    if (text) await sendPrompt(id, text, images)
  } catch (e) {
    setDraft(text)
    showError(e)
  }
}

export async function cancelTurn(sessionId: string) {
  try {
    await api.cancel(sessionId)
  } catch (e) {
    // 409: it already ended
    if (!(e instanceof ApiError && e.status === 409)) showError(e)
    setState((s) => {
      delete s.running[sessionId]
    })
  }
}

export async function answerPermission(id: string, decision: "allow" | "always" | "reject") {
  setState((s) => {
    s.permissions = s.permissions.filter((p) => p.id !== id)
  })
  try {
    await api.answer(id, decision)
  } catch (e) {
    // 404: answered elsewhere, expired or cancelled
    if (!(e instanceof ApiError && e.status === 404)) showError(e)
  }
}

/** Moves the head back so `item` and everything after it is undone. */
export async function rewindTo(sessionId: string, eventId: string, files: boolean) {
  try {
    const r = await api.rewind(sessionId, eventId, files)
    await loadSession(sessionId, { quiet: true })
    const problems = [...r.conflicts.map((f) => `${f} (changed since oi wrote it)`), ...r.failed]
    if (problems.length) showError(new Error(`Rewound, but these files were left alone: ${problems.join(", ")}`))
    return true
  } catch (e) {
    showError(e)
    return false
  }
}

export async function downloadCheckpoint(sessionId: string) {
  try {
    const data = await api.checkpoint(sessionId)
    const blob = new Blob([JSON.stringify(data, null, 2)], { type: "application/json" })
    const a = document.createElement("a")
    a.href = URL.createObjectURL(blob)
    a.download = `oi-${sessionId}.json`
    a.click()
    setTimeout(() => URL.revokeObjectURL(a.href), 1000)
  } catch (e) {
    showError(e)
  }
}
