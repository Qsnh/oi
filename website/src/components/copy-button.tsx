import { createSignal, onCleanup } from "solid-js"

export function CopyButton(props: { text: string }) {
  const [copied, setCopied] = createSignal(false)
  let timer: ReturnType<typeof setTimeout> | undefined
  onCleanup(() => clearTimeout(timer))

  const copy = async () => {
    await navigator.clipboard.writeText(props.text)
    setCopied(true)
    clearTimeout(timer)
    timer = setTimeout(() => setCopied(false), 1400)
  }

  return (
    <button
      type="button"
      class="copy"
      aria-label={copied() ? "Copied" : "Copy command"}
      data-copied={copied() ? "" : undefined}
      onClick={copy}
    >
      {copied() ? (
        <svg viewBox="0 0 16 16" aria-hidden="true">
          <path d="m3.5 8.5 3 3 6-7" />
        </svg>
      ) : (
        <svg viewBox="0 0 16 16" aria-hidden="true">
          <rect x="5" y="5" width="8.5" height="8.5" rx="1.5" />
          <path d="M10.5 2.5h-6a2 2 0 0 0-2 2v6" />
        </svg>
      )}
    </button>
  )
}
