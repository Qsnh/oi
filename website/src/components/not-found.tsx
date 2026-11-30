import { Link } from "@tanstack/solid-router"

export function NotFound() {
  return (
    <main class="lost">
      <p class="label">Error</p>
      <h1>404</h1>
      <p>Nothing at this address.</p>
      <Link to="/" class="back">
        Back to oi
      </Link>
    </main>
  )
}
