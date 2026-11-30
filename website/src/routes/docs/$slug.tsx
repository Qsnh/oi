import { createFileRoute, notFound, useRouter } from "@tanstack/solid-router"
import { For, Show, createEffect, createSignal } from "solid-js"
import { getDoc } from "~/server/docs"
import { site } from "~/site"

export const Route = createFileRoute("/docs/$slug")({
  loader: async ({ params }) => {
    const page = await getDoc({ data: params.slug })
    if (!page) throw notFound()
    return page
  },
  head: ({ loaderData, params }) => {
    const title = `${loaderData?.title ?? "Docs"} · oi`
    return {
      meta: [
        { title },
        { property: "og:title", content: title },
        { name: "twitter:title", content: title },
        { property: "og:url", content: `${site.url}/docs/${params.slug}` },
      ],
    }
  },
  component: DocPage,
})

function DocPage() {
  const page = Route.useLoaderData()
  const router = useRouter()
  const [active, setActive] = createSignal("")

  // The page body is HTML, so its links are plain anchors: send in-site ones
  // through the router instead of reloading the page.
  const followLink = (e: MouseEvent) => {
    const a = (e.target as Element).closest("a")
    const href = a?.getAttribute("href")
    if (!href?.startsWith("/") || a!.target || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return
    e.preventDefault()
    router.navigate({ href })
  }

  // Track the section being read, per page.
  createEffect(
    () => page().toc,
    (toc) => {
      setActive(toc[0]?.id ?? "")
      const observer = new IntersectionObserver(
        (entries) => {
          const visible = entries.find((e) => e.isIntersecting)
          if (visible) setActive(visible.target.id)
        },
        { rootMargin: "-72px 0px -70% 0px" },
      )
      for (const t of toc) {
        const el = document.getElementById(t.id)
        if (el) observer.observe(el)
      }
      return () => observer.disconnect()
    },
  )

  return (
    <div class="doc">
      <article class="min-w-0">
        <h1 class="docs-title">{page().title}</h1>
        <div class="prose" innerHTML={page().html} onClick={followLink} />
      </article>
      <Show when={page().toc.length > 1}>
        <nav class="doc-toc" aria-label="On this page">
          <p class="label mb-4">On this page</p>
          <ul class="toc">
            <For each={page().toc}>
              {(t) => (
                <li>
                  <a href={`#${t.id}`} data-active={active() === t.id ? "" : undefined}>
                    {t.text}
                  </a>
                </li>
              )}
            </For>
          </ul>
        </nav>
      </Show>
    </div>
  )
}
