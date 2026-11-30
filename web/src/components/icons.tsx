// Stroke icons drawn on a 24-unit grid; size and color come from CSS (.icon, .btn svg).

type P = { class?: string }

const svg = (d: string) => (p: P) => (
  <svg class={p.class ?? "icon"} viewBox="0 0 24 24" aria-hidden="true">
    <path d={d} />
  </svg>
)

export const PlusIcon = svg("M12 5v14M5 12h14")
export const SendIcon = svg("M12 19V5M5 12l7-7 7 7")
export const ChevronIcon = svg("m9 6 6 6-6 6")
export const DownIcon = svg("m6 9 6 6 6-6")
export const CloseIcon = svg("M18 6 6 18M6 6l12 12")
export const MenuIcon = svg("M4 7h16M4 12h16M4 17h16")
export const MoreIcon = svg("M5 12h.01M12 12h.01M19 12h.01")
export const RewindIcon = svg("M3 12a9 9 0 1 0 3-6.7L3 8M3 3v5h5")
export const ImageIcon = svg("M4 5h16v14H4zM4 15l4-4 5 5M14 14l2-2 4 4M15 9h.01")
export const DownloadIcon = svg("M12 4v11M7 10l5 5 5-5M5 20h14")
export const ArrowDownIcon = svg("M12 5v14M5 12l7 7 7-7")
export const FolderIcon = svg("M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z")
export const FolderPlusIcon = svg("M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2zM12 11v5M9.5 13.5h5")
export const UpIcon = svg("M9 14 4 9l5-5M4 9h10.5a5.5 5.5 0 0 1 0 11H11")
export const PenIcon = svg("M12 20h9M16.5 3.5a2.1 2.1 0 1 1 3 3L7 19l-4 1 1-4z")
export const CheckIcon = svg("M20 6 9 17l-5-5")
export const StarIcon = svg("m12 3 2.7 5.6 6.1.9-4.4 4.3 1 6.1L12 17l-5.4 2.9 1-6.1-4.4-4.3 6.1-.9z")
export const FileIcon = svg("M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8zM14 3v5h5")
export const PaperclipIcon = svg("m21 11-8.6 8.6a5 5 0 0 1-7-7l8.6-8.6a3.3 3.3 0 0 1 4.7 4.7l-8.6 8.6a1.7 1.7 0 0 1-2.4-2.4l7.9-7.9")
export const UploadIcon = svg("M12 15V4M7 9l5-5 5 5M5 15v3a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2v-3")
export const BoltIcon = svg("M13 2 4 14h7l-1 8 9-12h-7z")
export const SearchIcon = svg("m21 21-4.3-4.3M11 18a7 7 0 1 0 0-14 7 7 0 0 0 0 14")

export function StopIcon(p: P) {
  return (
    <svg class={p.class ?? "icon"} viewBox="0 0 24 24" aria-hidden="true">
      <rect x="6" y="6" width="12" height="12" fill="currentColor" stroke="none" />
    </svg>
  )
}

/** The oi mark: a ring, a monolith and a dot. */
export function Mark(p: P) {
  return (
    <svg class={p.class ?? "mark"} viewBox="0 58 142 142" aria-hidden="true">
      <circle cx="50" cy="150" r="36" fill="none" stroke="currentColor" stroke-width="28" />
      <rect x="114" y="100" width="28" height="100" fill="currentColor" />
      <circle class="mark-dot" cx="128" cy="72" r="14" />
    </svg>
  )
}
