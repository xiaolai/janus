# Janus

Standalone Swift 6 macOS multi-agent TCC permission broker communicating over `AF_UNIX` `SOCK_STREAM` with kernel-verified peer authentication (`LOCAL_PEERTOKEN`).

- `JanusHost.app` — signed `LSUIElement` SwiftUI menu-bar host application and `SMAppService` LaunchAgent.
- `janus` — thin CLI client (`health`, `capabilities`, `call`, `allowlist`, `doctor`, `version`), linking zero UI/TCC frameworks.
- `janus-mcp` — strict JSON-RPC 2.0 MCP stdio adapter, linking zero UI/TCC frameworks.
- `janus-launcher` — separate Class-2 `posix_spawn` allowlist wrapper (`check`, `list`, `run`), linking zero UI/TCC frameworks.

## Install & Quick Start

```bash
brew install --cask xiaolai/tap/janus
janus --help
janus allowlist init
janus doctor
```

## MCP Client Configuration

```json
{
  "mcpServers": {
    "janus": {
      "command": "/opt/homebrew/bin/janus-mcp"
    }
  }
}
```

## Build & Verify

```bash
./scripts/verify.sh
JANUS_SIGN_IDENTITY="Developer ID Application: <NAME>" ./Packaging/scripts/build-app.sh
```

## License

ISC — see [LICENSE](LICENSE).
