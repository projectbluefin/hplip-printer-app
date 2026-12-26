#!/usr/bin/env bash
# Exercise files/usb-firmware-watcher.sh against a synthetic /sys/bus/usb/devices
# tree and stub hp-firmware without hardware or an OCI image build.
#
# Named entrypoint-*.sh so `just check-entrypoint` runs it automatically.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
watcher="$root/files/usb-firmware-watcher.sh"

if [ ! -x "$watcher" ]; then
    printf 'tests/entrypoint-firmware-watcher.sh: %s not found or not executable\n' "$watcher" >&2
    exit 1
fi

work="$(mktemp -d)"
watcher_pid=""
cleanup() {
    if [ -n "${watcher_pid:-}" ]; then
        kill -TERM "$watcher_pid" 2>/dev/null || true
        wait "$watcher_pid" 2>/dev/null || true
        watcher_pid=""
    fi
    rm -rf "$work"
}
trap cleanup EXIT

failures=0
report() {
    printf 'FAIL: %s\n' "$1" >&2
    failures=$((failures + 1))
}

# create_usb_device <sysfs_dir> <name> <vendor> <busnum> <devnum> [class:subclass ...]
# Creates a synthetic USB device directory with nested <name>:1.<idx> interface
# directories, matching Linux /sys/bus/usb/devices.
create_usb_device() {
    local sysfs="$1" name="$2" vendor="$3" busnum="$4" devnum="$5"
    shift 5
    local dev="$sysfs/$name" idx=0 spec cls sub
    mkdir -p "$dev"
    printf '%s\n' "$vendor" >"$dev/idVendor"
    printf '%s\n' "$busnum" >"$dev/busnum"
    printf '%s\n' "$devnum" >"$dev/devnum"
    for spec in "$@"; do
        cls="${spec%%:*}"
        sub="${spec#*:}"
        mkdir -p "$dev/${name}:1.${idx}"
        printf '%s\n' "$cls" >"$dev/${name}:1.${idx}/bInterfaceClass"
        printf '%s\n' "$sub" >"$dev/${name}:1.${idx}/bInterfaceSubClass"
        # Mirror the top-level interface symlink Linux creates in /sys/bus/usb/devices.
        ln -snf "${name}/${name}:1.${idx}" "$sysfs/${name}:1.${idx}"
        idx=$((idx + 1))
    done
}

remove_usb_device() {
    local sysfs="$1" name="$2"
    rm -rf "${sysfs:?}/${name:?}" "${sysfs:?}/${name:?}:"*
}

# wait_for_lines <file> <count> [max_tenths]
wait_for_lines() {
    local file="$1" want="$2" max="${3:-40}" count=0 i
    for ((i = 0; i < max; i++)); do
        if [ -f "$file" ]; then
            count="$(wc -l <"$file")"
            if [ "$count" -ge "$want" ]; then
                return 0
            fi
        fi
        sleep 0.05
    done
    return 1
}

stop_watcher_bg() {
    local status=0
    if [ -n "${watcher_pid:-}" ]; then
        kill -TERM "$watcher_pid" 2>/dev/null || true
        wait "$watcher_pid" || status=$?
        watcher_pid=""
    fi
    return "$status"
}

write_stub_firmware() {
    local bin_dir="$1" log_file="$2" extra="${3:-}"
    mkdir -p "$bin_dir"
    {
        printf '#!/usr/bin/env bash\n'
        printf 'printf '\''%%s\\n'\'' "$*" >>%q\n' "$log_file"
        if [ -n "$extra" ]; then
            printf '%s\n' "$extra"
        fi
    } >"$bin_dir/hp-firmware"
    chmod +x "$bin_dir/hp-firmware"
}

# --- 1. Unreadable/missing hplip.conf logs and exits 0 cleanly ---------------
case_dir="$work/missing-conf"
mkdir -p "$case_dir/state" "$case_dir/sysfs"
status=0
err="$(HPLIP_CONF_FILE="$case_dir/no-such.conf" \
    HPLIP_USB_SYSFS_DIR="$case_dir/sysfs" \
    timeout 10 "$watcher" "$case_dir/state" 2>&1)" || status=$?
if [ "$status" != 0 ]; then
    report "missing hplip.conf: exited $status, expected 0"
elif [[ "$err" != *"cannot determine HPLIP version"* ]]; then
    report "missing hplip.conf: unexpected stderr '$err'"
else
    printf 'ok: missing hplip.conf logs once and exits 0 cleanly\n'
fi

# --- 2. Plugin readiness gate (only matching installed version triggers) -----
case_dir="$work/plugin-gate"
mkdir -p "$case_dir/state" "$case_dir/sysfs" "$case_dir/bin"
printf '[other]\nversion = 9.9.9\n[hplip]\nversion = 3.26.4\n' >"$case_dir/hplip.conf"
create_usb_device "$case_dir/sysfs" 1-2 03f0 1 4 07:01
calls="$case_dir/calls.log"
: >"$calls"
write_stub_firmware "$case_dir/bin" "$calls"

PATH="$case_dir/bin:$PATH" \
HPLIP_CONF_FILE="$case_dir/hplip.conf" \
HPLIP_USB_SYSFS_DIR="$case_dir/sysfs" \
HPLIP_FIRMWARE_POLL_INTERVAL=0.05 \
HPLIP_FIRMWARE_SETTLE_DELAY=0 \
"$watcher" "$case_dir/state" 2>"$case_dir/stderr.log" &
watcher_pid=$!

# Try invalid/not-ready plugin states; none may invoke hp-firmware.
sleep 0.15
mkdir -p "$case_dir/state/plugin"
for state_body in \
    '[plugin]\ninstalled = 0\nversion = 3.26.4\n' \
    '[plugin]\ninstalled = yes\nversion = 3.26.4\n' \
    '[plugin]\ninstalled = 1\nversion = 3.26.3\n' \
    '[plugin]\ninstalled = 1\nversion = 3.26.40\n' \
    '[other]\ninstalled = 1\nversion = 3.26.4\n[plugin]\n' \
    '[plugin]\ninstalled = 1\nversion =\n'; do
    printf '%b' "$state_body" >"$case_dir/state/hplip.state"
    sleep 0.12
done

if [ -s "$calls" ]; then
    report "plugin gate: hp-firmware ran before valid plugin install: $(cat "$calls")"
else
    printf 'ok: does nothing until plugin is installed for the bundled HPLIP version\n'
fi

# Now install a valid plugin state (with CRLF and different case) while running.
printf '[plugin]\r\ninstalled = 1\r\neula = 1\r\nversion = 3.26.4\r\n' >"$case_dir/state/hplip.state"
if ! wait_for_lines "$calls" 1; then
    report "plugin install: hp-firmware was not invoked after plugin became ready"
elif [ "$(cat "$calls")" != "-n -s 001:004" ]; then
    report "plugin install: expected '-n -s 001:004', got '$(cat "$calls")'"
else
    printf 'ok: uploads firmware once plugin becomes installed for the bundled version\n'
fi

# Leave connected across several polls; must NOT re-run for the same BBB:DDD.
sleep 0.25
if [ "$(wc -l <"$calls")" -ne 1 ]; then
    report "deduplication: expected 1 call, got $(wc -l <"$calls"): $(cat "$calls")"
else
    printf 'ok: does not re-run hp-firmware while the same device stays connected\n'
fi

# Hot-plug a second HP printer (leading-zero busnum/devnum 08/09 -> octal trap)
# plus non-matching USB devices (non-HP printer, HP HID, HP wrong subclass,
# root hub, hostile sysfs input) and a composite HP MFP.
canary="$case_dir/canary"
create_usb_device "$case_dir/sysfs" usb1 1d6b 1 1 09:00
create_usb_device "$case_dir/sysfs" 1-3 04f9 1 5 07:01
create_usb_device "$case_dir/sysfs" 1-4 03f0 1 6 03:01
create_usb_device "$case_dir/sysfs" 1-5 03f0 1 7 07:02
create_usb_device "$case_dir/sysfs" 1-6 03f0 08 09 ff:ff 07:01 08:06
mkdir -p "$case_dir/sysfs/1-7/1-7:1.0"
printf '03f0\n' >"$case_dir/sysfs/1-7/idVendor"
# shellcheck disable=SC2016
printf '$(touch %s)\n' "$canary" >"$case_dir/sysfs/1-7/busnum"
printf '1;touch %s\n' "$canary" >"$case_dir/sysfs/1-7/devnum"
printf '07\n' >"$case_dir/sysfs/1-7/1-7:1.0/bInterfaceClass"
printf '01\n' >"$case_dir/sysfs/1-7/1-7:1.0/bInterfaceSubClass"
# Flat sibling interface layout (no nested dir inside device dir).
mkdir -p "$case_dir/sysfs/2-1" "$case_dir/sysfs/2-1:1.0"
printf '03F0\n' >"$case_dir/sysfs/2-1/idVendor"
printf '2\n' >"$case_dir/sysfs/2-1/busnum"
printf '12\n' >"$case_dir/sysfs/2-1/devnum"
printf '07\n' >"$case_dir/sysfs/2-1:1.0/bInterfaceClass"
printf '01\n' >"$case_dir/sysfs/2-1:1.0/bInterfaceSubClass"

if ! wait_for_lines "$calls" 3; then
    report "filtering/hotplug: expected 3 total calls, got $(wc -l <"$calls"): $(cat "$calls")"
else
    sleep 0.2
    # The watcher may poll between the two printers created above and upload
    # them in either order, so compare the set of calls.
    got="$(LC_ALL=C sort "$calls")"
    want=$'-n -s 001:004\n-n -s 002:012\n-n -s 008:009'
    if [ "$got" != "$want" ]; then
        report "filtering/hotplug: expected [$want], got [$got]"
    elif [ -e "$canary" ]; then
        report "hostile sysfs: command injection created canary file"
    else
        printf 'ok: filters HP printer interfaces accurately, handles composite/octal/hostile sysfs\n'
    fi
fi

# Disconnect and reconnect (same BBB:DDD and new devnum) must trigger again.
remove_usb_device "$case_dir/sysfs" 1-2
sleep 0.15
create_usb_device "$case_dir/sysfs" 1-2 03f0 1 4 07:01
if ! wait_for_lines "$calls" 4; then
    report "reconnect same bus:dev: hp-firmware did not run again"
elif [ "$(tail -n 1 "$calls")" != "-n -s 001:004" ]; then
    report "reconnect same bus:dev: expected '-n -s 001:004', got '$(tail -n 1 "$calls")'"
else
    printf 'ok: re-uploads firmware after a device disconnects and reconnects\n'
fi

# Uninstall plugin -> newly plugged device ignored; reinstall -> uploaded again.
printf '[plugin]\ninstalled = 0\n' >"$case_dir/state/hplip.state"
sleep 0.15
create_usb_device "$case_dir/sysfs" 1-9 03f0 1 20 07:01
sleep 0.2
if [ "$(wc -l <"$calls")" -ne 4 ]; then
    report "plugin uninstall: hp-firmware ran while plugin was uninstalled: $(cat "$calls")"
else
    printf 'ok: stops uploading after plugin is uninstalled\n'
fi

printf '[plugin]\ninstalled = 1\nversion = 3.26.4\n' >"$case_dir/state/hplip.state"
if ! wait_for_lines "$calls" 8; then
    report "plugin reinstall: expected all 4 connected HP printers to be checked again, got $(wc -l <"$calls")"
else
    printf 'ok: re-checks connected HP printers after plugin is reinstalled\n'
fi

if ! stop_watcher_bg; then
    report "shutdown while sleeping: watcher exited non-zero"
else
    printf 'ok: SIGTERM stops the watcher cleanly while sleeping\n'
fi

# --- 3. Settle delay & disconnect during settle delay ------------------------
case_dir="$work/settle"
mkdir -p "$case_dir/state/plugin" "$case_dir/sysfs" "$case_dir/bin"
printf '[hplip]\nversion = 3.26.4A\n' >"$case_dir/hplip.conf"
printf '[plugin]\ninstalled = 1\nversion = 3.26.4a\n' >"$case_dir/state/hplip.state"
calls="$case_dir/calls.log"
: >"$calls"
write_stub_firmware "$case_dir/bin" "$calls"

PATH="$case_dir/bin:$PATH" \
HPLIP_CONF_FILE="$case_dir/hplip.conf" \
HPLIP_USB_SYSFS_DIR="$case_dir/sysfs" \
HPLIP_FIRMWARE_POLL_INTERVAL=0.05 \
HPLIP_FIRMWARE_SETTLE_DELAY=0.3 \
"$watcher" "$case_dir/state" 2>"$case_dir/stderr.log" &
watcher_pid=$!

# Plug a device and unplug it before the 0.3s settle delay expires.
create_usb_device "$case_dir/sysfs" 1-2 03f0 1 11 07:01
sleep 0.1
remove_usb_device "$case_dir/sysfs" 1-2
sleep 0.35
if [ -s "$calls" ]; then
    report "settle delay: hp-firmware ran for a device removed during settle delay: $(cat "$calls")"
else
    printf 'ok: skips hp-firmware when a device disappears during the settle delay\n'
fi

# Plug a device that stays; verify case-insensitive version match and upload.
create_usb_device "$case_dir/sysfs" 1-2 03f0 1 12 07:01
if ! wait_for_lines "$calls" 1 40; then
    report "settle delay: hp-firmware did not run after settle delay"
elif [ "$(cat "$calls")" != "-n -s 001:012" ]; then
    report "settle delay: expected '-n -s 001:012', got '$(cat "$calls")'"
else
    printf 'ok: runs hp-firmware after the settle delay (and matches version case-insensitively)\n'
fi
stop_watcher_bg || report "settle test: watcher exited non-zero on SIGTERM"

# --- 4. Failed upload is logged and never stops the watcher ------------------
case_dir="$work/failure"
mkdir -p "$case_dir/state/plugin" "$case_dir/sysfs" "$case_dir/bin"
printf '[hplip]\nversion = 3.26.4\n' >"$case_dir/hplip.conf"
printf '[plugin]\ninstalled = 1\nversion = 3.26.4\n' >"$case_dir/state/hplip.state"
calls="$case_dir/calls.log"
: >"$calls"
write_stub_firmware "$case_dir/bin" "$calls" '
if [[ "$*" == *"001:004"* ]]; then
    echo "simulated USB upload error" >&2
    exit 1
fi
exit 0
'
create_usb_device "$case_dir/sysfs" 1-2 03f0 1 4 07:01

PATH="$case_dir/bin:$PATH" \
HPLIP_CONF_FILE="$case_dir/hplip.conf" \
HPLIP_USB_SYSFS_DIR="$case_dir/sysfs" \
HPLIP_FIRMWARE_POLL_INTERVAL=0.05 \
HPLIP_FIRMWARE_SETTLE_DELAY=0 \
"$watcher" "$case_dir/state" 2>"$case_dir/stderr.log" &
watcher_pid=$!

if ! wait_for_lines "$calls" 1; then
    report "failed upload: hp-firmware was not called for failing device"
fi
sleep 0.2
if ! kill -0 "$watcher_pid" 2>/dev/null; then
    report "failed upload: watcher exited after hp-firmware failed"
elif [ "$(wc -l <"$calls")" -ne 1 ]; then
    report "failed upload: retried the same failing device $(wc -l <"$calls") times"
elif ! grep -q 'hp-firmware failed for USB device 001:004 (exit 1); this is expected if the printer does not need a firmware upload' "$case_dir/stderr.log"; then
    report "failed upload: failure was not logged to stderr: $(cat "$case_dir/stderr.log")"
elif ! grep -q 'simulated USB upload error' "$case_dir/stderr.log"; then
    report "failed upload: hp-firmware stderr was not forwarded: $(cat "$case_dir/stderr.log")"
else
    # Verify watcher still handles subsequent devices after a failure.
    create_usb_device "$case_dir/sysfs" 1-3 03f0 1 5 07:01
    if ! wait_for_lines "$calls" 2; then
        report "failed upload: watcher did not process a subsequent printer after a failure"
    elif [ "$(tail -n 1 "$calls")" != "-n -s 001:005" ]; then
        report "failed upload: expected '-n -s 001:005', got '$(tail -n 1 "$calls")'"
    else
        printf 'ok: failed upload is logged, does not retry in a loop, and keeps watching\n'
    fi
fi
stop_watcher_bg || report "failure test: watcher exited non-zero on SIGTERM"

# --- 5. SIGTERM while hp-firmware is running stops the child promptly --------
case_dir="$work/inflight-term"
mkdir -p "$case_dir/state/plugin" "$case_dir/sysfs" "$case_dir/bin"
printf '[hplip]\nversion = 3.26.4\n' >"$case_dir/hplip.conf"
printf '[plugin]\ninstalled = 1\nversion = 3.26.4\n' >"$case_dir/state/hplip.state"
calls="$case_dir/calls.log"
child_events="$case_dir/child.events"
: >"$calls"
: >"$child_events"
write_stub_firmware "$case_dir/bin" "$calls" "
trap 'printf \"child-terminated\\n\" >>\"$child_events\"; exit 0' TERM
sleep 30 &
wait
"
create_usb_device "$case_dir/sysfs" 1-2 03f0 1 4 07:01

PATH="$case_dir/bin:$PATH" \
HPLIP_CONF_FILE="$case_dir/hplip.conf" \
HPLIP_USB_SYSFS_DIR="$case_dir/sysfs" \
HPLIP_FIRMWARE_POLL_INTERVAL=0.05 \
HPLIP_FIRMWARE_SETTLE_DELAY=0 \
"$watcher" "$case_dir/state" 2>"$case_dir/stderr.log" &
watcher_pid=$!

if ! wait_for_lines "$calls" 1; then
    report "in-flight SIGTERM: stub hp-firmware never started"
else
    sleep 0.1
    start_s=$SECONDS
    stop_status=0
    stop_watcher_bg || stop_status=$?
    elapsed=$((SECONDS - start_s))
    if [ "$stop_status" != 0 ]; then
        report "in-flight SIGTERM: watcher exited $stop_status, expected 0"
    elif [ "$elapsed" -ge 5 ]; then
        report "in-flight SIGTERM: watcher took ${elapsed}s to stop"
    elif [ "$(cat "$child_events")" != "child-terminated" ]; then
        report "in-flight SIGTERM: child did not receive SIGTERM (events: '$(cat "$child_events")')"
    else
        printf 'ok: SIGTERM stops an in-flight hp-firmware child promptly and exits 0\n'
    fi
fi

if [ "$failures" -ne 0 ]; then
    printf 'tests/entrypoint-firmware-watcher.sh: %d failure(s)\n' "$failures" >&2
    exit 1
fi
printf 'All USB firmware watcher checks passed\n'
