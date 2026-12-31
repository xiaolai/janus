# Janus

Standalone Swift 6 macOS multi-agent TCC permission broker communicating over `AF_UNIX` `SOCK_STREAM` with kernel-verified peer authentication (`LOCAL_PEERTOKEN`).

- `JanusHost.app` — signed `LSUIElement` SwiftUI menu-bar host application and `SMAppService` LaunchAgent, including opt-in Full Disk Access (`Privacy_AllFiles`), Keychain-locked TOTP step-up enrollment, and the SIP-safe read-only TCC Orphan Cleaner.
- `janus` — thin CLI client (`health`, `capabilities`, `call`, `allowlist`, `tcc`, `elevate`, `doctor`, `version`), linking zero UI/TCC/SQLite frameworks.
- `janus-mcp` — strict JSON-RPC 2.0 MCP stdio adapter, linking zero UI/TCC/SQLite frameworks.
- `janus-launcher` — separate Class-2 `posix_spawn` allowlist wrapper (`check`, `list`, `run`), linking zero UI/TCC/SQLite frameworks.

## Install & Quick Start

```bash
brew install --cask xiaolai/tap/janus
janus --help
janus allowlist init
janus doctor
```

## Step-Up Elevation & TCC Orphan Cleaner (v0.4.0)

- **Optional Full Disk Access:** Promptless `Privacy_AllFiles` check (`JanusHost` → *Permissions* → *Full Disk Access (Optional)*) unlocks SIP-safe `SQLITE_OPEN_READONLY` inspection of user and system `TCC.db` files (`janus tcc inspect` / `janus tcc orphans`).
- **TOTP Step-Up Leases:** Enroll RFC 6238 SHA-1 TOTP in `JanusHost` → *Step-Up Auth*, grant short-lived 60–900s leases (`janus elevate grant|status|revoke`), and authorize single-target bundle-ID resets (`janus tcc reset`).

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
