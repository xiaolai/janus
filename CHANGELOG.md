# Changelog

All notable changes to **Janus** are documented in this file.

## [0.4.0] - 2026-12-31

Opt-in Full Disk Access (`Privacy_AllFiles`), Keychain-locked RFC 6238 TOTP step-up leases, SIP-safe read-only TCC Orphan Cleaner, CLI/MCP parity, and pure macOS 26/27 SwiftUI Liquid Glass UI.

### Added
- **Expanded Rattle T2 proof & `opKind` `0..17` (`verification/policy`, `JanusProtocol`, `JanusPolicy`):** Proved host-scoped `tcc.inspect`, `tcc.orphans`, `tcc.reset`, `elevation.grant`, `elevation.status`, and `elevation.revoke` alongside the 6th `#[total]` `step_up_gate` invariant with 0 proof escapes and 0-divergence Swift replay.
- **RFC 6238 TOTP & scoped elevation leases (`JanusHostCore`):** Pure-Foundation + CryptoKit `TOTPEngine` (6-digit, 30s, ±1 skew, constant-time compare, replay counter guard, 5-failure 300s lockout), `ElevationLeaseStore` (60–900s scoped leases with instant revocation), and ACL-locked `KeychainTOTPStore` (`com.lixiaolai.janus.totp`).
- **SIP-safe read-only TCC Orphan Cleaner (`JanusCapabilityTCC`):** Promptless `FullDiskAccessProbe`, strictly `SQLITE_OPEN_READONLY` `TCCDatabaseReader` classifying `orphan`, `signature_drift`, `adhoc_ephemeral`, and `active` entries, plus single-target `/usr/bin/tccutil` argv-only reset guarded by `StepUpGate` and a strict Apple `kTCCService*` allowlist.
- **CLI & MCP parity (`janus`, `janus-mcp`):** Added `janus tcc inspect|orphans|reset` and `janus elevate grant|status|revoke` subcommands and matching MCP tools while keeping zero UI/TCC/SQLite linkage in thin client binaries.
- **Pure macOS 26/27 SwiftUI Liquid Glass UI (`JanusHostApp`):** Added 5th `Permissions` row (`Full Disk Access (Optional)`), `TCC Cleaner` sidebar pane (with `--tcc-fixture-db <path>` read-only preview and step-up `.confirmationDialog`), `Step-Up Auth` sidebar pane (with `CIQRCodeGenerator` QR enrollment sheet via `--open-totp-enroll` and active leases manager), and elevated `MenuBarExtra` status with 1-click `Revoke Elevation`.

### Changed & Hardened
- **Zero-secret & read-only guarantees:** Never logs raw TOTP codes or Base32 seeds; never mutates `TCC.db` or invokes unscoped `tccutil reset` via RPC; path-only rows return explicit System Settings URLs cleanly.
- **Version bump & CI parity:** Updated `VERSION`, `JanusVersion.current`, and `Packaging/Info.plist` to `0.4.0` (build `5`), and added `0.4.0` health, `elevation.status`, and promptless `tcc.inspect` checks to `Packaging/scripts/tart-ci.sh` and `Packaging/scripts/acceptance-gui-launchd.sh`.

## [0.3.0] - 2026-12-31

Policy isolation, workspace/input/socket/launcher hardening, CLI onboarding, MCP capture parity, and native `JanusHost.app` UX polish.

### Added
- **Expanded Rattle T2 proof & `opKind` `0..11` (`verification/policy`, `JanusProtocol`, `JanusPolicy`):** Formally proved headless `workspace.list` / `workspace.stat` alongside `windows.list` (`windowId`, `title`, `bounds`, `isOnScreen`) and `AXTreeNode.ref` (`0/1/2`) with 0-divergence replay and 100% mutant kill.
- **Socket singleton & live policy reload (`JanusTransport`, `JanusHostRuntime`):** Non-blocking exclusive `flock(LOCK_EX | LOCK_NB)` on sibling `"\(socketPath).lock"` preventing dual-instance socket hijacking, thread-safe `reloadAllowlist(from:)` / `replaceAllowlist(_:)`, and `HealthReport.targetIds`.
- **CLI onboarding & capture delivery (`janus`, `janus-mcp`, `janus-launcher`):** Added `janus --help`, `janus allowlist init|add|check`, upgraded `janus doctor`, `janus call capture --out <path>` (`0600` atomic PNG write), MCP `image` content block delivery + `--attribution-token-env`, and `janus-launcher check|list`.
- **Pure SwiftUI `MenuBarExtra` & `SettingsView` (`JanusHostApp`):** Added `MenuBarExtra("Janus", systemImage: "lock.shield.fill")` with live status, **Reload Policy**, **LaunchAgent Status**, **Check for Updates…**, **Quit Janus**, and GUI `SIGTERM` clean socket shutdown; added starter `0600` allowlist creation, **Add Target…** sheet, all 4 TCC System Settings deep-links, `SMAppService` Register/Unregister/Login Items UI, and KVO-synced Sparkle `automaticallyChecksForUpdates` with `launchd` auto-start guard.
- **Native app icon & verification (`Packaging`, `scripts/verify.sh`):** Added geometric shield/keyhole `Packaging/Resources/JanusHost.icns`, `CFBundleIconFile`, Sparkle plist + `0.3.0`/`4` parity checks, `OSAKit|CoreGraphics` linkage guards, updated launcher plist default (`/opt/homebrew/bin/janus-launcher`), hardened `rollback.sh`, and expanded `tart-ci.sh` / `acceptance-gui-launchd.sh` checks.

### Changed & Hardened
- **Per-target/operation blast-radius isolation:** Scoped `CircuitBreakerRegistry` and `PerPIDWorkerPool` keys to `"\(targetID)::\(operation)"`, surfaced `"per_target"` status for `AppleEventsCapabilityProvider`, and removed `effectiveSession`/`effectiveTCC` bypasses.
- **Workspace, synthetic input & launcher security:** Added case-insensitive `.env`/`.env.*`/`.git`/`.kube`/`.docker`/`.netrc`/`Library/Application Support/Janus` denials, `st_nlink > 1` & `st_dev` checks on `workspace.write`, target frontmost window-bounds binding + `scroll`/named keys on `input.send`, and full ancestor directory permission validation in `LauncherEngine`.
- **Version bump:** Updated `VERSION`, `JanusVersion.current`, and `Packaging/Info.plist` to `0.3.0` (build `4`).

## [0.2.1] - 2026-12-31

Sparkle `2.11.0` auto-update, notarized DMG & signed appcast release pipeline, and Homebrew Cask packaging.

### Added
- **Sparkle `2.11.0` auto-update (`Package.swift`, `JanusHostApp`):** Added checksum-pinned `Sparkle` binary target linked exclusively by `JanusHostApp` with `@executable_path/../Frameworks` rpath, pure SwiftUI `JanusUpdaterController` (starting only inside `.app` bundles with `SUFeedURL`, after CLI early exits), `"Check for Updates…"` menu command, `"Updates"` section in `SettingsView`, and strict signed-feed keys in `Packaging/Info.plist` (`SURequireSignedFeed`, `SUVerifyUpdateBeforeExtraction`, `SUAllowsPackageUpdates=false`, `SUEnableSystemProfiling=false`).
- **Release tooling (`Packaging/scripts/sparkle-tools.sh`, `Packaging/scripts/sign-appcast.py`):** Cached SHA-256-verified Sparkle `2.11.0` distribution helper and fail-closed EdDSA archive/appcast signer and verifier (`janus-updates`).
- **Homebrew Cask packaging:** Embedded `Sparkle.framework` + license notice and staged `Contents/Helpers/{janus,janus-mcp,janus-launcher}` inside `JanusHost.app` for atomic Sparkle/Cask updates.

### Changed & Hardened
- **`Packaging/scripts/build-app.sh`:** Added optional `--notarize <profile>` and `--dmg <output.dmg>` flags, inside-out Sparkle/helper/app signing, `otool -L` verification forbidding `Sparkle` in `janus`, `janus-mcp`, and `janus-launcher` (both `dist/` and `Contents/Helpers/`), and asserting `JanusHostApp` links `@rpath/Sparkle.framework/Versions/B/Sparkle`.
- **`scripts/verify.sh`:** Added `plutil -lint Packaging/Info.plist` and added `Sparkle` to the forbidden framework check for non-host binaries.
- **Version bump:** Updated `VERSION`, `JanusVersion.current`, and `Packaging/Info.plist` to `0.2.1` (build `3`).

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
