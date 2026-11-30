/// <reference types="vite/client" />
import { HeadContent, Link, Scripts, createRootRoute, useRouterState } from "@tanstack/solid-router"
import type { JSX } from "@solidjs/web"
import { Mark } from "~/components/mark"
import { NotFound } from "~/components/not-found"
import { site } from "~/site"
import appCss from "~/styles/app.css?url"

export const Route = createRootRoute({
  head: () => ({
    meta: [
      { name: "viewport", content: "width=device-width, initial-scale=1" },
      { title: site.title },
      { name: "description", content: site.description },
      { name: "theme-color", content: "#e9e6de" },
      { property: "og:type", content: "website" },
      { property: "og:site_name", content: site.name },
      { property: "og:url", content: site.url },
      { property: "og:title", content: site.title },
      { property: "og:description", content: site.description },
      { property: "og:image", content: site.image },
      { property: "og:image:width", content: "1200" },
      { property: "og:image:height", content: "630" },
      { property: "og:image:alt", content: "oi: any model, one tiny binary" },
      { name: "twitter:card", content: "summary_large_image" },
      { name: "twitter:title", content: site.title },
      { name: "twitter:description", content: site.description },
      { name: "twitter:image", content: site.image },
    ],
    links: [
      { rel: "stylesheet", href: appCss },
      { rel: "icon", type: "image/svg+xml", href: "/favicon.svg" },
    ],
  }),
  notFoundComponent: NotFound,
  shellComponent: RootDocument,
})

function RootDocument(props: { children: JSX.Element }) {
  return (
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <HeadContent />
      </head>
      <body>
        <Header />
        {props.children}
        <Scripts />
      </body>
    </html>
  )
}

function Header() {
  const inDocs = useRouterState({ select: (s) => s.location.pathname.startsWith("/docs") })
  return (
    <header class="bar">
      <Link to="/" class="bar-brand" aria-label="oi home">
        <Mark class="bar-mark" />
      </Link>
      <nav>
        <Link to="/docs/$slug" params={{ slug: "getting-started" }} class={inDocs() ? "is-active" : undefined}>
          Docs
        </Link>
        <a href={site.repo}>GitHub</a>
      </nav>
    </header>
  )
}
