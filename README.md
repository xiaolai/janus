# Janus (`v0.2.0`)

**Janus** is a standalone, zero-external-dependency **Swift 6** macOS multi-agent TCC permission broker (`JanusHost.app`) with thin signed CLI (`janus`), MCP stdio (`janus-mcp`), and Class-2 companion launcher (`janus-launcher`) adapters communicating over `AF_UNIX` `SOCK_STREAM` with kernel-verified peer authentication.

It gives interchangeable AI agents a single stable, user-authorized macOS host identity, explicit default-deny policy enforcement, structured JSON error codes, and bounded timeouts so unattended queues fail fast instead of hanging on unanswered permission prompts.

## Architecture (`v0.2.0`)

- **Layer 1 — Pure Policy & Protocol:** `JanusProtocol`, `JanusPolicy` (zero GUI/TCC imports; Rattle T2 proved with 1,504/1,504 Swift differential replay; constant-time SHA-256 `AttributionTokenStore`).
- **Layer 2 — Transport & Peer Auth:** `JanusTransport` (`AF_UNIX` `SOCK_STREAM`, `0700`/`0600` permissions, `SCM_RIGHTS`, `LOCAL_PEERTOKEN` → `audit_token_t` → Developer ID + Bundle ID allowlist).
- **Layer 3 — Host Pipeline & Capabilities:** `JanusHostCore`, `JanusCapabilityIdentity`, `JanusCapabilityAX` (`test_window.title`, bounded `ax.tree`), `JanusCapabilityCapture` (warm `ScreenCaptureKit` / `SCScreenshotManager`), `JanusCapabilityAppleEvents` (`apple_events.query`), `JanusCapabilityWorkspace` (`workspace.read`, `workspace.write`), `JanusCapabilityInput` (dual-fenced `input.send`), and `JanusLauncherCore`.
- **Layer 4 — Apps & Thin Adapters:**
  - `JanusHost.app` (`JanusHostApp`) — pure SwiftUI `LSUIElement` host app with `SMAppService` CLI (`--agent-status`, `--register-agent`, `--unregister-agent`) and embedded `Contents/Library/LaunchAgents/com.lixiaolai.janus.host.plist`.
  - `janus` (`JanusCLI`) — stdout JSON-only (`health`, `capabilities`, `call`, `doctor`, `version`), supports `--attribution-token-env`, fail-closed (`HOST_UNAVAILABLE`, exit `12`), links zero `AppKit`/`ApplicationServices`/`ScreenCaptureKit`.
  - `janus-mcp` (`JanusMCP`) — strict JSON-RPC 2.0 MCP stdio adapter (`ListTools`, `CallTool`), links zero privileged frameworks.
  - `janus-launcher` (`JanusLauncher`) — standalone signed Class-2 `posix_spawn` companion (`com.lixiaolai.janus.launcher`) with `0600` allowlist, SHA-256 binary verification, and `--launchd-mode` parent-PID verification, linking zero privileged frameworks.
  - `JanusTestTargetApp` — controllable native window fixture for headless/remote acceptance harnesses.

## Verification & Packaging

- **Verify gate:** `./scripts/verify.sh` (Single-SoT `VERSION` check, `swift test`, `scripts/mutant_check.py`, release build, `otool -L` privilege-boundary check across `janus`/`janus-mcp`/`janus-launcher`, static hygiene scan).
- **Release build:** `JANUS_SIGN_IDENTITY="Developer ID Application: <NAME>" ./Packaging/scripts/build-app.sh`
- **Acceptance & CI:** `Packaging/scripts/acceptance-mini.sh`, `Packaging/scripts/acceptance-gui-launchd.sh`, `Packaging/scripts/tart-ci.sh`, `Packaging/scripts/check-mdm-sck.sh`, `Packaging/scripts/rollback.sh`.

Architecture decision docs, formal proof receipts, live test receipts, and the 40-item feature ledger live in the sibling [`../dev-docs/`](../dev-docs/) repository (start with [`../dev-docs/JANUS_FEATURE_LEDGER.md`](../dev-docs/JANUS_FEATURE_LEDGER.md)).
