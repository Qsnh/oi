import { Command, CommandInput, CommandItem, CommandList } from "@ui-sdk/solid/command"
import { Dialog, DialogBackdrop, DialogContent, DialogDescription, DialogTitle } from "@ui-sdk/solid/dialog"
import { createEffect, createMemo, createSignal, For, Show } from "solid-js"
import { api, type DirListing } from "../api"
import { addProject, newSession, state } from "../state"
import { FileIcon, FolderIcon, FolderPlusIcon, PaperclipIcon, UpIcon } from "./icons"

/**
 * One picker for the page, browsing the machine oi serve runs on:
 *   - folder: adds a project (Add project);
 *   - file: hands a path to `onPick` (attaching a file to a message).
 */
interface Request {
  mode: "folder" | "file"
  /** Where browsing starts (a directory, written with a trailing "/"). */
  start: string
  onPick: (path: string) => void | Promise<boolean>
}

const [request, setRequest] = createSignal<Request | null>(null)
const [query, setQuery] = createSignal("")
const [highlight, setHighlight] = createSignal<string | null>(null)

function open(r: Request) {
  setQuery(r.start)
  setHighlight(null)
  setRequest(r)
}

/** ~ for the home directory, so paths stay short. */
function tilde(path: string): string {
  const home = state.home
  if (home && (path === home || path.startsWith(home + "/"))) return "~" + path.slice(home.length)
  return path
}

function asDir(path: string): string {
  return path.endsWith("/") || path.endsWith("\\") ? path : path + "/"
}

export function openFolderPicker() {
  open({
    mode: "folder",
    start: "~/",
    onPick: async (path) => {
      if (!(await addProject(path))) return false
      newSession()
      return true
    },
  })
}

/** Picks a file (or folder) under `cwd`; `onPick` gets its absolute path. */
export function openFilePicker(cwd: string, onPick: (path: string) => void) {
  open({ mode: "file", start: asDir(tilde(cwd || "~")), onPick })
}

/** Splits typed text into the directory to list and the name being typed in it. */
function splitPath(text: string): { dir: string; partial: string } {
  const i = Math.max(text.lastIndexOf("/"), text.lastIndexOf("\\"))
  if (i < 0) return { dir: text === "~" ? "~/" : "", partial: text === "~" ? "" : text }
  return { dir: text.slice(0, i + 1), partial: text.slice(i + 1) }
}

function commonPrefix(names: string[]): string {
  if (!names.length) return ""
  let p = names[0]
  for (const n of names) while (!n.toLowerCase().startsWith(p.toLowerCase())) p = p.slice(0, -1)
  return p
}

interface Entry {
  name: string
  dir: boolean
}

/**
 * The field is the path: text after the last "/" filters that folder, Tab
 * or a click opens a folder, Enter takes what is typed (or the highlighted
 * file), Ctrl+Enter takes the highlighted entry.
 */
export function PathPicker() {
  const [listing, setListing] = createSignal<DirListing | null>(null)
  const [error, setError] = createSignal("")
  const [loading, setLoading] = createSignal(false)
  const [busy, setBusy] = createSignal(false)
  const mode = () => request()?.mode ?? "folder"
  const parts = createMemo(() => splitPath(query()))

  // list the folder the text points into
  let seq = 0
  createEffect(
    () => (request() ? { dir: parts().dir, files: mode() === "file" } : null),
    (want) => {
      if (!want) return
      if (!want.dir) {
        setListing(null)
        setError("Type an absolute path, or start with ~/")
        return
      }
      const mine = ++seq
      setLoading(true)
      api.listDir(want.dir, want.files).then(
        (l) => {
          if (mine !== seq) return
          setListing(l)
          setError("")
          setLoading(false)
        },
        (e) => {
          if (mine !== seq) return
          setListing(null)
          setError(e instanceof Error ? e.message : String(e))
          setLoading(false)
        },
      )
    },
  )

  const matches = createMemo<Entry[]>(() => {
    const l = listing()
    if (!l) return []
    const p = parts().partial.toLowerCase()
    const hidden = p.startsWith(".")
    const keep = (n: string) => (hidden || !n.startsWith(".")) && n.toLowerCase().startsWith(p)
    const dirs = l.dirs.filter(keep).map((name) => ({ name, dir: true }))
    const files = (l.files ?? []).filter(keep).map((name) => ({ name, dir: false }))
    return [...dirs, ...files].slice(0, 500)
  })
  const canGoUp = () => !!listing()?.parent && !parts().partial
  const entry = (name: string | null) => (name ? matches().find((e) => e.name === name) : undefined)

  /** Opens a folder by name ("..": up one). */
  const enter = (name: string) => {
    const l = listing()
    if (name === "..") {
      if (l?.parent) setQuery(asDir(tilde(l.parent)))
      return
    }
    setQuery(parts().dir + name + "/")
  }

  const take = async (path: string) => {
    const r = request()
    const p = path.trim()
    if (!r || !p || busy()) return
    setBusy(true)
    // hand back an absolute path: ~ is only a display shortcut here
    const abs = state.home && (p === "~" || p.startsWith("~/")) ? state.home + p.slice(1) : p
    const ok = await r.onPick(abs.length > 1 ? abs.replace(/[\\/]+$/, "") : abs)
    setBusy(false)
    if (ok !== false) setRequest(null)
  }

  /** A click or Enter on an entry: folders open, files are taken. */
  const choose = (name: string) => {
    const e = entry(name)
    if (name === ".." || e?.dir) enter(name)
    else if (e) take(parts().dir + name)
  }

  const onKeyDown = (e: KeyboardEvent) => {
    if (e.key === "Tab" && !e.shiftKey) {
      e.preventDefault()
      const h = highlight()
      const m = matches()
      const target = entry(h) ?? (m.length === 1 ? m[0] : undefined)
      if (h === "..") return enter("..")
      if (target) return target.dir ? enter(target.name) : setQuery(parts().dir + target.name)
      const prefix = commonPrefix(m.map((x) => x.name))
      if (prefix.length > parts().partial.length) setQuery(parts().dir + prefix)
    } else if (e.key === "Enter") {
      const h = highlight()
      if (e.ctrlKey || e.metaKey) {
        e.preventDefault()
        take(h && h !== ".." ? parts().dir + h : query())
      } else if (!h) {
        e.preventDefault()
        take(query())
      }
      // otherwise the highlighted entry runs (onAction)
    }
  }

  return (
    <Dialog
      open={!!request()}
      onOpenChange={(o) => {
        if (!o) setRequest(null)
      }}
      onOpenChangeComplete={(o) => {
        if (o) return
        setListing(null)
      }}
    >
      <DialogBackdrop class="backdrop" />
      <DialogContent class="dialog picker">
        <DialogTitle class="visually-hidden">{mode() === "file" ? "Attach file" : "Add project"}</DialogTitle>
        <DialogDescription class="visually-hidden">
          Type a path on the machine oi serve runs on. Tab opens a folder, Enter takes the typed path, Control+Enter takes the
          highlighted entry.
        </DialogDescription>
        <Command
          query={query()}
          onQueryChange={(q) => setQuery(q)}
          value={highlight()}
          onValueChange={(v) => setHighlight(v)}
          filter={false}
          autoHighlight={false}
          onAction={(v) => choose(v)}
        >
          <div class="picker-input">
            <Show when={mode() === "file"} fallback={<FolderPlusIcon class="icon" />}>
              <PaperclipIcon class="icon" />
            </Show>
            <CommandInput
              aria-label={mode() === "file" ? "File path" : "Folder path"}
              placeholder={mode() === "file" ? "Path of the file to attach" : "Enter project path (e.g. ~/projects/my-app)"}
              spellcheck={false}
              autocomplete="off"
              onKeyDown={onKeyDown}
            />
            <button type="button" class="btn btn-solid" disabled={!query().trim() || busy()} onClick={() => take(query())}>
              {mode() === "file" ? "Attach" : "Add"}
            </button>
          </div>
          <CommandList class="picker-list">
            <Show when={canGoUp()}>
              <CommandItem class="popup-item" value="..">
                <UpIcon class="icon" /> <span>..</span>
              </CommandItem>
            </Show>
            <For each={matches()}>
              {(e) => (
                <CommandItem class="popup-item" value={e.name}>
                  <Show when={e.dir} fallback={<FileIcon class="icon" />}>
                    <FolderIcon class="icon" />
                  </Show>
                  <span class="picker-name">{e.dir ? e.name + "/" : e.name}</span>
                </CommandItem>
              )}
            </For>
          </CommandList>
          <p class="picker-status">
            <Show
              when={error()}
              fallback={loading() ? "Loading…" : matches().length === 0 && listing() ? (mode() === "file" ? "Nothing here." : "No folders here. Enter adds this path.") : ""}
            >
              {error()}
            </Show>
          </p>
        </Command>
        <div class="picker-foot">
          <span>
            <kbd>Tab</kbd> {mode() === "file" ? "complete" : "open folder"}
          </span>
          <span>
            <kbd>Enter</kbd> {mode() === "file" ? "open folder / attach file" : "add typed path"}
          </span>
          <span>
            <kbd>Ctrl Enter</kbd> {mode() === "file" ? "attach highlighted" : "add highlighted"}
          </span>
          <span>
            <kbd>Esc</kbd> close
          </span>
        </div>
      </DialogContent>
    </Dialog>
  )
}
