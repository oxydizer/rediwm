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
