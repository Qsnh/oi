import {
  Combobox,
  ComboboxContent,
  ComboboxEmpty,
  ComboboxInput,
  ComboboxItem,
  ComboboxList,
  ComboboxTrigger,
} from "@ui-sdk/solid/combobox"
import { createMemo, createSignal, For, Show } from "solid-js"
import { chooseProject, homeProject, startSession, state } from "../state"
import { Composer } from "./composer"
import { openFolderPicker } from "./path-picker"
import { DownIcon, FolderIcon, FolderPlusIcon, MenuIcon, SearchIcon } from "./icons"
import { Banner } from "./session"

const ADD = "\u0000add"

function baseName(p: string) {
  return p.split(/[\\/]/).filter(Boolean).pop() ?? p
}

/** The home page: a new session's first message, in the project chosen above the composer. */
export function Home(props: { onMenu: () => void }) {
  return (
    <>
      <header class="topbar">
        <button class="btn btn-icon menu-toggle" aria-label="Sessions" onClick={() => props.onMenu()}>
          <MenuIcon />
        </button>
        <div class="topbar-title">
          <h1>New session</h1>
          <p>{homeProject()}</p>
        </div>
      </header>
      <Banner />
      <div class="draft">
        <div class="glow" aria-hidden="true" />
        <div class="draft-inner">
          <h2 class="hero-title">
            What should we build in <ProjectPicker />?
          </h2>
          <Show when={state.models.length === 0}>
            <p class="hero-sub">
              No provider has credentials yet: run <code class="mono">oi</code> and use /provider, or <code class="mono">oi login</code>.
            </p>
          </Show>
          <Composer sessionId="" cwd={homeProject()} running={false} onSend={(text, images) => startSession(text, images)} />
        </div>
      </div>
    </>
  )
}

/** Switches the project for the next session; ends with "Add project…". */
function ProjectPicker() {
  const [query, setQuery] = createSignal("")
  const [button, setButton] = createSignal<HTMLButtonElement | null>(null)
  // oi serve's own directory is always a choice
  const options = createMemo(() => {
    const list = state.projects.map((p) => ({ path: p.path, name: p.name || baseName(p.path) }))
    if (state.defaultCwd && !list.some((p) => p.path === state.defaultCwd)) list.push({ path: state.defaultCwd, name: baseName(state.defaultCwd) })
    return list
  })
  const matches = createMemo(() => {
    const q = query().trim().toLowerCase()
    return q ? options().filter((p) => p.name.toLowerCase().includes(q) || p.path.toLowerCase().includes(q)) : options()
  })
  const nameOf = (path: string) => options().find((p) => p.path === path)?.name ?? baseName(path)

  return (
    <Combobox
      value={homeProject() || null}
      onValueChange={(v, d) => {
        if (v === ADD) {
          d.cancel()
          openFolderPicker()
        } else if (typeof v === "string" && v) chooseProject(v)
      }}
      query={query()}
      onQueryChange={(q, d) => {
        if (d.reason === "input-change") setQuery(q)
      }}
      onOpenChange={(o) => o && setQuery("")}
      onOpenChangeComplete={(o) => !o && button()?.focus()}
      itemToLabel={(v) => (v === ADD ? "Add project…" : nameOf(String(v)))}
      filter={false}
      autoHighlight="selected"
    >
      <ComboboxTrigger ref={setButton} class="project-pick" aria-label="Project" title={homeProject()}>
        <span>{homeProject() ? nameOf(homeProject()) : "choose a project"}</span>
        <DownIcon />
      </ComboboxTrigger>
      <ComboboxContent class="popup project-popup" anchor={button()} side="bottom" align="center">
        <div class="popup-search">
          <SearchIcon />
          <ComboboxInput autofocus aria-label="Search projects" placeholder="Search projects…" />
        </div>
        <ComboboxEmpty class="popup-empty">No projects match</ComboboxEmpty>
        <ComboboxList class="popup-list">
          <For each={matches()}>
            {(p) => (
              <ComboboxItem class="popup-item project-option" value={p.path} label={p.name}>
                <FolderIcon class="icon" />
                <span class="project-option-text">
                  <span>{p.name}</span>
                  <span class="popup-sub">{p.path}</span>
                </span>
              </ComboboxItem>
            )}
          </For>
          <ComboboxItem class="popup-item project-add" value={ADD} label="Add project…">
            <FolderPlusIcon class="icon" /> Add project…
          </ComboboxItem>
        </ComboboxList>
      </ComboboxContent>
    </Combobox>
  )
}
