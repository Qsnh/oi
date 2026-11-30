import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/solid/collapsible"
import { Menu, MenuContent, MenuItem, MenuTrigger } from "@ui-sdk/solid/menu"
import { createMemo, createSignal, For, Show } from "solid-js"
import type { Project, SessionInfo } from "../api"
import { navigate, newSession, pathname, removeProject, routeSession, state } from "../state"
import { openFolderPicker } from "./path-picker"
import { ChevronIcon, FolderPlusIcon, Mark, MoreIcon, PenIcon } from "./icons"

export function relativeTime(ns: number): string {
  const s = Math.max(0, (Date.now() - ns / 1e6) / 1000)
  if (s < 60) return "now"
  if (s < 3600) return `${Math.floor(s / 60)}m`
  if (s < 86400) return `${Math.floor(s / 3600)}h`
  if (s < 86400 * 30) return `${Math.floor(s / 86400)}d`
  return new Date(ns / 1e6).toLocaleDateString(undefined, { month: "short", day: "numeric" })
}

/** Sessions shown per project before "Show more". */
const PREVIEW = 6

// Collapsed projects, remembered in this browser.
function readCollapsed(): Record<string, boolean> {
  try {
    return JSON.parse(localStorage.getItem("oi.collapsed") ?? "{}")
  } catch {
    return {}
  }
}
const [collapsed, setCollapsed] = createSignal<Record<string, boolean>>(readCollapsed())
function setProjectOpen(path: string, open: boolean) {
  setCollapsed((c) => {
    const next = { ...c }
    if (open) delete next[path]
    else next[path] = true
    try {
      localStorage.setItem("oi.collapsed", JSON.stringify(next))
    } catch {}
    return next
  })
}

export function Sidebar(props: { open: boolean; onClose: () => void }) {
  const groups = createMemo(() => {
    const byCwd = new Map<string, SessionInfo[]>()
    for (const s of state.sessions) {
      const list = byCwd.get(s.cwd)
      if (list) list.push(s)
      else byCwd.set(s.cwd, [s])
    }
    return state.projects.map((p) => ({ project: p, sessions: byCwd.get(p.path) ?? [] }))
  })

  return (
    <>
      <Show when={props.open}>
        <div class="backdrop" style={{ "z-index": 19 }} onClick={() => props.onClose()} />
      </Show>
      <nav class="sidebar" data-open={props.open ? "" : undefined} aria-label="Sessions">
        <div class="sidebar-head">
          <a
            href="/"
            class="brand"
            onClick={(e) => {
              e.preventDefault()
              navigate("/")
            }}
          >
            <span class="app-icon">
              <Mark />
            </span>
            oi
          </a>
        </div>
        <div class="sidebar-actions">
          <button class="btn sidebar-new" onClick={() => newSession()}>
            <PenIcon /> New session
          </button>
        </div>
        <div class="session-list">
          <div class="section-head">
            <span class="label">Projects</span>
            <button class="btn btn-icon btn-quiet" aria-label="Add project" title="Add project" onClick={openFolderPicker}>
              <FolderPlusIcon />
            </button>
          </div>
          <For
            each={groups()}
            keyed={(g) => g.project.path}
            fallback={
              <p class="note sidebar-empty">
                No projects yet.{" "}
                <button class="link" onClick={openFolderPicker}>
                  Add a project
                </button>
              </p>
            }
          >
            {(g) => <ProjectGroup project={g().project} sessions={g().sessions} />}
          </For>
        </div>
        <div class="sidebar-foot">
          <span class={["dot", state.live ? "dot-ok" : "dot-off"]} />
          <span class="label">{state.live ? "connected" : "reconnecting"}</span>
          <Show when={state.open}>
            <span
              class="label no-token"
              title="oi serve runs without a token: any program or user on this machine can use it to run commands as you. Start it with --token to require one."
            >
              no token
            </span>
          </Show>
          <span class="label" style={{ "margin-left": "auto" }}>
            {state.version}
          </span>
        </div>
      </nav>
    </>
  )
}

function ProjectGroup(props: { project: Project; sessions: SessionInfo[] }) {
  const current = () => routeSession(pathname())
  const [showAll, setShowAll] = createSignal(false)
  const open = () => !collapsed()[props.project.path]
  const needsApproval = () => state.permissions.some((p) => props.sessions.some((s) => s.id === p.rootId))
  // the open session stays visible past the preview
  const visible = createMemo(() => {
    if (showAll() || props.sessions.length <= PREVIEW) return props.sessions
    const head = props.sessions.slice(0, PREVIEW)
    const active = props.sessions.find((s) => s.id === current())
    return active && !head.includes(active) ? [...head, active] : head
  })
  const hidden = () => props.sessions.length - PREVIEW

  return (
    <Collapsible class="project" open={open()} onOpenChange={(o) => setProjectOpen(props.project.path, o)}>
      <div class="project-row">
        <CollapsibleTrigger class="project-trigger" title={props.project.path}>
          <ChevronIcon class="icon chev" />
          <span class="project-name">{props.project.name || props.project.path}</span>
          <Show when={!open() && needsApproval()}>
            <span class="dot dot-warn" title="Waiting for approval" />
          </Show>
          <Show when={!open() && props.sessions.length}>
            <span class="project-count">{props.sessions.length}</span>
          </Show>
        </CollapsibleTrigger>
        <div class="project-actions">
          <button
            class="btn btn-icon btn-quiet"
            aria-label={`New session in ${props.project.name}`}
            title={`New session in ${props.project.name}`}
            onClick={() => newSession(props.project.path)}
          >
            <PenIcon />
          </button>
          <Menu
            onAction={(value) => {
              if (value === "new") newSession(props.project.path)
              else if (value === "copy") navigator.clipboard?.writeText(props.project.path)
              else if (value === "remove") removeProject(props.project.path)
            }}
          >
            <MenuTrigger class="btn btn-icon btn-quiet" aria-label={`${props.project.name} actions`}>
              <MoreIcon />
            </MenuTrigger>
            <MenuContent class="popup" side="bottom" align="start">
              <MenuItem class="popup-item" value="new">
                New session
              </MenuItem>
              <MenuItem class="popup-item" value="copy">
                Copy path
              </MenuItem>
              <MenuItem class="popup-item popup-danger" value="remove">
                Remove from list
              </MenuItem>
            </MenuContent>
          </Menu>
        </div>
      </div>
      <CollapsiblePanel class="fold-panel">
        <div class="project-sessions">
          <For each={visible()} fallback={<p class="project-empty">No sessions</p>}>
            {(s) => <SessionLink session={s} active={current() === s.id} />}
          </For>
          <Show when={props.sessions.length > PREVIEW}>
            <button class="show-more" onClick={() => setShowAll((v) => !v)}>
              {showAll() ? "Show less" : `Show ${hidden()} more`}
            </button>
          </Show>
        </div>
      </CollapsiblePanel>
    </Collapsible>
  )
}

function SessionLink(props: { session: SessionInfo; active: boolean }) {
  const needsApproval = () => state.permissions.some((p) => p.rootId === props.session.id)
  const href = () => `/s/${encodeURIComponent(props.session.id)}`
  return (
    <a
      href={href()}
      class="session-link"
      aria-current={props.active ? "page" : undefined}
      onClick={(e) => {
        if (e.metaKey || e.ctrlKey || e.shiftKey) return
        e.preventDefault()
        navigate(href())
      }}
    >
      <span class="session-title">{props.session.title || "Untitled"}</span>
      <Show
        when={needsApproval()}
        fallback={
          <Show when={state.running[props.session.id]} fallback={<span class="session-time">{relativeTime(props.session.created_ns)}</span>}>
            <span class="dot dot-busy" title="Running" />
          </Show>
        }
      >
        <span class="dot dot-warn" title="Waiting for approval" />
      </Show>
    </a>
  )
}
