import { createEffect, createSignal, Match, onSettled, Show, Switch } from "solid-js"
import { setToken } from "./api"
import { Mark } from "./components/icons"
import { Home } from "./components/home"
import { SessionView } from "./components/session"
import { Sidebar } from "./components/sidebar"
import { PathPicker } from "./components/path-picker"
import { connect, pathname, routeSession, setState, state } from "./state"

export function App() {
  onSettled(() => {
    connect()
  })

  return (
    <Switch>
      <Match when={state.auth === "checking"}>
        <div class="gate" aria-busy="true">
          <span class="app-icon app-icon-lg">
            <Mark />
          </span>
        </div>
      </Match>
      <Match when={state.auth === "needed"}>
        <TokenGate />
      </Match>
      <Match when={state.auth === "ok"}>
        <Shell />
      </Match>
    </Switch>
  )
}

function Shell() {
  const sessionId = () => routeSession(pathname())
  const [navOpen, setNavOpen] = createSignal(false)

  // a link chosen on a phone closes the drawer
  createEffect(
    () => pathname(),
    () => {
      setNavOpen(false)
    },
  )

  return (
    <div class="shell">
      <PathPicker />
      <Sidebar open={navOpen()} onClose={() => setNavOpen(false)} />
      <main class="main">
        <Show when={sessionId()} fallback={<Home onMenu={() => setNavOpen(true)} />}>
          {(id) => <SessionView id={id()} onMenu={() => setNavOpen(true)} />}
        </Show>
      </main>
    </div>
  )
}

function TokenGate() {
  const [value, setValue] = createSignal("")
  return (
    <div class="gate">
      <form
        class="card"
        onSubmit={(e) => {
          e.preventDefault()
          const token = value().trim()
          if (!token) return
          setToken(token)
          setState((s) => {
            s.auth = "checking"
          })
          connect()
        }}
      >
        <h1>
          <span class="app-icon">
            <Mark />
          </span>
          oi
        </h1>
        <p>
          Open the link <code>oi serve --web</code> printed, or paste the token from it (also in <code>serve.json</code> in
          oi's data directory). The token changes each time the server starts unless <code>OI_SERVE_TOKEN</code> is set.
        </p>
        <div class="field">
          <label for="token">Token</label>
          <input
            id="token"
            class="input"
            autocomplete="off"
            spellcheck={false}
            value={value()}
            onInput={(e) => setValue(e.currentTarget.value)}
          />
        </div>
        <div class="dialog-actions">
          <button type="submit" class="btn btn-solid" disabled={!value().trim()}>
            Connect
          </button>
        </div>
      </form>
    </div>
  )
}
