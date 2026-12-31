# Janus

**Janus** is a Swift macOS multi-agent TCC permission broker (`Janus.app`) with thin CLI and MCP stdio adapters communicating over local XPC.

It gives multiple interchangeable AI agents a single stable, user-authorized macOS host identity, explicit policy enforcement, structured JSON error codes, and bounded timeouts so unattended queues fail fast instead of hanging on unanswered permission prompts.

## v1 Scope

- Operations: `capabilities.list` and `test_window.title` (fixed synthetic test window only; read-only).
- Transport: local XPC with code-signing requirements between adapters and `Janus.app`.
- Preflight: non-prompting permission checks; interactive grants occur only in `Janus.app` Settings.
- Failure model: structured JSON errors, 5-second deadline, no silent direct-execution fallback when offline.
- Logging: metadata-only audit trail (no window titles, screenshots, env vars, or raw arguments).

Architecture decision docs live in the sibling [`../dev-docs/`](../dev-docs/) repository (start with [`../dev-docs/JANUS_ARCHITECTURE_DECISION_2026-12-31.md`](../dev-docs/JANUS_ARCHITECTURE_DECISION_2026-12-31.md)).
