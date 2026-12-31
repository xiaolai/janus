# Changelog

All notable changes to **Janus** are documented in this file.

## [0.2.0] - 2026-12-31

Phase C expansion and packaging hardening release of **Janus**.

### Added
- **Single-SoT versioning (`VERSION`):** Unified `VERSION`, `JanusVersion.current`, `Packaging/Info.plist`, and `Packaging/scripts/build-app.sh` (verified by `scripts/verify.sh`).
- **`JAN-C01` — Scoped Attribution Tokens (`AttributionTokenStore`, `--attribution-token-env`):** Constant-time SHA-256 bearer-token verification in `JanusPolicy` / `JanusHostRuntime` recording `attributionId` in JSONL audit logs without ever persisting raw tokens.
- **`JAN-C02` — Bounded Apple Events (`JanusCapabilityAppleEvents`):** Promptless `AEDeterminePermissionToAutomateTarget` preflight + fixed read-only `OSAKit` query templates (`apple_events.query`: `running_state`, `frontmost_window_count`, `document_count`) with bounded TTL LRU cache.
- **`JAN-C03` — Scoped Workspace File Operations (`JanusCapabilityWorkspace`):** Headless-safe `workspace.read` and atomic `workspace.write` (`realpath` root canonicalization, `openat(..., O_NOFOLLOW)`, `256 KiB` cap, symlink rejection).
- **`JAN-C04` — Standalone Class-2 Launcher (`JanusLauncherCore`, `janus-launcher`):** Separate signed binary (`com.lixiaolai.janus.launcher`) with `0600` allowlist, SHA-256 executable verification, sanitized env, `posix_spawn` + timeout reaper, `--launchd-mode` parent-PID verification, and `Packaging/launchd/com.lixiaolai.janus.launcher.plist` template.
- **`JAN-C05` — Dual-Fenced Synthetic Input (`JanusCapabilityInput`):** `input.send` (`click`, `key`, surrogate-safe UTF-16 `text`) gated by per-target `allowSyntheticInput` and `--enable-synthetic-input` or `kern.hv_vmm_present == 1`, with promptless `CGPreflightPostEventAccess`.

### Changed & Hardened
- **`Packaging/scripts/check-mdm-sck.sh`:** Scoped `pppc_installed` strictly to `Services["Accessibility"]` for `com.lixiaolai.janus.host` and `sck_bypass_installed` strictly to `PayloadType == "com.apple.applicationaccess"`.
- **`Packaging/scripts/build-app.sh`:** Stages, signs (`--identifier "com.lixiaolai.janus.launcher"`), verifies, and enforces the `otool -L` forbidden-framework check on `janus-launcher` alongside `janus` and `janus-mcp`.
- **`Packaging/scripts/tart-ci.sh`:** Caps peer-check frame length (`<= 1_048_576`), stages `janus-launcher`, and adds live macOS VM Phase C checks (`sm_service_lifecycle`, `attribution_token`, `apple_events_preflight`, `workspace_fs`, `janus_launcher`, `synthetic_input`) to the redacted JSON receipt.

## [0.1.0] - 2026-12-31

Initial standalone release of **Janus**, a zero-external-dependency Swift 6 macOS multi-agent TCC permission broker.

### Added
- **4-layer modular Swift 6 architecture (`Package.swift`):**
  - `JanusProtocol` — 4-byte big-endian length-prefixed JSON wire protocol (`1 MiB` control cap), 15 canonical structured error codes, and strict socket-path validation (refuses `/tmp`, symlinks, and `>=104`-byte `sun_path`).
  - `JanusPolicy` — default-deny allowlist loader (`0600` mode, owner & symlink checks), per-PID admission gate (`maxInFlight = 1` → `TARGET_BUSY`), exponential `kAXErrorCannotComplete` circuit breaker (`TARGET_DEGRADED`), and metadata-only JSONL audit log & redactor (fail-closed `audit_write_failed`, `10 MiB` rotation).
  - `JanusTransport` — concurrent `AF_UNIX` `SOCK_STREAM` server (`0700` dir, `0600` socket) with dedicated control lane (`health`, `capabilities.list`), `SCM_RIGHTS` FD passing, and kernel-verified peer auth (`LOCAL_PEERTOKEN` → `audit_token_t` → `SecCodeCopyGuestWithAttributes` → Developer ID OIDs + Team ID + explicit Bundle ID allowlist).
  - `JanusHostCore` — fixed execution pipeline (`Auth → Validate → Policy → Session/TCC Preflight → Admission/CB → Execute → Late-Result Discard → Audit → Reply`) with per-PID serial worker queues isolating blocking Mach/AX calls from Swift's cooperative pool.
  - `JanusCapabilityIdentity` — `binarySHA256`, `launchGeneration`, and unambiguous PID fencing.
  - `JanusCapabilityAX` — promptless `AXIsProcessTrustedWithOptions([prompt: false])`, Aqua lock/presence probe, bounded `AXUIElementSetMessagingTimeout`, `test_window.title`, and depth/node-capped `ax.tree`.
  - `JanusCapabilityCapture` — warm `ScreenCaptureKit` / `SCScreenshotManager` capture with `SCM_RIGHTS` PNG FD handoff and structured non-hang error mapping.
- **Standalone executables & fixture:**
  - `JanusHost.app` (`JanusHostApp`) — pure SwiftUI `LSUIElement` host app with `SMAppService` CLI (`--agent-status`, `--register-agent`, `--unregister-agent`) and embedded `Contents/Library/LaunchAgents/com.lixiaolai.janus.host.plist` (`BundleProgram`).
  - `janus` (`JanusCLI`) — thin signed CLI (`health`, `capabilities`, `call`, `doctor`, `version`), stdout JSON-only, fail-closed (`HOST_UNAVAILABLE`, exit `12`), linking zero privileged UI/TCC frameworks.
  - `janus-mcp` (`JanusMCP`) — thin signed MCP stdio adapter (`ListTools`, `CallTool`, strict JSON-RPC 2.0, `1 MiB` line cap), CLI parity, linking zero privileged UI/TCC frameworks.
  - `JanusTestTargetApp` — controllable native window fixture (`Fixtures/JanusTestTargetApp`).
- **Formal proof, verification & packaging:**
  - Stage 1 Rattle T2 proof (`verification/policy`): 5 `#[total]` functions, 71 postconditions, 0 proof escapes, 7/7 negative controls rejected, and 1,504 frozen vectors replayed in Swift with 0 divergence.
  - `scripts/verify.sh` (with `DEVELOPER_DIR` auto-detection) and `scripts/mutant_check.py`: 29/29 `swift test`, 14/14 live source mutants killed, `otool -L` privilege-boundary check, and static hygiene scan.
  - `Packaging/scripts/`: `build-app.sh` (Developer ID + Hardened Runtime signing + `SMAppService` plist embedding), `rollback.sh`, `acceptance-mini.sh`, `acceptance-gui-launchd.sh` (live Aqua `gui/<uid>` LaunchAgent proof), `tart-ci.sh` (disposable Tart VM clean-state CI), `check-mdm-sck.sh`, and `Packaging/mdm/janus-pppc-sck.mobileconfig`.
