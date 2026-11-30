import { createRouter } from "@tanstack/solid-router"
import { routeTree } from "./routeTree.gen"
import { NotFound } from "./components/not-found"

export function getRouter() {
  return createRouter({
    routeTree,
    defaultPreload: "intent",
    // Everything is prerendered and never changes while the page is open.
    defaultStaleTime: Infinity,
    defaultNotFoundComponent: NotFound,
    scrollRestoration: true,
  })
}
