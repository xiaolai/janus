#!/usr/bin/env python3
"""Live source mutant verification gate for Sources/JanusPolicy/*.swift.

Copies the repository (excluding .build, dist, .git, .wt, .swiftpm) into an
isolated temporary directory, runs a baseline test pass to warm an isolated
scratch --build-path, then applies 20 explicit compile-valid semantic mutants
covering all 6 formally proved policy functions plus Allowlist/AuditLog guards,
asserting 100% kill rate (0 survived, 0 build_failed, 0 timeout).
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


IGNORE_TOP_DIRS = {".build", "dist", ".git", ".wt", ".swiftpm"}


@dataclass(frozen=True)
class MutantSpec:
    name: str
    rel_path: str
    old: str
    new: str


MUTANTS: tuple[MutantSpec, ...] = (
    MutantSpec(
        "policy_peer_reject_bypass",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if peerOK != 1 {\n            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.peerRejected.numericCode, controlLane: false)\n        }",
        "if peerOK != 1 {\n            return PolicyEvalResult(allowed: true, errorCode: JanusErrorCode.okCode, controlLane: false)\n        }",
    ),
    MutantSpec(
        "policy_control_lane_flag_drop",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if opKind <= 1 {\n            return PolicyEvalResult(allowed: true, errorCode: JanusErrorCode.okCode, controlLane: true)\n        }",
        "if opKind <= 1 {\n            return PolicyEvalResult(allowed: true, errorCode: JanusErrorCode.okCode, controlLane: false)\n        }",
    ),
    MutantSpec(
        "policy_target_deny_bypass",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if targetAllowed != 1 {\n            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.policyDenied.numericCode, controlLane: false)\n        }",
        "if targetAllowed != 1 {\n            return PolicyEvalResult(allowed: true, errorCode: JanusErrorCode.okCode, controlLane: false)\n        }",
    ),
    MutantSpec(
        "policy_unknown_op18_allowed",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if opKind >= 18 {\n            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.policyDenied.numericCode, controlLane: false)\n        }",
        "if opKind >= 19 {\n            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.policyDenied.numericCode, controlLane: false)\n        }",
    ),
    MutantSpec(
        "policy_headless_denied_gui_absent",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if opKind == 6 || opKind == 7 || opKind == 10 || opKind == 11\n            || opKind == 14 || opKind == 15 || opKind == 16 || opKind == 17 {\n            return PolicyEvalResult(allowed: true, errorCode: JanusErrorCode.okCode, controlLane: false)\n        }",
        "if opKind == 6 || opKind == 7 || opKind == 10 || opKind == 11\n            || opKind == 14 || opKind == 15 || opKind == 16 || opKind == 17 {\n            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.guiAbsent.numericCode, controlLane: false)\n        }",
    ),
    MutantSpec(
        "policy_tcc_inspect_allowed_without_fda",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if tccState == TCCState.required.rawValue {\n                return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.permissionRequired.numericCode, controlLane: false)\n            }",
        "if tccState == TCCState.required.rawValue {\n                return PolicyEvalResult(allowed: true, errorCode: JanusErrorCode.okCode, controlLane: false)\n            }",
    ),
    MutantSpec(
        "policy_capture_expiring_bypass",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if opKind == JanusOperation.opKind(for: JanusOperation.capture) {\n                return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.approvalExpiring.numericCode, controlLane: false)\n            }",
        "if opKind == JanusOperation.opKind(for: JanusOperation.capture) {\n                return PolicyEvalResult(allowed: true, errorCode: JanusErrorCode.okCode, controlLane: false)\n            }",
    ),
    MutantSpec(
        "circuit_open_tick_bypass",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if backoffElapsed == 1 {\n                    return CircuitStepResult(valid: true, nextState: CircuitState.halfOpen.rawValue, nextFailCount: failCount, rejectCode: JanusErrorCode.okCode)\n                }",
        "if backoffElapsed == 0 {\n                    return CircuitStepResult(valid: true, nextState: CircuitState.halfOpen.rawValue, nextFailCount: failCount, rejectCode: JanusErrorCode.okCode)\n                }",
    ),
    MutantSpec(
        "circuit_threshold_trip_off_by_one",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if failCount < threshold - 1 {",
        "if failCount <= threshold - 1 {",
    ),
    MutantSpec(
        "circuit_half_open_success_stays_open",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if event == CircuitEvent.success.rawValue {\n            return CircuitStepResult(valid: true, nextState: CircuitState.closed.rawValue, nextFailCount: 0, rejectCode: JanusErrorCode.okCode)\n        }",
        "if event == CircuitEvent.success.rawValue {\n            return CircuitStepResult(valid: true, nextState: CircuitState.open.rawValue, nextFailCount: 0, rejectCode: JanusErrorCode.okCode)\n        }",
    ),
    MutantSpec(
        "admission_control_blocked_by_cb",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if opKind <= 1 {\n            return AdmissionResult(allowed: true, errorCode: JanusErrorCode.okCode)\n        }",
        "if opKind <= 1 && cbState == 0 {\n            return AdmissionResult(allowed: true, errorCode: JanusErrorCode.okCode)\n        }",
    ),
    MutantSpec(
        "admission_busy_bypass",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if inFlight >= 1 {\n            return AdmissionResult(allowed: false, errorCode: JanusErrorCode.targetBusy.numericCode)\n        }",
        "if inFlight >= 2 {\n            return AdmissionResult(allowed: false, errorCode: JanusErrorCode.targetBusy.numericCode)\n        }",
    ),
    MutantSpec(
        "identity_ambiguous_pid_allowed",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if pidCount > 1 {\n            return IdentityFenceResult(allowed: false, errorCode: JanusErrorCode.policyDenied.numericCode)\n        }",
        "if pidCount > 2 {\n            return IdentityFenceResult(allowed: false, errorCode: JanusErrorCode.policyDenied.numericCode)\n        }",
    ),
    MutantSpec(
        "identity_sha_mismatch_allowed",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if shaMatch != 1 {\n            return IdentityFenceResult(allowed: false, errorCode: JanusErrorCode.targetUnavailable.numericCode)\n        }",
        "if shaMatch != 1 {\n            return IdentityFenceResult(allowed: true, errorCode: JanusErrorCode.okCode)\n        }",
    ),
    MutantSpec(
        "readiness_capture_without_ax",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if axTrust != 0 {\n            return ReadinessEvalResult(state: ReadinessState.permissionRequired.rawValue, readyForAX: false, readyForCapture: false)\n        }",
        "if axTrust != 0 {\n            return ReadinessEvalResult(state: ReadinessState.permissionRequired.rawValue, readyForAX: false, readyForCapture: true)\n        }",
    ),
    MutantSpec(
        "allowlist_perm_check_bypass",
        "Sources/JanusPolicy/Allowlist.swift",
        "if (st.st_mode & 0o077) != 0 {",
        "if (st.st_mode & 0o002) != 0 {",
    ),
    MutantSpec(
        "audit_request_id_sanitization_bypass",
        "Sources/JanusPolicy/AuditLog.swift",
        "                || v == 0x2D\n        }\n        return ok ? raw : \"REDACTED\"",
        "                || v == 0x2D\n        }\n        return raw",
    ),
    MutantSpec(
        "step_up_unenrolled_bypass",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if totpEnrolled != 1 {\n            return StepUpResult(allowed: false, errorCode: JanusErrorCode.permissionRequired.numericCode)\n        }",
        "if totpEnrolled != 1 {\n            return StepUpResult(allowed: true, errorCode: JanusErrorCode.okCode)\n        }",
    ),
    MutantSpec(
        "step_up_lockout_bypass",
        "Sources/JanusPolicy/PolicyModels.swift",
        "if lockedOut != 0 {\n            return StepUpResult(allowed: false, errorCode: JanusErrorCode.targetDegraded.numericCode)\n        }",
        "if lockedOut != 0 {\n            return StepUpResult(allowed: true, errorCode: JanusErrorCode.okCode)\n        }",
    ),
    MutantSpec(
        "step_up_missing_factor_bypass",
        "Sources/JanusPolicy/PolicyModels.swift",
        "return StepUpResult(allowed: false, errorCode: JanusErrorCode.policyDenied.numericCode)",
        "return StepUpResult(allowed: true, errorCode: JanusErrorCode.okCode)",
    ),
)


def copy_clean_repo(src_repo: Path, dst_repo: Path) -> None:
    def _ignore(directory: str, names: list[str]) -> set[str]:
        if Path(directory).resolve() == src_repo.resolve():
            return {n for n in names if n in IGNORE_TOP_DIRS}
        return set()

    shutil.copytree(src_repo, dst_repo, ignore=_ignore, symlinks=True)


def run_swift_test(pkg_path: Path, build_path: Path, test_filter: str, timeout_sec: int) -> tuple[str, int, str]:
    cmd = [
        "swift",
        "test",
        "--package-path",
        str(pkg_path),
        "--build-path",
        str(build_path),
        "--filter",
        test_filter,
    ]
    try:
        proc = subprocess.run(
            cmd,
            cwd=str(pkg_path),
            capture_output=True,
            text=True,
            timeout=timeout_sec,
        )
    except subprocess.TimeoutExpired:
        return ("timeout", 124, "swift test timed out")

    combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
    if proc.returncode == 0:
        return ("passed", 0, combined)

    # Distinguish Swift compiler / build failure from XCTest assertion failure
    # (XCTest prints "<file>:<line>: error: -[Suite test] : ... failed").
    if "Test Suite '" in combined or "Executed " in combined:
        return ("failed", proc.returncode, combined)
    build_fail_markers = (
        "error: compile",
        "error: emit-module",
        "error: fatalError",
        "Build failed",
        ".swift:",
    )
    if any(marker in combined for marker in build_fail_markers) and "error:" in combined:
        return ("build_failed", proc.returncode, combined)
    return ("failed", proc.returncode, combined)


def main() -> int:
    parser = argparse.ArgumentParser(description="Live source mutant check for JanusPolicy")
    parser.add_argument(
        "--repo",
        default=str(Path(__file__).resolve().parent.parent),
        help="Path to repository root",
    )
    parser.add_argument("--filter", default="JanusPolicyTests", help="SwiftPM test filter")
    parser.add_argument("--timeout-sec", type=int, default=120, help="Per-mutant test timeout")
    parser.add_argument("--build-path", default="", help="Optional scratch build path")
    parser.add_argument("--json", action="store_true", help="Print JSON summary")
    args = parser.parse_args()

    src_repo = Path(args.repo).resolve()
    with tempfile.TemporaryDirectory(prefix="janus-mutant-repo-") as tmp_dir:
        tmp_root = Path(tmp_dir)
        tmp_repo = tmp_root / "repo"
        copy_clean_repo(src_repo, tmp_repo)

        scratch_build = Path(args.build_path).resolve() if args.build_path else tmp_root / "build"
        scratch_build.mkdir(parents=True, exist_ok=True)

        # Verify every mutant site matches exactly once before warming build.
        for spec in MUTANTS:
            target = tmp_repo / spec.rel_path
            if not target.is_file():
                print(f"error: mutant target missing: {spec.rel_path}", file=sys.stderr)
                return 1
            text = target.read_text(encoding="utf-8")
            count = text.count(spec.old)
            if count != 1:
                print(
                    f"error: mutant {spec.name} expected 1 occurrence in {spec.rel_path}, found {count}",
                    file=sys.stderr,
                )
                return 1

        t0 = time.monotonic()
        base_status, base_rc, base_out = run_swift_test(tmp_repo, scratch_build, args.filter, args.timeout_sec)
        if base_status != "passed":
            print(
                f"error: baseline '{args.filter}' did not pass ({base_status}, rc={base_rc}):\n{base_out[-2000:]}",
                file=sys.stderr,
            )
            return 1

        results = []
        counts = {"killed": 0, "survived": 0, "build_failed": 0, "timeout": 0}
        for idx, spec in enumerate(MUTANTS, start=1):
            target = tmp_repo / spec.rel_path
            orig_text = target.read_text(encoding="utf-8")
            mutated = orig_text.replace(spec.old, spec.new, 1)
            try:
                target.write_text(mutated, encoding="utf-8")
                status, rc, _ = run_swift_test(tmp_repo, scratch_build, args.filter, args.timeout_sec)
            finally:
                target.write_text(orig_text, encoding="utf-8")

            if status == "failed":
                verdict = "killed"
            elif status == "passed":
                verdict = "survived"
            elif status == "build_failed":
                verdict = "build_failed"
            else:
                verdict = "timeout"
            counts[verdict] += 1
            results.append({"id": idx, "name": spec.name, "file": spec.rel_path, "verdict": verdict, "rc": rc})
            if not args.json:
                print(f"[{idx:02d}/{len(MUTANTS):02d}] {verdict.upper():12s} {spec.name} ({spec.rel_path})")

        elapsed = round(time.monotonic() - t0, 2)
        summary = {
            "filter": args.filter,
            "applied": len(MUTANTS),
            "counts": counts,
            "elapsed_sec": elapsed,
            "passed": (
                counts["killed"] == len(MUTANTS)
                and counts["survived"] == 0
                and counts["build_failed"] == 0
                and counts["timeout"] == 0
            ),
            "mutants": results,
        }
        if args.json:
            print(json.dumps(summary, indent=2))
        else:
            print(
                f"Mutant summary: applied={summary['applied']} killed={counts['killed']} "
                f"survived={counts['survived']} build_failed={counts['build_failed']} "
                f"timeout={counts['timeout']} elapsed={elapsed}s"
            )
        return 0 if summary["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
