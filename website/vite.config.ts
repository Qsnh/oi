import { defineConfig } from "vite"
import { tanstackStart } from "@tanstack/solid-start/plugin/vite"
import solid from "@solidjs/vite-plugin"
import tailwindcss from "@tailwindcss/vite"

export default defineConfig({
  server: { port: 3000 },
  resolve: { tsconfigPaths: true },
  // ui-sdk: keep the core out of pre-bundling so the app and @ui-sdk/solid share one copy.
  optimizeDeps: { exclude: ["@ui-sdk/core"] },
  plugins: [
    tailwindcss(),
    tanstackStart({
      // The whole site is static: every page is rendered at build time, found by
      // crawling links from /, and the docs' server functions are saved as JSON.
      prerender: {
        enabled: true,
        crawlLinks: true,
        autoSubfolderIndex: false,
        failOnError: true,
        // /docs only redirects; public/_redirects handles it on Cloudflare.
        filter: ({ path }) => path !== "/docs",
      },
      pages: [{ path: "/404", prerender: { enabled: true, outputPath: "/404.html" } }],
    }),
    solid({ ssr: true }),
  ],
})
