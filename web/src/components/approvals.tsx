import { For, Show } from "solid-js"
import { answerPermission, type Permission } from "../state"
import { Diff } from "./messages"

/** Requests to run a tool, waiting for an answer: this session's and its sub-agents'. */
export function Approvals(props: { items: Permission[] }) {
  return (
    <Show when={props.items.length}>
      <section class="approvals" aria-label="Approvals">
        <For each={props.items}>{(p) => <Approval p={p} />}</For>
      </section>
    </Show>
  )
}

function Approval(props: { p: Permission }) {
  return (
    <div class="approval" role="alertdialog" aria-label={`Allow ${props.p.tool}?`}>
      <div class="approval-head">
        <span class="tool-name">{props.p.tool}</span>
        <p>
          <Show when={props.p.agent}>
            <span class="label">{props.p.agent} · </span>
          </Show>
          {props.p.summary}
        </p>
      </div>
      <Show when={props.p.diff}>
        <Diff text={props.p.diff} />
      </Show>
      <Show when={!props.p.diff && props.p.command}>
        <pre class="code">{props.p.command}</pre>
      </Show>
      <div class="approval-actions">
        <span class="hint">
          <Show when={props.p.rules.length} fallback="Allow once, or reject to have the agent try another way.">
            Always saves: {props.p.rules.join(", ")}
          </Show>
        </span>
        <button class="btn" onClick={() => answerPermission(props.p.id, "reject")}>
          Reject
        </button>
        <Show when={props.p.rules.length}>
          <button class="btn" onClick={() => answerPermission(props.p.id, "always")}>
            Always allow
          </button>
        </Show>
        <button class="btn btn-solid" onClick={() => answerPermission(props.p.id, "allow")}>
          Allow
        </button>
      </div>
    </div>
  )
}
