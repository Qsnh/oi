import { createFileRoute } from "@tanstack/solid-router"
import { NotFound } from "~/components/not-found"

// Prerendered to /404.html, which Cloudflare serves for unknown paths.
export const Route = createFileRoute("/404")({ component: NotFound })
