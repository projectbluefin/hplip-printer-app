#!/usr/bin/env bash
# Watch /sys/bus/usb/devices for HP USB printers and run hp-firmware when the
# proprietary HPLIP plugin is installed for the bundled HPLIP version.
#
# Older HP LaserJets (1000, 1005, 1018, 1020, P1005-P1009, P1505, P1566-P1569)
# lose their firmware when powered off and need it re-uploaded every time they
# power on. Classic installs rely on HPLIP's udev rules and the Snap monitors
# udevadm; this OCI image runs no udev daemon, so this helper polls sysfs.
#
# A failed upload is logged and never stops the watcher or the print server.
set -uo pipefail
shopt -s nullglob

state_dir="${1:-${STATE_DIR:-/var/lib/hplip-printer-app}}"
plugin_dir="${state_dir}/plugin"
state_file="${state_dir}/hplip.state"
conf_file="${HPLIP_CONF_FILE:-/etc/hp/hplip.conf}"
sysfs_usb_dir="${HPLIP_USB_SYSFS_DIR:-/sys/bus/usb/devices}"
hp_firmware="${HPLIP_FIRMWARE_BIN:-hp-firmware}"
poll_interval="${HPLIP_FIRMWARE_POLL_INTERVAL:-5}"
settle_delay="${HPLIP_FIRMWARE_SETTLE_DELAY:-6}"
firmware_timeout="${HPLIP_FIRMWARE_TIMEOUT:-60}"
[[ "$poll_interval" =~ ^[0-9]+(\.[0-9]+)?$ ]] || poll_interval=5
[[ "$settle_delay" =~ ^[0-9]+(\.[0-9]+)?$ ]] || settle_delay=6

active_child_pid=
stopping=0
missing_firmware_bin_logged=0

log() {
  printf 'usb-firmware-watcher: %s\n' "$*" >&2
}

stop_watcher() {
  stopping=1
  trap - TERM INT
  if [[ -n "${active_child_pid:-}" ]]; then
    kill -TERM "$active_child_pid" 2>/dev/null || true
    wait "$active_child_pid" 2>/dev/null || true
    active_child_pid=
  fi
  exit 0
}
trap stop_watcher TERM INT

# Sleep while remaining immediately responsive to SIGTERM/SIGINT.
sleep_interruptible() {
  local seconds="$1"
  if [[ -z "$seconds" || "$seconds" =~ ^0+(\.0+)?$ ]]; then
    return 0
  fi
  sleep "$seconds" &
  active_child_pid="$!"
  wait "$active_child_pid" 2>/dev/null || true
  active_child_pid=
}

# Trim leading and trailing ASCII whitespace (including CR) into $REPLY.
trim_ws() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  REPLY="$s"
}

# ini_get <file> <section> <key>
# Stores the value of <key> in [<section>] (case-insensitive) in $REPLY.
# Returns 0 if found, 1 otherwise.
ini_get() {
  local file="$1" want_section="${2,,}" want_key="${3,,}"
  local fd line sec key in_section=0
  REPLY=""
  [[ -f "$file" ]] || return 1
  { exec {fd}<"$file"; } 2>/dev/null || return 1
  while IFS= read -r line <&"$fd" || [[ -n "$line" ]]; do
    trim_ws "$line"
    line="$REPLY"
    [[ -n "$line" ]] || continue
    case "$line" in
      '['*']')
        sec="${line:1:${#line}-2}"
        trim_ws "$sec"
        if [[ "${REPLY,,}" == "$want_section" ]]; then
          in_section=1
        else
          in_section=0
        fi
        continue
        ;;
      '#'*|';'*)
        continue
        ;;
    esac
    (( in_section )) || continue
    [[ "$line" == *=* ]] || continue
    trim_ws "${line%%=*}"
    key="${REPLY,,}"
    [[ "$key" == "$want_key" ]] || continue
    trim_ws "${line#*=}"
    exec {fd}<&-
    return 0
  done
  exec {fd}<&-
  return 1
}

# Return 0 only when the proprietary plugin is installed for the bundled HPLIP
# version, matching hplip_plugin_status() in hplip-printer-app.c.
plugin_is_ready() {
  local installed version
  [[ -d "$plugin_dir" ]] || return 1
  ini_get "$state_file" plugin installed || return 1
  installed="$REPLY"
  [[ "$installed" =~ ^0*[1-9][0-9]*$ ]] || return 1
  ini_get "$state_file" plugin version || return 1
  version="$REPLY"
  [[ -n "$version" && "${version,,}" == "${hplip_version,,}" ]]
}

# Read the first line of a sysfs attribute into $REPLY without forking.
read_sysfs_attr() {
  local fd line=""
  REPLY=""
  { exec {fd}<"$1"; } 2>/dev/null || return 1
  IFS= read -r line <&"$fd" || true
  exec {fd}<&-
  trim_ws "$line"
  [[ -n "$REPLY" ]]
}

# Return 0 if USB device $1 (basename $2) has a printer interface (class 7,
# subclass 1), matching the Snap's ID_USB_INTERFACES='*:0701??:*' filter.
device_has_printer_interface() {
  local dev_dir="$1" dev_name="$2"
  local iface iface_class iface_subclass
  for iface in "$dev_dir/${dev_name}:"* "$sysfs_usb_dir/${dev_name}:"*; do
    [[ -d "$iface" ]] || continue
    read_sysfs_attr "$iface/bInterfaceClass" || continue
    iface_class="${REPLY,,}"
    [[ "$iface_class" == "07" || "$iface_class" == "7" ]] || continue
    read_sysfs_attr "$iface/bInterfaceSubClass" || continue
    iface_subclass="${REPLY,,}"
    if [[ "$iface_subclass" == "01" || "$iface_subclass" == "1" ]]; then
      return 0
    fi
  done
  return 1
}

# Populate the associative array `present` with "BBB:DDD" keys for currently
# connected HP (vendor 03f0) USB printers.
scan_hp_usb_printers() {
  local dev name busnum devnum bus_dev
  present=()
  [[ -d "$sysfs_usb_dir" ]] || return 0
  for dev in "$sysfs_usb_dir"/*; do
    [[ -d "$dev" ]] || continue
    name="${dev##*/}"
    # Interface entries (<dev>:<cfg>.<iface>) sit beside device entries in
    # /sys/bus/usb/devices; inspect whole USB devices only.
    [[ "$name" == *:* ]] && continue
    read_sysfs_attr "$dev/idVendor" || continue
    [[ "${REPLY,,}" == "03f0" ]] || continue
    device_has_printer_interface "$dev" "$name" || continue
    read_sysfs_attr "$dev/busnum" || continue
    busnum="$REPLY"
    read_sysfs_attr "$dev/devnum" || continue
    devnum="$REPLY"
    [[ "$busnum" =~ ^[0-9]+$ && "$devnum" =~ ^[0-9]+$ ]] || continue
    (( ${#busnum} <= 4 && ${#devnum} <= 4 )) || continue
    busnum=$((10#$busnum))
    devnum=$((10#$devnum))
    (( busnum >= 1 && busnum <= 999 && devnum >= 1 && devnum <= 999 )) || continue
    printf -v bus_dev '%03d:%03d' "$busnum" "$devnum"
    present["$bus_dev"]=1
  done
}

run_hp_firmware() {
  local bus_dev="$1" status=0
  if ! command -v "$hp_firmware" >/dev/null 2>&1; then
    if (( ! missing_firmware_bin_logged )); then
      log "cannot upload firmware: '${hp_firmware}' not found"
      missing_firmware_bin_logged=1
    fi
    return 0
  fi
  log "running hp-firmware for HP USB printer at ${bus_dev}"
  if [[ "$firmware_timeout" =~ ^0*[1-9][0-9]*$ ]] && command -v timeout >/dev/null 2>&1; then
    timeout "$firmware_timeout" "$hp_firmware" -n -s "$bus_dev" >&2 &
  else
    "$hp_firmware" -n -s "$bus_dev" >&2 &
  fi
  active_child_pid="$!"
  wait "$active_child_pid" || status=$?
  active_child_pid=
  if (( status != 0 )); then
    log "hp-firmware failed for USB device ${bus_dev} (exit ${status}); this is expected if the printer does not need a firmware upload"
  fi
  return 0
}

if ! ini_get "$conf_file" hplip version || [[ -z "$REPLY" ]]; then
  log "cannot determine HPLIP version from ${conf_file}; USB firmware watcher disabled"
  exit 0
fi
hplip_version="$REPLY"

declare -A seen=()
declare -A present=()

while (( ! stopping )); do
  if ! plugin_is_ready; then
    seen=()
    sleep_interruptible "$poll_interval"
    continue
  fi

  scan_hp_usb_printers

  for bus_dev in "${!seen[@]}"; do
    if [[ -z "${present[$bus_dev]+x}" ]]; then
      unset 'seen[$bus_dev]'
    fi
  done

  new_devices=()
  for bus_dev in "${!present[@]}"; do
    if [[ -z "${seen[$bus_dev]+x}" ]]; then
      new_devices+=("$bus_dev")
    fi
  done

  if (( ${#new_devices[@]} > 0 )); then
    if (( ${#new_devices[@]} > 1 )); then
      IFS=$'\n' read -r -d '' -a new_devices < <(printf '%s\n' "${new_devices[@]}" | sort && printf '\0') || true
    fi

    # Wait briefly before sending firmware so a newly powered-on printer finishes
    # USB initialization (matches the Snap's 6-second wait).
    sleep_interruptible "$settle_delay"

    if ! plugin_is_ready; then
      seen=()
      continue
    fi

    scan_hp_usb_printers
    for bus_dev in "${!seen[@]}"; do
      if [[ -z "${present[$bus_dev]+x}" ]]; then
        unset 'seen[$bus_dev]'
      fi
    done

    for bus_dev in "${new_devices[@]}"; do
      if ! plugin_is_ready; then
        seen=()
        break
      fi
      [[ -n "${present[$bus_dev]+x}" ]] || continue
      seen["$bus_dev"]=1
      run_hp_firmware "$bus_dev"
    done
  fi

  sleep_interruptible "$poll_interval"
done
