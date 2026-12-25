"""Validate actual client upload evidence, not hypothetical GPU time."""


def coverage(rows, mode):
    if len(rows) != 1:
        raise RuntimeError("missing or repeated GLES upload summary")
    values = dict((k, int(v)) for k, v in (word.split("=", 1) for word in rows[0].split()[1:]))
    required = {"uploads", "bytes", "eligible", "eligible_bytes", "patch_bytes", "identical", "failed"}
    if set(values) != required or min(values.values()) < 0 or values["failed"]:
        raise RuntimeError("invalid upload accounting")
    if (values["uploads"] < 235 or values["bytes"] < 235 * 320 * 240 * 4 or
            values["eligible"] > values["uploads"] or values["eligible_bytes"] > values["bytes"] or
            values["patch_bytes"] > values["eligible_bytes"] or values["identical"] > values["eligible"]):
        raise RuntimeError("insufficient or inconsistent client first-use uploads")
    if mode == "small":
        if values["eligible"] < 230 or values["patch_bytes"] < 230 * 16 * 16 * 4:
            raise RuntimeError("exact predecessor and patch evidence not sufficiently exercised")
        if values["patch_bytes"] * 100 > values["eligible_bytes"] * 2:
            raise RuntimeError("unexpectedly large bounding patches")
    if mode == "full" and values["eligible"] >= 120:
        raise RuntimeError("full damage unexpectedly qualified for partial upload")
    potential = values["eligible_bytes"] - values["patch_bytes"]
    return f"shm-upload-PASS mode={mode} uploads={values['uploads']} eligible={values['eligible']} actual_bytes={values['bytes']} potential_avoided_bytes={potential} upper_bound_percent={100*potential/values['bytes']:.2f}"


def actual_coverage(probe_rows, rows, mode, enabled, proof=False, retired=False):
    if len(rows) != 1:
        raise RuntimeError("missing actual transfer summary")
    data = dict((k, int(v)) for k, v in (word.split("=", 1) for word in rows[0].split()[1:]))
    probe = dict((k, int(v)) for k, v in (word.split("=", 1) for word in probe_rows[0].split()[1:]))
    if set(data) != {"partial", "actual_bytes", "gpu_copy_bytes", "proofs", "proof_failed"} or min(data.values()) < 0:
        raise RuntimeError("invalid actual transfer evidence")
    if data["proof_failed"] or (proof and data["proofs"] != data["partial"]) or (not proof and data["proofs"]):
        raise RuntimeError("source or destination proof missing or failed")
    if enabled and mode == "small":
        if data["partial"] < (216 if retired else 230) or data["actual_bytes"] >= probe["bytes"] * (15 if retired else 10) // 100:
            raise RuntimeError("partial upload did not avoid actual CPU transfer")
        if retired and data["gpu_copy_bytes"]:
            raise RuntimeError("retired upload unexpectedly copied GPU storage")
        if not retired and data["gpu_copy_bytes"] < data["partial"] * 320 * 240 * 4:
            raise RuntimeError("missing full GPU copy accounting")
    elif data["partial"] or data["gpu_copy_bytes"] or data["actual_bytes"] != probe["bytes"]:
        raise RuntimeError("unexpected partial upload in full/baseline control")
    return (f"shm-actual-PASS partial={data['partial']} actual_bytes={data['actual_bytes']} "
            f"gpu_copy_bytes={data['gpu_copy_bytes']} proofs={data['proofs']}")


def retired_coverage(rows, actual, mode, proof=False):
    if len(rows) != 1 or len(actual) != 1:
        raise RuntimeError("missing retirement accounting")
    values = dict((k, int(v)) for k, v in (word.split("=", 1) for word in rows[0].split()[1:]))
    upload = dict((k, int(v)) for k, v in (word.split("=", 1) for word in actual[0].split()[1:]))
    required = {"offers", "retired", "attempts", "claimed", "older", "patched", "patch_failed", "busy", "invalid",
                "evictions", "peak_entries", "peak_bytes", "remaining_entries", "remaining_bytes", "proof_failed"}
    if set(values) != required or min(values.values()) < 0:
        raise RuntimeError("wrong retirement accounting")
    if (values["retired"] > values["offers"] or values["claimed"] > values["retired"] or
            values["older"] > values["claimed"] or values["claimed"] != values["patched"] + values["patch_failed"] or values["patched"] != upload["partial"] or
            values["attempts"] < 235 or values["proof_failed"] or values["patch_failed"] or
            values["remaining_entries"] or values["remaining_bytes"] or values["peak_entries"] > 8 or
            values["peak_bytes"] > 16 * 1024 * 1024 or upload["gpu_copy_bytes"]):
        raise RuntimeError("retired ownership, transfer or bounds failure")
    if mode == "small" and (values["patched"] < 216 or values["peak_entries"] < 1):
        raise RuntimeError("insufficient fence-completed reuse")
    if proof and values["older"] != values["patched"]:
        raise RuntimeError("physical proof did not exercise older-revision dirty unions")
    if mode == "full" and values["claimed"]:
        raise RuntimeError("full damage incorrectly reused")
    return f"shm-retired-PASS patched={values['patched']} older={values['older']} busy={values['busy']} invalid={values['invalid']} peak_entries={values['peak_entries']} peak_bytes={values['peak_bytes']}"
