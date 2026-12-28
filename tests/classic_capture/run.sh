set -euo pipefail
umask 077
node=${1:-/dev/dri/renderD128}
if [[ ! $node =~ ^/dev/dri/renderD[0-9]+$ || ! -c $node || ! -r $node || ! -w $node ]]; then
    echo "A readable and writable DRM render node is required" >&2
    exit 1
fi
scratch=$(mktemp -d /tmp/redi-classic.XXXXXXXX)
root=$scratch
trap 'rm -rf -- "$root"' EXIT
# A timeout is a failed run. Only matching successful presents advance phases.
for reason in lock deactivate focus; do
    scratch="$root/$reason"
    mkdir -p "$scratch/home" "$scratch/run"
    cd "$scratch"
    env -i DBUS_SYSTEM_BUS_ADDRESS="unix:path=$scratch/no-system-bus" PATH="$fixture_path" HOME="$scratch/home" XDG_RUNTIME_DIR="$scratch/run" \
        XDG_CONFIG_HOME="$scratch/config" XDG_DATA_HOME="$scratch/data" \
        XDG_STATE_HOME="$scratch/state" XDG_CACHE_HOME="$scratch/cache" \
        FONTCONFIG_FILE="$fixture_fonts" XDG_DATA_DIRS="$fixture_share" \
        REDIWM_PRIVATE_FIXTURE=classic-capture REDIWM_PRIVATE_LIFECYCLE="$reason" WLR_BACKENDS=headless WLR_HEADLESS_OUTPUTS=2 \
        WLR_RENDERER=gles2 WLR_RENDERER_ALLOW_SOFTWARE=1 WLR_RENDER_DRM_DEVICE="$node" \
        REDIWM_SCALE=1 REDIWM_FILES_DEVICES=0 \
        timeout --kill-after=5s 60s "$fixture_bin" 2>&1 | tee "$scratch/log"
    grep -Fx 'CLASSIC_FENCE_OK blocked=true heads=2 rejected=2' "$scratch/log"
    grep -Fx 'CLASSIC_MASK_OK shown=2 clean=2 released=2' "$scratch/log"
    grep -Fx 'CLASSIC_ISOLATION_OK keys=6 modifiers=6 synthetic_candidate=false' "$scratch/log"
    grep -Fx 'CLASSIC_SEAT_OK empty=2 synthetic_rejected=6 revoked=true drained=true' "$scratch/log"
    grep -Fx "CLASSIC_LIFECYCLE_OK cause=$reason revoked=true replay=0 drained=true" "$scratch/log"
done
