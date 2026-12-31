"""Run Janus Stage 1 policy models against a pinned, bootstrapped Rattle checkout."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile

import oracle

HERE = Path(__file__).resolve().parent
PIN = "3237c1496bb7566637d2bacf51c67d8c984d4e56"
SPEC = {"BUILD.bazel", "src/main.rt", "proofs/Lib.antt"}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def stage_spec(source, pkg):
    entries = {path.relative_to(source).as_posix(): path for path in source.rglob("*")}
    if (source.is_symlink() or set(entries) != SPEC | {"src", "proofs"}
            or any(p.is_symlink() for p in entries.values())
            or not all(entries[name].is_file() for name in SPEC)):
        raise ValueError(f"unexpected Rattle package contents: {sorted(entries)}")
    hashes = {}
    for name in sorted(SPEC):
        content = entries[name].read_bytes()
        (pkg / name).parent.mkdir(exist_ok=True)
        (pkg / name).write_bytes(content)
        hashes[name] = digest(content)
    return hashes


def require_new(out):
    if out.exists() or out.is_symlink():
        raise FileExistsError(f"provide a new output directory: {out}")


def prove(root, out):
    require_new(out)
    rev = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()
    if rev != PIN:
        raise ValueError(f"unexpected toolchain revision: {rev} != {PIN}")
    subprocess.run(["git", "diff", "--exit-code", "--quiet", "HEAD"], cwd=root, check=True)

    # INV_ORACLE_BEFORE_FREEZE: run independent oracle self-test before proving.
    oracle.verify_oracle_invariants(oracle.build_cases())

    with tempfile.TemporaryDirectory(dir=root, prefix="janus_policy_") as tmp:
        pkg = Path(tmp)
        hashes = stage_spec(HERE / "rattle", pkg)
        hashes.update({f: digest((HERE / f).read_bytes()) for f in ("prove.py", "oracle.py")})
        src = pkg / "src/main.rt"
        original = src.read_text()
        predicates, split, _ = original.partition("#[unconfined]\nfn main()")
        if not split or predicates.count("#[total]") != 6:
            raise ValueError("unexpected predicate layout")
        postconditions = len(re.findall(r"\bensures\s*\{", predicates))
        escaped = re.findall(
            r"\b(admit|axiom|sorry|assume|unsafe|unconfined|unchecked)\b",
            predicates + (pkg / "proofs/Lib.antt").read_text(),
        )
        if escaped:
            raise ValueError(f"proof escape detected: {escaped}")

        command = ["bazel", "build", "--jobs=4", f"//{pkg.name}:policy_model"]
        subprocess.run(command, cwd=root, timeout=600, check=True)
        payload = oracle.check(root / "bazel-bin" / pkg.name / "policy_model")

        # Negative controls: deliberately break >=1 load-bearing invariant per #[total] function.
        controls = [
            (
                "policy_peer_reject_bypass",
                "policy_eval",
                "peer_ok ≡ 0",
                "if peer_ok != 1 {\n        PolicyEvalDecision { allowed: 0, error_code: 14, control_lane: 0 }",
                "if peer_ok != 1 {\n        PolicyEvalDecision { allowed: 1, error_code: 0, control_lane: 0 }",
            ),
            (
                "policy_control_lane_flag_drop",
                "policy_eval",
                "op_kind ≤ 1",
                "PolicyEvalDecision { allowed: 1, error_code: 0, control_lane: 1 }",
                "PolicyEvalDecision { allowed: 1, error_code: 0, control_lane: 0 }",
            ),
            (
                "policy_capture_expiring_bypass",
                "policy_eval",
                "tcc_state ≡ 2",
                "if op_kind == 4 {\n            PolicyEvalDecision { allowed: 0, error_code: 11, control_lane: 0 }",
                "if op_kind == 4 {\n            PolicyEvalDecision { allowed: 1, error_code: 0, control_lane: 0 }",
            ),
            (
                "policy_headless_denied_gui_absent",
                "policy_eval",
                "op_kind ≡ 6",
                "else if (op_kind == 6) | (op_kind == 7) | (op_kind == 10) | (op_kind == 11) | (op_kind == 14) | (op_kind == 15) | (op_kind == 16) | (op_kind == 17) {\n        PolicyEvalDecision { allowed: 1, error_code: 0, control_lane: 0 }",
                "else if (op_kind == 6) | (op_kind == 7) | (op_kind == 10) | (op_kind == 11) | (op_kind == 14) | (op_kind == 15) | (op_kind == 16) | (op_kind == 17) {\n        PolicyEvalDecision { allowed: 0, error_code: 5, control_lane: 0 }",
            ),
            (
                "policy_tcc_inspect_allowed_without_fda",
                "policy_eval",
                "op_kind ≡ 12",
                "else if (op_kind == 12) | (op_kind == 13) {\n        if tcc_state == 0 {\n            PolicyEvalDecision { allowed: 1, error_code: 0, control_lane: 0 }\n        } else if tcc_state == 1 {\n            PolicyEvalDecision { allowed: 0, error_code: 2, control_lane: 0 }",
                "else if (op_kind == 12) | (op_kind == 13) {\n        if tcc_state == 0 {\n            PolicyEvalDecision { allowed: 1, error_code: 0, control_lane: 0 }\n        } else if tcc_state == 1 {\n            PolicyEvalDecision { allowed: 1, error_code: 0, control_lane: 0 }",
            ),
            (
                "policy_unknown_op18_allowed",
                "policy_eval",
                "18 ≤ op_kind",
                "else if op_kind >= 18 {\n        PolicyEvalDecision { allowed: 0, error_code: 1, control_lane: 0 }",
                "else if op_kind >= 18 {\n        PolicyEvalDecision { allowed: 1, error_code: 0, control_lane: 0 }",
            ),
            (
                "circuit_open_tick_bypass",
                "circuit_step",
                "backoff_elapsed ≡ 0",
                "CircuitDecision { valid: 1, next_state: 1, next_fail_count: fail_count, reject_code: 9 }",
                "CircuitDecision { valid: 1, next_state: 2, next_fail_count: fail_count, reject_code: 0 }",
            ),
            (
                "admission_control_blocked_by_cb",
                "admission_gate",
                "op_kind ≤ 1",
                "if op_kind <= 1 {\n        AdmissionDecision { allowed: 1, error_code: 0 }",
                "if op_kind <= 1 {\n        AdmissionDecision { allowed: 0, error_code: 9 }",
            ),
            (
                "identity_ambiguous_pid_allowed",
                "identity_fence",
                "2 ≤ pid_count",
                "else if pid_count > 1 {\n        IdentityDecision { allowed: 0, error_code: 1 }",
                "else if pid_count > 1 {\n        IdentityDecision { allowed: 1, error_code: 0 }",
            ),
            (
                "readiness_capture_without_ax",
                "readiness_step",
                "1 ≤ ax_trust",
                "else if ax_trust != 0 {\n        ReadinessDecision { state: 2, ready_for_ax: 0, ready_for_capture: 0 }",
                "else if ax_trust != 0 {\n        ReadinessDecision { state: 2, ready_for_ax: 0, ready_for_capture: 1 }",
            ),
            (
                "step_up_unenrolled_bypass",
                "step_up_gate",
                "totp_enrolled ≡ 0",
                "else if totp_enrolled != 1 {\n        StepUpDecision { allowed: 0, error_code: 2 }",
                "else if totp_enrolled != 1 {\n        StepUpDecision { allowed: 1, error_code: 0 }",
            ),
            (
                "step_up_lockout_bypass",
                "step_up_gate",
                "1 ≤ locked_out",
                "else if locked_out != 0 {\n        StepUpDecision { allowed: 0, error_code: 9 }",
                "else if locked_out != 0 {\n        StepUpDecision { allowed: 1, error_code: 0 }",
            ),
            (
                "step_up_missing_factor_bypass",
                "step_up_gate",
                "totp_valid ≡ 0",
                "else {\n        StepUpDecision { allowed: 0, error_code: 1 }\n    }\n}\n\n#[unconfined]",
                "else {\n        StepUpDecision { allowed: 1, error_code: 0 }\n    }\n}\n\n#[unconfined]",
            ),
        ]
        control_results = []
        for name, fn, expected_clause, old, new in controls:
            if original.count(old) != 1:
                raise ValueError(f"negative control {name} site count != 1: {original.count(old)}")
            src.write_text(original.replace(old, new))
            run = subprocess.run(
                command, cwd=root, timeout=600,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
            )
            ok = (run.returncode != 0
                  and f"`{fn}` has goals that its tactic doesn't prove" in run.stdout
                  and expected_clause in run.stdout
                  and f"{fn}-returns-clause-" in run.stdout)
            if not ok:
                raise ValueError(f"negative control {name} inconclusive (rc={run.returncode}): {run.stdout[-1500:]}")
            control_results.append({"name": name, "function": fn, "clause": expected_clause, "rejected": True})
        src.write_text(original)

    vectors = (json.dumps(payload, separators=(",", ":")) + "\n").encode()
    receipt = {
        "rattle_sha": PIN,
        "inputs": hashes,
        "proof_escapes": 0,
        "total_functions": 6,
        "postconditions": postconditions,
        "oracle_passed": True,
        "prover_available": True,
        "cases": len(payload["cases"]),
        "counts": payload["counts"],
        "negative_controls": control_results,
        "vectors_sha256": digest(vectors),
        "result": "PROVED",
    }
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as staging:
        stage = Path(staging)
        (stage / "vectors.json").write_bytes(vectors)
        (stage / "vectors.json.sha256").write_text(digest(vectors) + "  vectors.json\n")
        (stage / "proof_receipt.json").write_text(json.dumps(receipt, sort_keys=True, indent=2) + "\n")
        require_new(out)
        stage.rename(out)
    print(json.dumps(receipt, sort_keys=True, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--rattle-root", type=Path, required=True)
    parser.add_argument("--out-dir", type=Path, required=True)
    args = parser.parse_args()
    prove(args.rattle_root.resolve(), args.out_dir.absolute())
