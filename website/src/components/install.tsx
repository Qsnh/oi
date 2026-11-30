import { Tabs, TabsIndicator, TabsList, TabsPanel, TabsTab } from "@ui-sdk/solid/tabs"
import { For } from "solid-js"
import { CopyButton } from "./copy-button"

const RELEASE = "https://github.com/egoist/oi/releases/latest/download"

const methods = [
  { value: "unix", label: "macOS / Linux", command: `curl -fsSL ${RELEASE}/install.sh | sh` },
  { value: "windows", label: "Windows", command: `irm ${RELEASE}/install.ps1 | iex` },
]

export function Install() {
  return (
    <Tabs defaultValue="unix" class="install">
      <div class="install-head">
        <span class="label">Install</span>
        <TabsList aria-label="Install method" class="tabs-list">
          <For each={methods}>{(m) => <TabsTab value={m.value}>{m.label}</TabsTab>}</For>
          <TabsIndicator />
        </TabsList>
      </div>
      <For each={methods}>
        {(m) => (
          <TabsPanel value={m.value} class="install-line">
            <code>
              {/* Allow line breaks only after slashes and spaces, never inside a word. */}
              <For each={m.command.split(/(?<=\/)/)}>
                {(part) => (
                  <>
                    {part}
                    <wbr />
                  </>
                )}
              </For>
            </code>
            <CopyButton text={m.command} />
          </TabsPanel>
        )}
      </For>
    </Tabs>
  )
}
