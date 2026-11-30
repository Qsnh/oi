// The oi mark: a heavy ring, a monolith, and one red dot.
// Drawn as geometry rather than set in a font so the proportions are exact.

export function Mark(props: { class?: string; title?: string }) {
  return (
    <svg
      class={props.class}
      viewBox="0 58 142 142"
      role={props.title ? "img" : undefined}
      aria-label={props.title}
      aria-hidden={props.title ? undefined : "true"}
    >
      <circle class="mark-o" cx="50" cy="150" r="36" fill="none" stroke="currentColor" stroke-width="28" />
      <rect class="mark-i" x="114" y="100" width="28" height="100" fill="currentColor" />
      <circle class="mark-dot" cx="128" cy="72" r="14" />
    </svg>
  )
}
