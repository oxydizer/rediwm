#!/bin/sh
# Host test fixture for rediwm-dm (plans/greeter-handover.md, "Host test
# boots"): as `greeter_command` in /etc/rediwm/dm.conf, the first greeter of
# each boot exits after 2 s without drawing, while Plymouth's splash is held.
# rediwm-dm must then quit Plymouth with --retain-splash, blank the VT and
# start the next greeter without REDIWM_DM_SPLASH. Later greeters are real.
# Runs as the greeter user; the marker lives in its home.
marker=/var/lib/rediwm-greeter/crash-once
boot=$(cat /proc/sys/kernel/random/boot_id)
if [ "$(cat "$marker" 2>/dev/null)" != "$boot" ]; then
    echo "$boot" > "$marker"
    echo "greeter-crash-once: exiting before the greeter is ready" >&2
    sleep 2
    exit 1
fi
exec "${REDIWM_GREETER:-/usr/bin/rediwm}" --greeter
