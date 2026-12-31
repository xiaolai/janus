"""Independent Python reference oracle for Janus Stage 1 policy & state models.

Written directly from the English specification (no dependency on main.rt).
Checks exhaustive valid domains plus out-of-range and u64::MAX boundary sentinels.
"""
import argparse
import json
import subprocess
import sys

# Canonical error_code mapping
ERR_OK = 0
ERR_POLICY_DENIED = 1
ERR_PERMISSION_REQUIRED = 2
ERR_PERMISSION_UNKNOWN = 3
ERR_SESSION_LOCKED = 4
ERR_GUI_ABSENT = 5
ERR_HOST_UNAVAILABLE = 6
ERR_TARGET_UNAVAILABLE = 7
ERR_TARGET_BUSY = 8
ERR_TARGET_DEGRADED = 9
ERR_DEADLINE_EXCEEDED = 10
ERR_APPROVAL_EXPIRING = 11
ERR_PICKER_STALLED = 12
ERR_INVALID_REQUEST = 13
ERR_PEER_REJECTED = 14
ERR_INTERNAL_ERROR = 15

# op_kind constants
OP_HEALTH = 0
OP_CAPABILITIES_LIST = 1
OP_TEST_WINDOW_TITLE = 2
OP_AX_TREE = 3
OP_CAPTURE = 4
OP_APPLE_EVENTS_QUERY = 5
OP_WORKSPACE_READ = 6
OP_WORKSPACE_WRITE = 7
OP_INPUT_SEND = 8
OP_WINDOWS_LIST = 9
OP_WORKSPACE_LIST = 10
OP_WORKSPACE_STAT = 11
OP_TCC_INSPECT = 12
OP_TCC_ORPHANS = 13
OP_TCC_RESET = 14
OP_ELEVATION_GRANT = 15
OP_ELEVATION_STATUS = 16
OP_ELEVATION_REVOKE = 17
OP_UNKNOWN_FIRST = 18
HEADLESS_NO_TCC_OPS = frozenset({
    OP_WORKSPACE_READ,
    OP_WORKSPACE_WRITE,
    OP_WORKSPACE_LIST,
    OP_WORKSPACE_STAT,
    OP_TCC_RESET,
    OP_ELEVATION_GRANT,
    OP_ELEVATION_STATUS,
    OP_ELEVATION_REVOKE,
})
HEADLESS_FDA_OPS = frozenset({OP_TCC_INSPECT, OP_TCC_ORPHANS})
GUI_OPS = frozenset({OP_TEST_WINDOW_TITLE, OP_AX_TREE, OP_CAPTURE, OP_APPLE_EVENTS_QUERY, OP_INPUT_SEND, OP_WINDOWS_LIST})

# session_state constants
SES_UNLOCKED_AQUA = 0
SES_LOCKED_AQUA = 1
SES_GUI_ABSENT = 2

# tcc_state / sck_state constants
TCC_GRANTED = 0
TCC_REQUIRED = 1
TCC_EXPIRING = 2
TCC_PICKER_STALLED = 3
TCC_UNKNOWN = 4

# circuit breaker constants
CB_CLOSED = 0
CB_OPEN = 1
CB_HALF_OPEN = 2

CEV_SUCCESS = 0
CEV_HANG_FAILURE = 1
CEV_TICK = 2

# readiness state constants
RDY_GUI_ABSENT = 0
RDY_SESSION_LOCKED = 1
RDY_PERMISSION_REQUIRED = 2
RDY_READY = 3
RDY_APPROVAL_EXPIRING = 4
RDY_DEGRADED = 5

U64_MAX = (1 << 64) - 1
MACHINES = ["policy", "circuit", "admission", "identity", "readiness", "step_up"]


def ref_policy_eval(peer_ok, req_valid, op_kind, target_allowed, session_state, tcc_state):
    if peer_ok != 1:
        return (0, ERR_PEER_REJECTED, 0)
    if req_valid != 1:
        return (0, ERR_INVALID_REQUEST, 0)
    if op_kind >= OP_UNKNOWN_FIRST:
        return (0, ERR_POLICY_DENIED, 0)
    if op_kind <= OP_CAPABILITIES_LIST:
        return (1, ERR_OK, 1)
    if target_allowed != 1:
        return (0, ERR_POLICY_DENIED, 0)
    if session_state > SES_GUI_ABSENT:
        return (0, ERR_INVALID_REQUEST, 0)
    if op_kind in HEADLESS_NO_TCC_OPS:
        return (1, ERR_OK, 0)
    if op_kind in HEADLESS_FDA_OPS:
        if tcc_state == TCC_GRANTED:
            return (1, ERR_OK, 0)
        if tcc_state == TCC_REQUIRED:
            return (0, ERR_PERMISSION_REQUIRED, 0)
        return (0, ERR_PERMISSION_UNKNOWN, 0)
    if session_state == SES_GUI_ABSENT:
        return (0, ERR_GUI_ABSENT, 0)
    if session_state == SES_LOCKED_AQUA:
        return (0, ERR_SESSION_LOCKED, 0)
    if tcc_state == TCC_REQUIRED:
        return (0, ERR_PERMISSION_REQUIRED, 0)
    if tcc_state == TCC_PICKER_STALLED:
        return (0, ERR_PICKER_STALLED, 0)
    if tcc_state >= TCC_UNKNOWN:
        return (0, ERR_PERMISSION_UNKNOWN, 0)
    if tcc_state == TCC_EXPIRING:
        if op_kind == OP_CAPTURE:
            return (0, ERR_APPROVAL_EXPIRING, 0)
        return (1, ERR_OK, 0)
    return (1, ERR_OK, 0)


def ref_circuit_step(cur_state, event, fail_count, threshold, backoff_elapsed):
    if cur_state > CB_HALF_OPEN or event > CEV_TICK or backoff_elapsed > 1 or threshold == 0:
        return (0, CB_OPEN, fail_count, ERR_TARGET_DEGRADED)
    if cur_state == CB_CLOSED:
        if event == CEV_SUCCESS:
            return (1, CB_CLOSED, 0, ERR_OK)
        if event == CEV_HANG_FAILURE:
            if fail_count < threshold - 1:
                return (1, CB_CLOSED, fail_count + 1, ERR_OK)
            if fail_count < threshold:
                return (1, CB_OPEN, fail_count + 1, ERR_OK)
            return (1, CB_OPEN, fail_count, ERR_OK)
        return (1, CB_CLOSED, fail_count, ERR_OK)
    if cur_state == CB_OPEN:
        if event == CEV_TICK:
            if backoff_elapsed == 1:
                return (1, CB_HALF_OPEN, fail_count, ERR_OK)
            return (1, CB_OPEN, fail_count, ERR_TARGET_DEGRADED)
        return (0, CB_OPEN, fail_count, ERR_TARGET_DEGRADED)
    # CB_HALF_OPEN
    if event == CEV_SUCCESS:
        return (1, CB_CLOSED, 0, ERR_OK)
    if event == CEV_HANG_FAILURE:
        next_fc = fail_count + 1 if fail_count < threshold else fail_count
        return (1, CB_OPEN, next_fc, ERR_OK)
    return (1, CB_HALF_OPEN, fail_count, ERR_OK)


def ref_admission_gate(op_kind, in_flight, cb_state):
    if op_kind <= OP_CAPABILITIES_LIST:
        return (1, ERR_OK)
    if op_kind >= OP_UNKNOWN_FIRST:
        return (0, ERR_POLICY_DENIED)
    if cb_state == CB_OPEN or cb_state >= 3:
        return (0, ERR_TARGET_DEGRADED)
    if in_flight >= 1:
        return (0, ERR_TARGET_BUSY)
    return (1, ERR_OK)


def ref_identity_fence(pid_count, sha_match, gen_current, gen_expected):
    if pid_count == 0:
        return (0, ERR_TARGET_UNAVAILABLE)
    if pid_count > 1:
        return (0, ERR_POLICY_DENIED)
    if sha_match != 1:
        return (0, ERR_TARGET_UNAVAILABLE)
    if gen_current != gen_expected:
        return (0, ERR_TARGET_UNAVAILABLE)
    return (1, ERR_OK)


def ref_readiness_step(session_state, ax_trust, sck_state, open_breakers):
    if session_state >= SES_GUI_ABSENT:
        return (RDY_GUI_ABSENT, 0, 0)
    if session_state == SES_LOCKED_AQUA:
        return (RDY_SESSION_LOCKED, 0, 0)
    if ax_trust != 0:
        return (RDY_PERMISSION_REQUIRED, 0, 0)
    if open_breakers > 0:
        return (RDY_DEGRADED, 0, 0)
    if sck_state in (TCC_EXPIRING, TCC_PICKER_STALLED):
        return (RDY_APPROVAL_EXPIRING, 1, 0)
    if sck_state == TCC_GRANTED:
        return (RDY_READY, 1, 1)
    return (RDY_READY, 1, 0)


def ref_step_up_gate(requires_step_up, totp_enrolled, locked_out, lease_valid, totp_valid):
    if requires_step_up == 0:
        return (1, ERR_OK)
    if requires_step_up >= 2:
        return (0, ERR_INVALID_REQUEST)
    if totp_enrolled != 1:
        return (0, ERR_PERMISSION_REQUIRED)
    if locked_out != 0:
        return (0, ERR_TARGET_DEGRADED)
    if lease_valid >= 2 or totp_valid >= 2:
        return (0, ERR_INVALID_REQUEST)
    if lease_valid == 1 or totp_valid == 1:
        return (1, ERR_OK)
    return (0, ERR_POLICY_DENIED)


def build_cases():
    cases = []

    # policy_eval: 2 * 2 * 19 * 2 * 3 * 5 + 16 sentinels = 2296
    for peer_ok in range(2):
        for req_valid in range(2):
            for op_kind in range(19):
                for target_allowed in range(2):
                    for session_state in range(3):
                        for tcc_state in range(5):
                            inp = [peer_ok, req_valid, op_kind, target_allowed, session_state, tcc_state]
                            cases.append(("policy", inp, list(ref_policy_eval(*inp))))
    for inp in (
        [2, 1, 0, 1, 0, 0],
        [1, 2, 0, 1, 0, 0],
        [1, 1, 19, 1, 0, 0],
        [1, 1, 2, 2, 0, 0],
        [1, 1, 2, 1, 3, 0],
        [1, 1, 6, 1, 3, 0],
        [1, 1, 12, 1, 3, 0],
        [1, 1, 14, 1, 3, 0],
        [1, 1, 12, 1, 0, 5],
        [1, 1, 13, 1, 2, 5],
        [1, 1, 2, 1, 0, 5],
        [1, 1, 4, 1, 0, 5],
        [1, 1, 5, 1, 0, 5],
        [1, 1, 8, 1, 0, 5],
        [1, 1, 9, 1, 0, 5],
        [2, 2, 25, 2, 9, 9],
    ):
        cases.append(("policy", inp, list(ref_policy_eval(*inp))))

    # circuit_step: 3 * 3 * 5 * 4 * 2 + 8 sentinels/u64-boundary = 368
    for cur_state in range(3):
        for event in range(3):
            for fail_count in range(5):
                for threshold in range(4):
                    for backoff_elapsed in range(2):
                        inp = [cur_state, event, fail_count, threshold, backoff_elapsed]
                        cases.append(("circuit", inp, list(ref_circuit_step(*inp))))
    for inp in (
        [3, 0, 0, 3, 0],
        [0, 3, 0, 3, 0],
        [0, 0, 0, 3, 2],
        [1, 2, 3, 3, 2],
        [0, 1, 0, 1, 0],
        [0, 1, U64_MAX - 1, U64_MAX, 0],
        [0, 1, U64_MAX, U64_MAX, 0],
        [2, 1, U64_MAX, U64_MAX, 0],
    ):
        cases.append(("circuit", inp, list(ref_circuit_step(*inp))))

    # admission_gate: 20 * 3 * 4 = 240
    for op_kind in range(20):
        for in_flight in range(3):
            for cb_state in range(4):
                inp = [op_kind, in_flight, cb_state]
                cases.append(("admission", inp, list(ref_admission_gate(*inp))))

    # identity_fence: 4 * 3 * 3 * 3 = 108
    for pid_count in range(4):
        for sha_match in range(3):
            for gen_current in range(3):
                for gen_expected in range(3):
                    inp = [pid_count, sha_match, gen_current, gen_expected]
                    cases.append(("identity", inp, list(ref_identity_fence(*inp))))

    # readiness_step: 4 * 3 * 6 * 3 = 216
    for session_state in range(4):
        for ax_trust in range(3):
            for sck_state in range(6):
                for open_breakers in range(3):
                    inp = [session_state, ax_trust, sck_state, open_breakers]
                    cases.append(("readiness", inp, list(ref_readiness_step(*inp))))

    # step_up_gate: 3^5 = 243 (exhaustive 0/1/2 sentinels)
    for requires_step_up in range(3):
        for totp_enrolled in range(3):
            for locked_out in range(3):
                for lease_valid in range(3):
                    for totp_valid in range(3):
                        inp = [requires_step_up, totp_enrolled, locked_out, lease_valid, totp_valid]
                        cases.append(("step_up", inp, list(ref_step_up_gate(*inp))))

    return cases


def verify_oracle_invariants(cases):
    """Sanity-check invariants and negative-rejections on the oracle itself."""
    for kind, inp, out in cases:
        if kind == "policy":
            peer_ok, req_valid, op_kind, target_allowed, session_state, tcc_state = inp
            allowed, err, lane = out
            assert allowed in (0, 1) and 0 <= err <= 15 and lane in (0, 1)
            assert (allowed == 1) == (err == ERR_OK)
            if peer_ok != 1:
                assert (allowed, err, lane) == (0, ERR_PEER_REJECTED, 0)
            elif req_valid != 1:
                assert (allowed, err, lane) == (0, ERR_INVALID_REQUEST, 0)
            elif op_kind >= OP_UNKNOWN_FIRST:
                assert (allowed, err, lane) == (0, ERR_POLICY_DENIED, 0)
            elif op_kind <= 1:
                assert (allowed, err, lane) == (1, ERR_OK, 1)
            else:
                assert lane == 0
                if target_allowed != 1:
                    assert (allowed, err) == (0, ERR_POLICY_DENIED)
                elif session_state > 2:
                    assert (allowed, err) == (0, ERR_INVALID_REQUEST)
                elif op_kind in HEADLESS_NO_TCC_OPS:
                    assert (allowed, err) == (1, ERR_OK)
                elif op_kind in HEADLESS_FDA_OPS:
                    if tcc_state == 0:
                        assert (allowed, err) == (1, ERR_OK)
                    elif tcc_state == 1:
                        assert (allowed, err) == (0, ERR_PERMISSION_REQUIRED)
                    else:
                        assert (allowed, err) == (0, ERR_PERMISSION_UNKNOWN)
                elif session_state == 2:
                    assert (allowed, err) == (0, ERR_GUI_ABSENT)
                elif session_state == 1:
                    assert (allowed, err) == (0, ERR_SESSION_LOCKED)
                elif tcc_state == 1:
                    assert (allowed, err) == (0, ERR_PERMISSION_REQUIRED)
                elif tcc_state == 3:
                    assert (allowed, err) == (0, ERR_PICKER_STALLED)
                elif tcc_state >= 4:
                    assert (allowed, err) == (0, ERR_PERMISSION_UNKNOWN)
                elif tcc_state == 2 and op_kind == 4:
                    assert (allowed, err) == (0, ERR_APPROVAL_EXPIRING)
                else:
                    assert (allowed, err) == (1, ERR_OK)
        elif kind == "circuit":
            cur, ev, fc, th, be = inp
            valid, nxt, nfc, rc = out
            assert valid in (0, 1) and 0 <= nxt <= 2 and 0 <= rc <= 15
            assert 0 <= nfc <= U64_MAX
            if cur > 2 or ev > 2 or be > 1 or th == 0:
                assert (valid, nxt, rc) == (0, CB_OPEN, ERR_TARGET_DEGRADED)
            elif cur == CB_CLOSED and ev == CEV_SUCCESS:
                assert (valid, nxt, nfc, rc) == (1, CB_CLOSED, 0, ERR_OK)
            elif cur == CB_CLOSED and ev == CEV_HANG_FAILURE:
                if fc < th - 1:
                    assert (valid, nxt, nfc, rc) == (1, CB_CLOSED, fc + 1, ERR_OK)
                else:
                    assert (valid, nxt, rc) == (1, CB_OPEN, ERR_OK)
            elif cur == CB_OPEN and ev == CEV_TICK and be == 1:
                assert (valid, nxt, rc) == (1, CB_HALF_OPEN, ERR_OK)
            elif cur == CB_OPEN:
                assert nxt == CB_OPEN and rc == ERR_TARGET_DEGRADED
            elif cur == CB_HALF_OPEN and ev == CEV_SUCCESS:
                assert (valid, nxt, nfc, rc) == (1, CB_CLOSED, 0, ERR_OK)
            elif cur == CB_HALF_OPEN and ev == CEV_HANG_FAILURE:
                assert (valid, nxt, rc) == (1, CB_OPEN, ERR_OK)
                assert nfc == (fc + 1 if fc < th else fc)
        elif kind == "admission":
            op_kind, in_flight, cb_state = inp
            allowed, err = out
            assert allowed in (0, 1) and 0 <= err <= 15
            assert (allowed == 1) == (err == ERR_OK)
            if op_kind <= 1:
                assert (allowed, err) == (1, ERR_OK)
            elif op_kind >= OP_UNKNOWN_FIRST:
                assert (allowed, err) == (0, ERR_POLICY_DENIED)
            elif cb_state == 1 or cb_state >= 3:
                assert (allowed, err) == (0, ERR_TARGET_DEGRADED)
            elif in_flight >= 1:
                assert (allowed, err) == (0, ERR_TARGET_BUSY)
            else:
                assert (allowed, err) == (1, ERR_OK)
        elif kind == "identity":
            pid_count, sha_match, gen_cur, gen_exp = inp
            allowed, err = out
            assert allowed in (0, 1) and 0 <= err <= 15
            assert (allowed == 1) == (err == ERR_OK)
            if pid_count == 0:
                assert (allowed, err) == (0, ERR_TARGET_UNAVAILABLE)
            elif pid_count > 1:
                assert (allowed, err) == (0, ERR_POLICY_DENIED)
            elif sha_match != 1 or gen_cur != gen_exp:
                assert (allowed, err) == (0, ERR_TARGET_UNAVAILABLE)
            else:
                assert (allowed, err) == (1, ERR_OK)
        elif kind == "readiness":
            ses, ax, sck, ob = inp
            st, rax, rcap = out
            assert 0 <= st <= 5 and rax in (0, 1) and rcap in (0, 1)
            if rcap == 1:
                assert rax == 1
            if ses >= 2:
                assert (st, rax, rcap) == (RDY_GUI_ABSENT, 0, 0)
            elif ses == 1:
                assert (st, rax, rcap) == (RDY_SESSION_LOCKED, 0, 0)
            elif ax != 0:
                assert (st, rax, rcap) == (RDY_PERMISSION_REQUIRED, 0, 0)
            elif ob > 0:
                assert (st, rax, rcap) == (RDY_DEGRADED, 0, 0)
            elif sck in (2, 3):
                assert (st, rax, rcap) == (RDY_APPROVAL_EXPIRING, 1, 0)
            elif sck == 0:
                assert (st, rax, rcap) == (RDY_READY, 1, 1)
            else:
                assert (st, rax, rcap) == (RDY_READY, 1, 0)
        elif kind == "step_up":
            req_su, enrolled, locked, lease_ok, totp_ok = inp
            allowed, err = out
            assert allowed in (0, 1) and 0 <= err <= 15
            assert (allowed == 1) == (err == ERR_OK)
            if req_su == 0:
                assert (allowed, err) == (1, ERR_OK)
            elif req_su >= 2:
                assert (allowed, err) == (0, ERR_INVALID_REQUEST)
            elif enrolled != 1:
                assert (allowed, err) == (0, ERR_PERMISSION_REQUIRED)
            elif locked != 0:
                assert (allowed, err) == (0, ERR_TARGET_DEGRADED)
            elif lease_ok >= 2 or totp_ok >= 2:
                assert (allowed, err) == (0, ERR_INVALID_REQUEST)
            elif lease_ok == 1 or totp_ok == 1:
                assert (allowed, err) == (1, ERR_OK)
            else:
                assert (allowed, err) == (0, ERR_POLICY_DENIED)

    # Explicit boundary & negative-control spot checks.
    assert ref_policy_eval(0, 1, 0, 1, 0, 0) == (0, ERR_PEER_REJECTED, 0)
    assert ref_policy_eval(1, 0, 0, 1, 0, 0) == (0, ERR_INVALID_REQUEST, 0)
    assert ref_policy_eval(1, 1, 0, 0, 2, 4) == (1, ERR_OK, 1)
    assert ref_policy_eval(1, 1, 4, 1, 0, 2) == (0, ERR_APPROVAL_EXPIRING, 0)
    assert ref_policy_eval(1, 1, 2, 1, 0, 2) == (1, ERR_OK, 0)
    assert ref_policy_eval(1, 1, OP_APPLE_EVENTS_QUERY, 1, 0, TCC_REQUIRED) == (0, ERR_PERMISSION_REQUIRED, 0)
    assert ref_policy_eval(1, 1, OP_APPLE_EVENTS_QUERY, 1, 0, TCC_UNKNOWN) == (0, ERR_PERMISSION_UNKNOWN, 0)
    assert ref_policy_eval(1, 1, OP_APPLE_EVENTS_QUERY, 1, 2, TCC_GRANTED) == (0, ERR_GUI_ABSENT, 0)
    assert ref_policy_eval(1, 1, OP_INPUT_SEND, 1, 1, TCC_GRANTED) == (0, ERR_SESSION_LOCKED, 0)
    assert ref_policy_eval(1, 1, OP_WINDOWS_LIST, 1, 0, TCC_REQUIRED) == (0, ERR_PERMISSION_REQUIRED, 0)
    assert ref_policy_eval(1, 1, OP_WORKSPACE_READ, 1, 2, TCC_UNKNOWN) == (1, ERR_OK, 0)
    assert ref_policy_eval(1, 1, OP_WORKSPACE_WRITE, 1, 2, TCC_REQUIRED) == (1, ERR_OK, 0)
    assert ref_policy_eval(1, 1, OP_WORKSPACE_LIST, 1, 1, TCC_UNKNOWN) == (1, ERR_OK, 0)
    assert ref_policy_eval(1, 1, OP_WORKSPACE_STAT, 1, 2, TCC_PICKER_STALLED) == (1, ERR_OK, 0)
    assert ref_policy_eval(1, 1, OP_UNKNOWN_FIRST, 1, 0, 0) == (0, ERR_POLICY_DENIED, 0)
    assert ref_policy_eval(1, 1, OP_TCC_INSPECT, 1, 2, TCC_GRANTED) == (1, ERR_OK, 0)
    assert ref_policy_eval(1, 1, OP_TCC_ORPHANS, 1, 2, TCC_REQUIRED) == (0, ERR_PERMISSION_REQUIRED, 0)
    assert ref_policy_eval(1, 1, OP_TCC_INSPECT, 1, 0, TCC_EXPIRING) == (0, ERR_PERMISSION_UNKNOWN, 0)
    assert ref_policy_eval(1, 1, OP_TCC_ORPHANS, 1, 0, TCC_UNKNOWN) == (0, ERR_PERMISSION_UNKNOWN, 0)
    assert ref_policy_eval(1, 1, OP_TCC_RESET, 1, 2, TCC_UNKNOWN) == (1, ERR_OK, 0)
    assert ref_policy_eval(1, 1, OP_ELEVATION_GRANT, 1, 2, TCC_REQUIRED) == (1, ERR_OK, 0)
    assert ref_policy_eval(1, 1, OP_ELEVATION_STATUS, 1, 2, TCC_UNKNOWN) == (1, ERR_OK, 0)
    assert ref_policy_eval(1, 1, OP_ELEVATION_REVOKE, 1, 1, TCC_REQUIRED) == (1, ERR_OK, 0)
    assert ref_step_up_gate(0, 0, 1, 0, 0) == (1, ERR_OK)
    assert ref_step_up_gate(1, 0, 0, 1, 1) == (0, ERR_PERMISSION_REQUIRED)
    assert ref_step_up_gate(1, 1, 1, 1, 1) == (0, ERR_TARGET_DEGRADED)
    assert ref_step_up_gate(1, 1, 0, 1, 0) == (1, ERR_OK)
    assert ref_step_up_gate(1, 1, 0, 0, 1) == (1, ERR_OK)
    assert ref_step_up_gate(1, 1, 0, 0, 0) == (0, ERR_POLICY_DENIED)
    assert ref_step_up_gate(1, 1, 0, 2, 1) == (0, ERR_INVALID_REQUEST)
    assert ref_step_up_gate(2, 1, 0, 1, 1) == (0, ERR_INVALID_REQUEST)
    assert ref_circuit_step(CB_CLOSED, CEV_HANG_FAILURE, 2, 3, 0) == (1, CB_OPEN, 3, ERR_OK)
    assert ref_circuit_step(CB_CLOSED, CEV_HANG_FAILURE, 0, 0, 0) == (0, CB_OPEN, 0, ERR_TARGET_DEGRADED)
    assert ref_circuit_step(CB_OPEN, CEV_TICK, 3, 3, 0) == (1, CB_OPEN, 3, ERR_TARGET_DEGRADED)
    assert ref_circuit_step(CB_OPEN, CEV_TICK, 3, 3, 1) == (1, CB_HALF_OPEN, 3, ERR_OK)
    assert ref_circuit_step(CB_HALF_OPEN, CEV_SUCCESS, 3, 3, 0) == (1, CB_CLOSED, 0, ERR_OK)
    assert ref_admission_gate(OP_HEALTH, 99, CB_OPEN) == (1, ERR_OK)
    assert ref_admission_gate(OP_CAPABILITIES_LIST, 99, 99) == (1, ERR_OK)
    assert ref_admission_gate(OP_TEST_WINDOW_TITLE, 1, CB_CLOSED) == (0, ERR_TARGET_BUSY)
    assert ref_admission_gate(OP_TEST_WINDOW_TITLE, 0, CB_OPEN) == (0, ERR_TARGET_DEGRADED)
    assert ref_identity_fence(2, 1, 1, 1) == (0, ERR_POLICY_DENIED)
    assert ref_identity_fence(1, 0, 1, 1) == (0, ERR_TARGET_UNAVAILABLE)
    assert ref_identity_fence(1, 1, 2, 1) == (0, ERR_TARGET_UNAVAILABLE)
    assert ref_identity_fence(1, 1, 7, 7) == (1, ERR_OK)
    assert ref_readiness_step(0, 1, 0, 0) == (RDY_PERMISSION_REQUIRED, 0, 0)
    assert ref_readiness_step(0, 0, 2, 0) == (RDY_APPROVAL_EXPIRING, 1, 0)
    assert ref_readiness_step(0, 0, 0, 1) == (RDY_DEGRADED, 0, 0)
    assert ref_readiness_step(0, 0, 0, 0) == (RDY_READY, 1, 1)


def check(binary):
    cases = build_cases()
    verify_oracle_invariants(cases)
    stdin_lines = "\n".join(
        f"{kind} " + " ".join(str(x) for x in inp) for kind, inp, _ in cases
    ) + "\n"
    actual = subprocess.run(
        [str(binary)], input=stdin_lines, text=True,
        stdout=subprocess.PIPE, timeout=30, check=True,
    ).stdout.splitlines()
    if len(actual) != len(cases):
        raise ValueError(f"row count mismatch: got {len(actual)}, want {len(cases)}")
    rows = []
    for idx, ((kind, inp, expected), line) in enumerate(zip(cases, actual)):
        want_line = f"{kind} " + " ".join(str(x) for x in expected)
        if line != want_line:
            raise ValueError(f"case {idx} ({kind} {inp}): got {line!r}, want {want_line!r}")
        rows.append({"machine": kind, "in": inp, "out": expected})
    return {
        "schema_version": 1,
        "machines": MACHINES,
        "counts": {m: sum(1 for r in rows if r["machine"] == m) for m in MACHINES},
        "cases": rows,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        c = build_cases()
        verify_oracle_invariants(c)
        counts = {m: sum(1 for k, _, _ in c if k == m) for m in MACHINES}
        print(json.dumps({"oracle_passed": True, "total_cases": len(c), "counts": counts}, indent=2))
        sys.exit(0)
    if not args.binary:
        parser.error("provide --binary or --self-test")
    print(json.dumps(check(args.binary)))
