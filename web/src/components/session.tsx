import { Menu, MenuContent, MenuItem, MenuTrigger } from "@ui-sdk/solid/menu"
import {
  ScrollArea,
  ScrollAreaContent,
  ScrollAreaScrollbar,
  ScrollAreaScrollToEnd,
  ScrollAreaThumb,
  ScrollAreaViewport,
} from "@ui-sdk/solid/scroll-area"
import { createMemo, createSignal, For, Show } from "solid-js"
import {
  cancelTurn,
  dismissBanner,
  downloadCheckpoint,
  loadSession,
  rewindTo,
  sendPrompt,
  setDraft,
  state,
} from "../state"
import type { UserItem } from "../timeline"
import { Approvals } from "./approvals"
import { Composer } from "./composer"
import { RewindDialog } from "./dialogs"
import { ArrowDownIcon, CloseIcon, MenuIcon, MoreIcon } from "./icons"
import { TimelineItem } from "./messages"

export function Banner() {
  return (
    <Show when={state.banner}>
      <div class="banner" role="alert">
        <p>{state.banner}</p>
        <button class="btn btn-icon" style={{ height: "1.5rem", width: "1.5rem", border: 0 }} aria-label="Dismiss" onClick={dismissBanner}>
          <CloseIcon />
        </button>
      </div>
    </Show>
  )
}

export function SessionView(props: { id: string; onMenu: () => void }) {
  const cur = () => (state.current?.id === props.id ? state.current : null)
  const running = () => !!state.running[props.id]
  const approvals = createMemo(() => state.permissions.filter((p) => p.rootId === props.id))
  const lastIsLive = () => {
    const items = cur()?.items ?? []
    const last = items[items.length - 1]
    return last && ((last.type === "assistant" && last.open) || (last.type === "tool" && !last.done))
  }

  const [editing, setEditing] = createSignal<UserItem | null>(null)

  return (
    <>
      <header class="topbar">
        <button class="btn btn-icon menu-toggle" aria-label="Sessions" onClick={() => props.onMenu()}>
          <MenuIcon />
        </button>
        <div class="topbar-title">
          <h1>{cur()?.title || (cur()?.loading ? "" : "Untitled")}</h1>
          <p>{cur()?.cwd}</p>
        </div>
        <Menu
          onAction={(value) => {
            if (value === "export") downloadCheckpoint(props.id)
            else if (value === "reload") loadSession(props.id)
          }}
        >
          <MenuTrigger class="btn btn-icon" aria-label="Session actions">
            <MoreIcon />
          </MenuTrigger>
          <MenuContent class="popup" side="bottom" align="end">
            <MenuItem class="popup-item" value="export">
              Export checkpoint
            </MenuItem>
            <MenuItem class="popup-item" value="reload">
              Reload
            </MenuItem>
          </MenuContent>
        </Menu>
      </header>
      <Banner />
      <ScrollArea class="timeline" stickToEnd>
        <ScrollAreaViewport role="log" aria-label="Conversation" aria-busy={running() ? "true" : "false"}>
          <ScrollAreaContent>
            <div class="column">
              <Show when={cur()?.error}>
                <p class="note error">{cur()!.error}</p>
              </Show>
              <Show when={cur() && !cur()!.loading && !cur()!.error && cur()!.items.length === 0}>
                <p class="note">Nothing here yet. Send the first message below.</p>
              </Show>
              <For each={cur()?.items ?? []} keyed={(it) => it.id}>
                {(item) => <TimelineItem item={item()} onEdit={setEditing} />}
              </For>
              <Show when={running() && !lastIsLive()}>
                <div class="working">
                  <span class="dot dot-busy" /> working
                </div>
              </Show>
            </div>
          </ScrollAreaContent>
        </ScrollAreaViewport>
        <ScrollAreaScrollbar>
          <ScrollAreaThumb />
        </ScrollAreaScrollbar>
        <ScrollAreaScrollToEnd class="btn btn-icon scroll-end" aria-label="Scroll to the latest">
          <ArrowDownIcon />
        </ScrollAreaScrollToEnd>
      </ScrollArea>
      <div class="composer-wrap">
        <Approvals items={approvals()} />
        <Composer
          cwd={cur()?.cwd ?? ""}
          sessionId={props.id}
          running={running()}
          onSend={(text, images) => sendPrompt(props.id, text, images)}
          onStop={() => cancelTurn(props.id)}
        />
      </div>
      <RewindDialog
        open={!!editing()}
        onOpenChange={(o) => !o && setEditing(null)}
        onConfirm={async (files) => {
          const item = editing()
          if (!item?.parentId) return
          if (await rewindTo(props.id, item.parentId, files)) setDraft(item.text)
        }}
      />
    </>
  )
}
