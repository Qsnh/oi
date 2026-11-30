import { createServerFn } from "@tanstack/solid-start"
import { staticFunctionMiddleware } from "@tanstack/start-static-server-functions"

// The docs are the repository's docs/*.md. They are read and rendered on the
// server; at build time every result is prerendered and saved as static JSON,
// so the deployed site has no server.

export type DocPage = { slug: string; title: string; html: string; toc: { id: string; text: string }[] }

export const getDocsIndex = createServerFn({ method: "GET" })
  .middleware([staticFunctionMiddleware])
  .handler(async () => {
    const { listDocs } = await import("./markdown")
    return listDocs()
  })

export const getDoc = createServerFn({ method: "GET" })
  .middleware([staticFunctionMiddleware])
  .validator((slug: string) => slug)
  .handler(async ({ data: slug }) => {
    const { renderDoc } = await import("./markdown")
    return renderDoc(slug)
  })
