import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/solid/collapsible"
import { Menu, MenuContent, MenuItem, MenuTrigger } from "@ui-sdk/solid/menu"
import { createMemo, For, Match, Show, Switch } from "solid-js"
import { renderMarkdown } from "../markdown"
import { navigate } from "../state"
import type { AssistantItem, Item, NoteItem, ToolItem, TurnItem, UserItem } from "../timeline"
import { ChevronIcon, MoreIcon } from "./icons"

export function TimelineItem(props: { item: Item; onEdit: (item: UserItem) => void }) {
  return (
    <Switch>
      <Match when={props.item.type === "user" && (props.item as UserItem)}>
        {(it) => <UserMessage item={it()} onEdit={props.onEdit} />}
      </Match>
      <Match when={props.item.type === "assistant" && (props.item as AssistantItem)}>
        {(it) => <AssistantMessage item={it()} />}
      </Match>
      <Match when={props.item.type === "tool" && (props.item as ToolItem)}>{(it) => <ToolCall item={it()} />}</Match>
      <Match when={props.item.type === "note" && (props.item as NoteItem)}>
        {(it) => <p class={["note", { error: it().tone === "error" }]}>{it().text}</p>}
      </Match>
      <Match when={props.item.type === "turn" && (props.item as TurnItem)}>{(it) => <TurnFoot item={it()} />}</Match>
    </Switch>
  )
}

function UserMessage(props: { item: UserItem; onEdit: (item: UserItem) => void }) {
  return (
    <div class={["msg-user", { steer: !!props.item.steer }]}>
      {props.item.text}
      <Show when={props.item.images > 0}>
        <span class="label" style={{ display: "block", "margin-top": "0.4rem" }}>
          {props.item.images} image{props.item.images === 1 ? "" : "s"}
        </span>
      </Show>
      <Show when={!props.item.steer && props.item.parentId}>
        <div class="msg-actions">
          <Menu
            onAction={(value) => {
              if (value === "edit") props.onEdit(props.item)
              else if (value === "copy") navigator.clipboard?.writeText(props.item.text)
            }}
          >
            <MenuTrigger class="btn btn-icon" aria-label="Message actions">
              <MoreIcon />
            </MenuTrigger>
            <MenuContent class="popup" side="bottom" align="end">
              <MenuItem class="popup-item" value="edit">
                Edit from here…
              </MenuItem>
              <MenuItem class="popup-item" value="copy">
                Copy text
              </MenuItem>
            </MenuContent>
          </Menu>
        </div>
      </Show>
    </div>
  )
}

function AssistantMessage(props: { item: AssistantItem }) {
  const html = createMemo(() => renderMarkdown(props.item.text))
  return (
    <div class="msg-assistant">
      <Show when={props.item.thinking}>
        <Collapsible class="fold fold-thinking">
          <CollapsibleTrigger class="fold-trigger">
            <ChevronIcon class="icon chev" />
            <span class="label">{props.item.open && !props.item.text ? "Thinking…" : "Thought"}</span>
          </CollapsibleTrigger>
          <CollapsiblePanel class="fold-panel">
            <div class="thinking-text">{props.item.thinking}</div>
          </CollapsiblePanel>
        </Collapsible>
      </Show>
      <Show when={props.item.text}>
        <div class={["prose", { caret: !!props.item.open }]} innerHTML={html()} />
      </Show>
    </div>
  )
}

/** A unified diff with its lines colored. */
export function Diff(props: { text: string }) {
  const lines = () => props.text.replace(/\n$/, "").split("\n")
  return (
    <pre class="code">
      <For each={lines()}>
        {(line) => (
          <span
            class={[
              "diff-line",
              {
                "diff-add": line.startsWith("+") && !line.startsWith("+++"),
                "diff-del": line.startsWith("-") && !line.startsWith("---"),
                "diff-hunk": line.startsWith("@@"),
              },
            ]}
          >
            {line || " "}
          </span>
        )}
      </For>
    </pre>
  )
}

function toolInput(item: ToolItem): { label: string; text: string; diff?: boolean } | null {
  const i = item.input ?? {}
  switch (item.name) {
    case "bash":
      return { label: "command", text: i.command ?? "" }
    case "write":
      return { label: i.path ?? "content", text: i.content ?? "" }
    case "edit": {
      const old = String(i.old_string ?? "")
        .split("\n")
        .map((l) => `-${l}`)
      const neu = String(i.new_string ?? "")
        .split("\n")
        .map((l) => `+${l}`)
      return { label: i.path ?? "edit", text: [...old, ...neu].join("\n"), diff: true }
    }
    case "codemode":
      return { label: "code", text: i.code ?? "" }
    case "agent":
      return { label: "task", text: i.task ?? i.message ?? "" }
    case "read":
    case "glob":
    case "grep":
    case "web_fetch":
    case "web_search":
      return null
    default:
      return Object.keys(i).length ? { label: "input", text: JSON.stringify(i, null, 2) } : null
  }
}

function ToolCall(props: { item: ToolItem }) {
  const input = createMemo(() => toolInput(props.item))
  const status = () => (!props.item.done ? "running" : props.item.isError ? "error" : "")
  return (
    <Collapsible class="fold">
      <CollapsibleTrigger class="fold-trigger">
        <ChevronIcon class="icon chev" />
        <span class="tool-name">{props.item.name}</span>
        <span class="tool-title">{props.item.title}</span>
        <Show when={status()}>
          <span class={["tool-status", { error: props.item.isError }]}>
            <Show when={!props.item.done} fallback={status()}>
              <span class="dot dot-busy" style={{ display: "inline-block" }} />
            </Show>
          </span>
        </Show>
      </CollapsibleTrigger>
      <Show when={props.item.activity && !props.item.done}>
        <p class="tool-activity">{props.item.activity}</p>
      </Show>
      <CollapsiblePanel class="fold-panel">
        <div class="tool-body">
          <Show when={input()}>
            {(inp) => (
              <div class="tool-section">
                <span class="label">{inp().label}</span>
                <Show when={inp().diff} fallback={<pre class="code">{inp().text}</pre>}>
                  <Diff text={inp().text} />
                </Show>
              </div>
            )}
          </Show>
          <div class="tool-section">
            <span class="label">{props.item.done ? (props.item.isError ? "error" : "result") : "running"}</span>
            <pre class={["code", { error: !!props.item.isError }]}>{props.item.output ?? "…"}</pre>
          </div>
          <Show when={props.item.child}>
            {(child) => (
              <div class="tool-section" style={{ padding: "0.4rem 0.75rem" }}>
                <a
                  href={`/s/${encodeURIComponent(child())}`}
                  class="label"
                  style={{ "text-decoration": "underline" }}
                  onClick={(e) => {
                    e.preventDefault()
                    navigate(`/s/${encodeURIComponent(child())}`)
                  }}
                >
                  Open the sub-agent's session
                </a>
              </div>
            )}
          </Show>
        </div>
      </CollapsiblePanel>
    </Collapsible>
  )
}

const fmt = new Intl.NumberFormat(undefined, { notation: "compact", maximumFractionDigits: 1 })

function TurnFoot(props: { item: TurnItem }) {
  const reason = () => {
    const r = props.item.stopReason
    return r && r !== "end_turn" && r !== "tool_use" ? r.replace(/_/g, " ") : ""
  }
  return (
    <Show when={props.item.tokensIn || props.item.tokensOut || reason()}>
      <div class="turn-foot">
        <Show when={reason()}>
          <span class="stop-reason">{reason()}</span>
        </Show>
        <Show when={props.item.tokensIn}>
          <span>{fmt.format(props.item.tokensIn)} in</span>
        </Show>
        <Show when={props.item.tokensOut}>
          <span>{fmt.format(props.item.tokensOut)} out</span>
        </Show>
        <Show when={props.item.costUsd}>
          <span>${props.item.costUsd!.toFixed(4)}</span>
        </Show>
      </div>
    </Show>
  )
}
