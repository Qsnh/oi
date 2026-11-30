# Development

## Build

oi needs only Zig 0.17.1 (`mise install`). SQLite and quickjs-ng are vendored and compiled by Zig, so there is no C toolchain to set up.

```sh
zig build                       # debug build: zig-out/bin/oi
zig build -Doptimize=small      # release build
zig build lib                   # libharness and oi.h
zig build test                  # unit tests
zig build e2e                   # end-to-end tests (offline, no API key)
```

Cross-compile with `-Dtarget`, such as `x86_64-windows-gnu`, `aarch64-macos` or `aarch64-linux-musl`. `-Dversion=1.2.3` stamps a version.

## Testing

The end-to-end suite also needs `python3`, `curl`, `sqlite3` and a C compiler. It runs against a scripted mock provider (`OI_MOCK_SCRIPT`, with requests recorded to `OI_MOCK_RECORD`), a local stand-in for all four LLM APIs, fake MCP servers, and the terminal UI driven through a pty.

A mock script line with `"agent": "<profile>"` answers that sub-agent, and `"delay_ms"` delays the response, so parallel sub-agents finish in a known order.

## Releases

Push a `v*` tag. `.github/workflows/release.yml` runs the tests, cross-compiles every platform, smoke-tests each one natively, and publishes the binaries, `checksums.txt` and `latest.json`. The install scripts are served by the website (`website/public/install.sh`, `website/public/install.ps1`) and updated with it. Tags with a `-` suffix are prereleases, which the updater ignores.
