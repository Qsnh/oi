// Client for the `oi serve` HTTP API (see GET /openapi.json).

export interface SessionInfo {
  id: string
  title: string
  cwd: string
  head: string
  events: number
  created_ns: number
  running: boolean
}

export interface StoredEvent {
  id: string
  kind: string
  ts_ns: number
  tokens_in: number
  tokens_out: number
  tainted: boolean
  payload: any
}

export interface SessionDetail extends Omit<SessionInfo, "events" | "created_ns"> {
  path: StoredEvent[]
}

export interface Project {
  path: string
  name: string
  sessions: number
  last_ns: number
}

export interface ProjectList {
  /** Where a session starts when no project is given (oi serve's directory). */
  default: string
  home: string
  projects: Project[]
}

export interface DirListing {
  path: string
  parent: string
  home: string
  sep: string
  dirs: string[]
  /** With `files`: the other entries. */
  files?: string[]
}

export interface Model {
  id: string
  name: string
  provider: string
  /** The provider's display name, when the server sends one. */
  provider_name?: string
  connected: boolean
  /** Effort levels it accepts: [] = it does not reason, null = any level. */
  efforts?: string[] | null
  /** Fast mode: faster output at premium pricing. */
  fast?: boolean
}

export interface Command {
  name: string
  description: string
  argument_hint: string
  source: string
}

/** The data of every /events message. */
export interface Update {
  kind: string
  session_id: string
  text: string
  tool_id: string
  tool_name: string
  is_error: boolean
  parent_session_id: string
  parent_tool_id: string
  root_session_id: string
  agent: string
  depth: number
  tokens_in: number
  tokens_out: number
  cost_usd: number
  raw: string
}

export interface ImageInput {
  media_type: string
  data: string
}

export class ApiError extends Error {
  constructor(
    readonly status: number,
    message: string,
  ) {
    super(message)
  }
}

const TOKEN_KEY = "oi.token"

function storage(): Storage | null {
  try {
    return window.localStorage
  } catch {
    return null
  }
}

/** Reads `#token=` from the link `oi serve --web` printed, then hides it. */
export function takeTokenFromUrl(): void {
  const m = /(?:^#|&)token=([^&]+)/.exec(location.hash)
  if (!m) return
  setToken(decodeURIComponent(m[1]))
  history.replaceState(history.state, "", location.pathname + location.search)
}

export function getToken(): string {
  return storage()?.getItem(TOKEN_KEY) ?? ""
}

export function setToken(token: string): void {
  storage()?.setItem(TOKEN_KEY, token)
}

async function request<T>(method: string, path: string, body?: unknown): Promise<T> {
  const res = await fetch(path, {
    method,
    headers: {
      authorization: `Bearer ${getToken()}`,
      ...(body === undefined ? {} : { "content-type": "application/json" }),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  })
  const text = await res.text()
  let data: any = null
  try {
    data = text ? JSON.parse(text) : null
  } catch {
    data = text
  }
  if (!res.ok) throw new ApiError(res.status, data?.error ?? (typeof data === "string" && data) ?? res.statusText)
  // every route answers JSON: anything else (a dev server's index.html) is not oi
  if (typeof data !== "object" || data === null) throw new ApiError(502, `${path}: unexpected response (is this oi serve, and up to date?)`)
  return data as T
}

export const api = {
  /** `token`: whether the server asks for one. */
  health: () => request<{ ok: boolean; version: string; token?: boolean }>("GET", "/health"),
  sessions: () => request<{ sessions: SessionInfo[] }>("GET", "/session?limit=1000").then((r) => r.sessions),
  projects: () => request<ProjectList>("GET", "/project"),
  addProject: (path: string) => request<{ path: string }>("POST", "/project", { path }),
  removeProject: (path: string) => request<{ path: string }>("DELETE", "/project", { path }),
  /** Saves a file from this device on oi's machine; mention the path to attach it. */
  upload: async (file: File) => {
    const res = await fetch(`/upload?name=${encodeURIComponent(file.name)}`, {
      method: "POST",
      headers: { authorization: `Bearer ${getToken()}`, "content-type": "application/octet-stream" },
      body: file,
    })
    const data = await res.json().catch(() => null)
    if (!res.ok || !data?.path) throw new ApiError(res.status, data?.error ?? `upload failed (${res.status})`)
    return data as { path: string; name: string; size: number }
  },
  listDir: (path: string, files = false) =>
    request<DirListing>("GET", `/fs?path=${encodeURIComponent(path)}${files ? "&files=1" : ""}`),
  session: (id: string) => request<SessionDetail>("GET", `/session/${encodeURIComponent(id)}`),
  createSession: (cwd?: string) => request<{ id: string }>("POST", "/session", cwd ? { cwd } : {}),
  prompt: (id: string, text: string, opts: { model?: string; effort?: string; fast?: boolean; images?: ImageInput[] } = {}) =>
    request<{ session_id: string; model: string }>("POST", `/session/${encodeURIComponent(id)}/prompt`, {
      text,
      ...(opts.model ? { model: opts.model } : {}),
      ...(opts.effort ? { effort: opts.effort } : {}),
      ...(opts.fast !== undefined ? { fast: opts.fast } : {}),
      ...(opts.images?.length ? { images: opts.images } : {}),
    }),
  cancel: (id: string) => request<unknown>("POST", `/session/${encodeURIComponent(id)}/cancel`),
  rewind: (id: string, eventId: string, files = true) =>
    request<{ head: string; restored: string[]; conflicts: string[]; failed: string[] }>(
      "POST",
      `/session/${encodeURIComponent(id)}/rewind`,
      { event_id: eventId, files },
    ),
  checkpoint: (id: string) => request<unknown>("GET", `/session/${encodeURIComponent(id)}/checkpoint`),
  /** `effort` and `fast`: the configured defaults. */
  models: () => request<{ current: string; effort?: string; fast?: boolean; models: Model[] }>("GET", "/models"),
  commands: () => request<{ commands: Command[] }>("GET", "/commands").then((r) => r.commands),
  permissions: () => request<{ permissions: Update[] }>("GET", "/permission").then((r) => r.permissions.map((u) => ({ ...u, kind: "notice" }))),
  answer: (permissionId: string, decision: "allow" | "always" | "reject") =>
    request<unknown>("POST", `/permission/${encodeURIComponent(permissionId)}`, { decision }),
}

const KINDS = [
  "text",
  "thinking",
  "tool_call",
  "tool_result",
  "notice",
  "error",
  "turn_start",
  "turn_end",
  "agent_start",
  "agent_end",
  "agent_status",
  "title",
]

/**
 * Subscribes to every session's updates. EventSource reconnects on its own;
 * `onOpen` runs after each (re)connect so callers can catch up.
 */
export function subscribe(onUpdate: (u: Update) => void, onOpen: () => void, onError: () => void): () => void {
  const es = new EventSource(`/events?token=${encodeURIComponent(getToken())}`)
  for (const kind of KINDS) {
    es.addEventListener(kind, (e) => {
      try {
        onUpdate({ ...JSON.parse((e as MessageEvent).data), kind })
      } catch {
        // a malformed message: skip it
      }
    })
  }
  es.addEventListener("open", onOpen)
  es.addEventListener("error", onError)
  return () => es.close()
}
