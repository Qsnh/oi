import { gzipSync } from "node:zlib"
import { readFileSync, writeFileSync } from "node:fs"
import { resolve } from "node:path"
import { defineConfig, type Plugin } from "vite"
import solid from "@solidjs/vite-plugin"
import tailwindcss from "@tailwindcss/vite"

// The API routes `oi serve` answers; the dev server forwards them.
const api = ["/health", "/session", "/events", "/commands", "/models", "/project", "/fs", "/upload", "/permission", "/checkpoint", "/openapi.json"]
const target = process.env.OI_SERVE_URL ?? "http://127.0.0.1:4096"

export default defineConfig({
  server: {
    port: 5173,
    proxy: Object.fromEntries(api.map((p) => [p, { target, changeOrigin: true }])),
  },
  // ui-sdk: keep the core out of pre-bundling so the app and @ui-sdk/solid share one copy.
  optimizeDeps: { exclude: ["@ui-sdk/core"] },
  build: {
    // one file: oi embeds it in the binary
    assetsInlineLimit: () => true,
    cssCodeSplit: false,
    modulePreload: false,
    chunkSizeWarningLimit: 2000,
    rolldownOptions: { output: { codeSplitting: false } },
  },
  plugins: [tailwindcss(), solid(), singleFile()],
})

/** Inlines the script and stylesheet into index.html, then writes index.html.gz. */
function singleFile(): Plugin {
  let outDir = "dist"
  return {
    name: "oi-single-file",
    apply: "build",
    enforce: "post",
    configResolved(config) {
      outDir = resolve(config.root, config.build.outDir)
    },
    generateBundle(_, bundle) {
      const page = bundle["index.html"]
      if (!page || page.type !== "asset") return
      let html = String(page.source)
      for (const [name, file] of Object.entries(bundle)) {
        if (file.type === "chunk" && file.isEntry) {
          const tag = new RegExp(`<script[^>]*src="[^"]*${escape(name)}"[^>]*></script>`)
          // keep "</script" inside the code from ending the element
          const code = file.code.replace(/<\/script/gi, "<\\/script")
          html = html.replace(tag, () => `<script type="module">${code}</script>`)
          delete bundle[name]
        } else if (file.type === "asset" && name.endsWith(".css")) {
          const tag = new RegExp(`<link[^>]*href="[^"]*${escape(name)}"[^>]*>`)
          html = html.replace(tag, () => `<style>${String(file.source)}</style>`)
          delete bundle[name]
        }
      }
      page.source = html
    },
    closeBundle() {
      const path = resolve(outDir, "index.html")
      writeFileSync(`${path}.gz`, gzipSync(readFileSync(path), { level: 9 }))
    },
  }
}

function escape(s: string) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
}
