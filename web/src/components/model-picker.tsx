import { Combobox, ComboboxContent, ComboboxEmpty, ComboboxInput, ComboboxItem, ComboboxList, ComboboxTrigger } from "@ui-sdk/solid/combobox"
import { createMemo, createSignal, For, Show } from "solid-js"
import type { Model } from "../api"
import { chooseEffort, chooseFast, chooseModel, chosenEffort, chosenFast, chosenModel, clampEffort, state } from "../state"
import { BoltIcon, CheckIcon, DownIcon, SearchIcon, StarIcon } from "./icons"

// Favorite models, remembered in this browser.
function readFavorites(): string[] {
  try {
    const v = JSON.parse(localStorage.getItem("oi.favoriteModels") ?? "[]")
    return Array.isArray(v) ? v.filter((x) => typeof x === "string") : []
  } catch {
    return []
  }
}
const [favorites, setFavorites] = createSignal<string[]>(readFavorites())
function toggleFavorite(id: string) {
  setFavorites((f) => {
    const next = f.includes(id) ? f.filter((x) => x !== id) : [...f, id]
    try {
      localStorage.setItem("oi.favoriteModels", JSON.stringify(next))
    } catch {}
    return next
  })
}

const FAVORITES = "\u0000favorites"

// for providers the catalog knows only by id (subscriptions, local servers)
const PROVIDER_NAMES: Record<string, string> = {
  codex: "ChatGPT",
  grok: "Grok",
  ollama: "Ollama",
  lmstudio: "LM Studio",
}

/** A provider's full name: the catalog's, else a readable form of its id. */
export function providerName(id: string, fromServer?: string) {
  if (fromServer && fromServer !== id) return fromServer
  return PROVIDER_NAMES[id] ?? id.replace(/(^|[-_])(\w)/g, (_, sep, c) => (sep ? " " : "") + c.toUpperCase())
}

/**
 * The model for the next prompt: providers down the left (favorites first),
 * their models on the right; searching looks through every provider.
 */
export function ModelPicker(props: { sessionId: string }) {
  const [query, setQuery] = createSignal("")
  const [tab, setTab] = createSignal<string>("")
  const [button, setButton] = createSignal<HTMLButtonElement | null>(null)
  const value = () => chosenModel(props.sessionId)
  const current = () => state.models.find((m) => m.id === value())

  // providers with credentials first, keeping the server's order
  const providers = createMemo(() => {
    const seen = new Map<string, { id: string; name: string; connected: boolean }>()
    for (const m of state.models) {
      const p = seen.get(m.provider)
      if (p) p.connected ||= m.connected
      else seen.set(m.provider, { id: m.provider, name: providerName(m.provider, m.provider_name), connected: m.connected })
    }
    const all = [...seen.values()]
    return [...all.filter((p) => p.connected), ...all.filter((p) => !p.connected)]
  })
  const tabName = (id: string) => providers().find((p) => p.id === id)?.name ?? providerName(id)
  // rows name their provider where models of several providers mix
  const mixed = () => !!query().trim() || tab() === FAVORITES

  const matches = createMemo<Model[]>(() => {
    const q = query().trim().toLowerCase()
    if (q) {
      const hit = state.models.filter((m) => m.name.toLowerCase().includes(q) || m.id.toLowerCase().includes(q))
      return [...hit.filter((m) => m.connected), ...hit.filter((m) => !m.connected)].slice(0, 100)
    }
    if (tab() === FAVORITES) return favorites().flatMap((id) => state.models.filter((m) => m.id === id))
    return state.models.filter((m) => m.provider === tab())
  })

  // open on favorites when there are any, else on the current model's provider
  const openTab = () => setTab(favorites().length ? FAVORITES : current()?.provider || providers()[0]?.id || "")
  const nameOf = (id: string) => state.models.find((m) => m.id === id)?.name ?? id
  // effort and speed follow the chosen model (T3 Code shows them in the picker too)
  const currentModel = () => state.models.find((m) => m.id === value())
  const levels = () => {
    const e = currentModel()?.efforts
    return e === undefined || e === null ? ANY_EFFORT : e
  }
  const effort = () => (levels().length ? clampEffort(chosenEffort(props.sessionId), currentModel()?.efforts) : "")
  const fastOn = () => !!currentModel()?.fast && chosenFast(props.sessionId)
  // keep focus in the search field while using the rail
  const keepFocus = (e: MouseEvent) => e.preventDefault()

  return (
    <Combobox
      value={value() || null}
      onValueChange={(v) => {
        if (typeof v === "string" && v) chooseModel(props.sessionId, v)
      }}
      query={query()}
      onQueryChange={(q, d) => {
        // choosing an item writes its label: only typing searches
        if (d.reason === "input-change") setQuery(q)
      }}
      onOpenChange={(open) => {
        if (open) {
          setQuery("")
          openTab()
        }
      }}
      onOpenChangeComplete={(open) => !open && button()?.focus()}
      itemToLabel={nameOf}
      filter={false}
      autoHighlight="selected"
    >
      <ComboboxTrigger
        ref={setButton}
        class="btn model-btn"
        aria-label={`Model: ${value() ? nameOf(value()) : "none"}${effort() ? `, ${EFFORT_LABELS[effort()] ?? effort()} effort` : ""}${fastOn() ? ", fast" : ""}`}
        title={value()}
      >
        <span class="model-btn-name">{value() ? nameOf(value()) : "Model"}</span>
        <Show when={effort()}>
          <span class="model-btn-effort">{EFFORT_LABELS[effort()] ?? effort()}</span>
        </Show>
        <Show when={fastOn()}>
          <BoltIcon class="icon model-btn-fast" />
        </Show>
        <DownIcon />
      </ComboboxTrigger>
      <ComboboxContent class="popup model-popup" anchor={button()} side="top" align="start">
        <div class="model-body">
        <div class="model-rail" role="toolbar" aria-label="Providers" aria-orientation="vertical">
          <button
            type="button"
            class="model-tab"
            aria-pressed={!query() && tab() === FAVORITES ? "true" : "false"}
            title="Favorites"
            onMouseDown={keepFocus}
            onClick={() => {
              setQuery("")
              setTab(FAVORITES)
            }}
          >
            <StarIcon class="icon" />
            <span>Favorites</span>
          </button>
          <For each={providers()}>
            {(p) => (
              <button
                type="button"
                class={["model-tab", { "model-tab-off": !p.connected }]}
                aria-pressed={!query() && tab() === p.id ? "true" : "false"}
                title={p.connected ? p.name : `${p.name}: no credentials`}
                onMouseDown={keepFocus}
                onClick={() => {
                  setQuery("")
                  setTab(p.id)
                }}
              >
                <span>{p.name}</span>
              </button>
            )}
          </For>
        </div>
        <div class="model-main">
          <div class="popup-search">
            <SearchIcon />
            <ComboboxInput autofocus aria-label="Search models" placeholder="Search models…" />
          </div>
          {/* always one line, so searching doesn't move the list */}
          <p class="model-heading">{query().trim() ? "All providers" : tab() === FAVORITES ? "Favorites" : tabName(tab())}</p>
          <div class="model-scroll">
          <ComboboxList class="popup-list model-list">
            <For each={matches()}>
              {(m) => (
                <ComboboxItem class="popup-item model-row" value={m.id} label={m.name}>
                  <span class="model-name" title={m.id}>
                    {m.name}
                  </span>
                  <Show when={mixed()}>
                    <span class="popup-sub model-provider">{tabName(m.provider)}</span>
                  </Show>
                  <Show when={m.fast}>
                    <span title="Has fast mode" style={{ display: "inline-flex" }}>
                      <BoltIcon class="icon model-fast" />
                    </span>
                  </Show>
                  <Show when={m.id === value()}>
                    <CheckIcon class="icon model-check" />
                  </Show>
                  <Show when={!m.connected}>
                    <span class="model-badge" title={`${tabName(m.provider)} has no credentials: run oi login or set its API key`}>
                      no key
                    </span>
                  </Show>
                  <button
                    type="button"
                    class={["model-star", { on: favorites().includes(m.id) }]}
                    aria-label={favorites().includes(m.id) ? `Remove ${m.name} from favorites` : `Add ${m.name} to favorites`}
                    onMouseDown={keepFocus}
                    onPointerDown={(e) => e.stopPropagation()}
                    onClick={(e) => {
                      e.preventDefault()
                      e.stopPropagation()
                      toggleFavorite(m.id)
                    }}
                  >
                    <StarIcon class="icon" />
                  </button>
                </ComboboxItem>
              )}
            </For>
          </ComboboxList>
          <ComboboxEmpty class="popup-empty">
            {!query() && tab() === FAVORITES ? "Star a model to keep it here." : "No models match"}
          </ComboboxEmpty>
          </div>
        </div>
        {/* the chosen model's effort levels, beside its list (T3 Code's column) */}
        <div class="model-effort" role="radiogroup" aria-label="Effort">
          <p class="model-heading">Effort</p>
          <Show when={levels().length} fallback={<p class="model-effort-none">This model does not reason</p>}>
            <For each={levels()}>
              {(l) => (
                <button
                  type="button"
                  role="radio"
                  aria-checked={l === effort() ? "true" : "false"}
                  class="model-effort-row"
                  onMouseDown={keepFocus}
                  onClick={() => chooseEffort(props.sessionId, l)}
                >
                  <span>{EFFORT_LABELS[l] ?? l}</span>
                  <Show when={l === effort()}>
                    <CheckIcon class="icon model-check" />
                  </Show>
                </button>
              )}
            </For>
          </Show>
        </div>
        </div>
        <div class="model-foot">
          {/* phones: no room for the column, so the levels sit here */}
          <Show when={levels().length}>
            <div class="model-effort-chips" role="radiogroup" aria-label="Effort">
              <For each={levels()}>
                {(l) => (
                  <button
                    type="button"
                    role="radio"
                    aria-checked={l === effort() ? "true" : "false"}
                    class="segment"
                    onMouseDown={keepFocus}
                    onClick={() => chooseEffort(props.sessionId, l)}
                  >
                    {EFFORT_SHORT[l] ?? l}
                  </button>
                )}
              </For>
            </div>
          </Show>
          <Show
            when={currentModel()?.fast}
            fallback={<span class="model-foot-note">{currentModel() ? "Standard speed only" : ""}</span>}
          >
            <div class="segments" role="radiogroup" aria-label="Speed">
              <button
                type="button"
                role="radio"
                aria-checked={!fastOn() ? "true" : "false"}
                class="segment"
                onMouseDown={keepFocus}
                onClick={() => chooseFast(props.sessionId, false)}
              >
                Standard
              </button>
              <button
                type="button"
                role="radio"
                aria-checked={fastOn() ? "true" : "false"}
                class="segment"
                title="Faster output at premium pricing (about 2×)"
                onMouseDown={keepFocus}
                onClick={() => chooseFast(props.sessionId, true)}
              >
                <BoltIcon class="icon" /> Fast
              </button>
            </div>
          </Show>
        </div>
      </ComboboxContent>
    </Combobox>
  )
}

const EFFORT_LABELS: Record<string, string> = {
  none: "None",
  minimal: "Minimal",
  low: "Low",
  medium: "Medium",
  high: "High",
  xhigh: "Extra high",
  max: "Max",
}
const EFFORT_SHORT: Record<string, string> = { none: "None", minimal: "Min", low: "Low", medium: "Med", high: "High", xhigh: "XHigh", max: "Max" }
const ANY_EFFORT = ["low", "medium", "high", "xhigh", "max"]
