import { Link, Outlet, createFileRoute, useParams } from "@tanstack/solid-router"
import { Drawer, DrawerBackdrop, DrawerContent, DrawerTitle, DrawerTrigger } from "@ui-sdk/solid/drawer"
import { For, Show, createMemo, createSignal } from "solid-js"
import { getDocsIndex } from "~/server/docs"
import { site } from "~/site"

export const Route = createFileRoute("/docs")({
  loader: () => getDocsIndex(),
  component: DocsLayout,
})

const pad = (n: number) => String(n).padStart(2, "0")

function DocsLayout() {
  const pages = Route.useLoaderData()
  const params = useParams({ strict: false })
  const index = createMemo(() => pages().findIndex((p) => p.slug === params().slug))
  const current = () => pages()[index()]
  const prev = () => pages()[index() - 1]
  const next = () => pages()[index() + 1]
  const [open, setOpen] = createSignal(false)

  const Nav = (props: { onNavigate?: () => void }) => (
    <ol class="toc">
      <For each={pages()}>
        {(p, i) => (
          <li>
            <Link to="/docs/$slug" params={{ slug: p.slug }} onClick={() => props.onNavigate?.()}>
              <span class="toc-num">{pad(i() + 1)}</span>
              {p.title}
            </Link>
          </li>
        )}
      </For>
    </ol>
  )

  return (
    <main class="wrap docs">
      <aside class="docs-aside">
        <p class="label mb-4">Docs</p>
        <Nav />
        <a href={`${site.repo}/tree/main/docs`} class="label mt-8 block hover:text-(--ink)">
          Edit on GitHub
        </a>
      </aside>

      {/* Phones: the current page in a slim bar; the contents open in a sheet. */}
      <Drawer open={open()} onOpenChange={setOpen}>
        <DrawerTrigger class="docs-bar">
          <span class="label">
            {pad(index() + 1)} / {pad(pages().length)}
          </span>
          <span class="docs-bar-title">{current()?.title}</span>
          <span class="docs-bar-icon" aria-hidden="true" />
        </DrawerTrigger>
        <DrawerBackdrop class="sheet-backdrop" />
        <DrawerContent class="sheet" initialFocus="content">
          <div class="sheet-grip" aria-hidden="true" />
          <DrawerTitle class="label sheet-title">Docs</DrawerTitle>
          <nav class="sheet-scroll">
            <Nav onNavigate={() => setOpen(false)} />
          </nav>
        </DrawerContent>
      </Drawer>

      <div class="min-w-0">
        <Outlet />
        <nav class="pager" aria-label="Pages">
          <Show when={prev()} fallback={<span />}>
            {(p) => (
              <Link to="/docs/$slug" params={{ slug: p().slug }} class="pager-prev">
                <span class="label">Previous</span>
                {p().title}
              </Link>
            )}
          </Show>
          <Show when={next()}>
            {(p) => (
              <Link to="/docs/$slug" params={{ slug: p().slug }} class="pager-next">
                <span class="label">Next</span>
                {p().title}
              </Link>
            )}
          </Show>
        </nav>
      </div>
    </main>
  )
}
