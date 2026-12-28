#!/usr/bin/env bash
set -euo pipefail

image=ghcr.io/projectbluefin/hplip-printer-app:build
name=hplip-printer-app-smoke
failure_name=hplip-printer-app-child-failure
invalid_name=hplip-printer-app-invalid-port
no_web_name=hplip-printer-app-no-web
listen_name=hplip-printer-app-listen-localhost
port="${PORT:-18030}"
sink_port="$((port + 1000))"
state="$(mktemp -d)"
recovery_state="$(mktemp -d)"
output="$(mktemp)"
cookies="$(mktemp)"
sink_pid=

cleanup() {
  podman rm -f "$name" "$failure_name" "$invalid_name" "$no_web_name" "$listen_name" >/dev/null 2>&1 || true
  if [[ -n "$sink_pid" ]]; then
    kill "$sink_pid" >/dev/null 2>&1 || true
    wait "$sink_pid" 2>/dev/null || true
  fi
  podman unshare rm -rf "$state" "$recovery_state"
  rm -f "$output" "$cookies"
}
trap cleanup EXIT

wait_for_http() {
  local expected_port="$1" response
  for _ in $(seq 1 90); do
    if response="$(curl --fail --silent "http://127.0.0.1:${expected_port}/" 2>/dev/null)" &&
       [[ "$response" == *'<title>HPLIP Printer Application</title>'* ]]; then
      return 0
    fi
    sleep 1
  done
  podman logs "$name" >&2 || true
  return 1
}

podman run --rm --entrypoint /usr/bin/bash "$image" -c '
  set -euo pipefail
  for bin in /usr/bin/hplip-printer-app /usr/bin/gs /usr/bin/gpg \
    /usr/bin/hp-probe /usr/bin/hp-firmware \
    /usr/libexec/hplip-printer-app/usb-firmware-watcher \
    /usr/lib/cups/backend/hp /usr/lib/cups/backend/HP \
    /usr/lib/cups/backend/socket /usr/lib/cups/filter/hpcups \
    /usr/lib/cups/filter/hpps; do
    test -x "$bin"
  done
  PYTHONPATH=/usr/share/hplip /usr/bin/hp-firmware -h >/dev/null
  for bin in /usr/bin/hplip-printer-app /usr/lib/cups/backend/hp \
    /usr/lib/cups/filter/hpcups /usr/lib/cups/filter/hpps; do
    [[ "$(ldd "$bin")" != *"not found"* ]]
  done
  test -s /usr/share/ppd/hplip/HP/hp-deskjet_990c.ppd.gz
  test -s /usr/share/ppd/hplip/HP/hp-color_laserjet-ps.ppd.gz
  test -s /usr/share/hplip-printer-app/testpage.pdf
  test -s /usr/share/hplip/signing-key.asc
  test ! -e /var/lib/hplip-printer-app/plugin
  test ! -x /usr/bin/cupsd
  test ! -x /usr/bin/gcc
  test ! -x /usr/bin/apt-get
'

podman unshare chown 65532:65532 "$state"
python3 tests/socket-sink.py "$sink_port" "$output" &
sink_pid=$!
podman run -d --name "$name" --network host -e PORT="$port" \
  -v "$state:/var/lib/hplip-printer-app:Z" "$image" >/dev/null
wait_for_http "$port"
curl --insecure --fail --silent "https://127.0.0.1:${port}/" | grep -q '<title>HPLIP Printer Application</title>'
podman exec "$name" /usr/bin/bash -c '
  set -euo pipefail
  test "$(id -u):$(id -g)" = 65532:65532
  test -d /var/lib/hplip-printer-app/ppd
  test -d /var/lib/hplip-printer-app/cups/ssl
  # The plugin verifier imports the packaged key offline into a private
  # 0700 home on the volume; it must be the pinned HP primary key.
  gnupg=/var/lib/hplip-printer-app/plugin-gnupg-smoke
  mkdir -m 0700 "$gnupg"
  gpg --no-options --batch --no-tty --no-autostart --homedir "$gnupg" --status-fd 1 \
    --import -- /usr/share/hplip-printer-app/hplip-plugin-signing-key-2025.asc |
    grep "^\[GNUPG:\] IMPORT_OK [0-9]* 82FFA7C6AA7411D934BDE173AC69536A2CF3A243" >/dev/null
  rm -rf "$gnupg"
  # Exercise the archive tools in the unprivileged runtime, not the build image.
  mkdir -p /var/lib/hplip-printer-app/archive-smoke/source /var/lib/hplip-printer-app/archive-smoke/output
  printf license > /var/lib/hplip-printer-app/archive-smoke/source/license.txt
  printf library > /var/lib/hplip-printer-app/archive-smoke/source/lj-x86_64.so
  tar -C /var/lib/hplip-printer-app/archive-smoke/source -czf /var/lib/hplip-printer-app/archive-smoke/plugin.tar.gz .
  cd /var/lib/hplip-printer-app/archive-smoke/output
  gzip -cd ../plugin.tar.gz | tar xf - --no-same-owner
  test "$(cat license.txt)" = license
  test "$(cat lj-x86_64.so)" = library
  rm -rf /var/lib/hplip-printer-app/archive-smoke
  test -s /var/lib/hplip-printer-app/usb/org.cups.usb-quirks
'

system_uri="ipp://127.0.0.1:${port}/ipp/system"
printer_uri="ipp://127.0.0.1:${port}/ipp/print/deskjet-test"
drivers="$(podman exec "$name" hplip-printer-app -u "$system_uri" drivers)"
model="$(printf '%s\n' "$drivers" | grep -i 'deskjet 990c' | sed -n '1s/[[:space:]].*//p')"
[[ -n "$model" ]]
podman exec "$name" hplip-printer-app -u "$system_uri" \
  -d deskjet-test -m "$model" -v "cups:socket://127.0.0.1:${sink_port}" add

page="$(curl --fail --silent --cookie-jar "$cookies" "http://127.0.0.1:${port}/deskjet-test/")"
session="${page#*name=\"session\" value=\"}"
session="${session%%\"*}"
[[ -n "$session" && "$session" != "$page" ]]
curl --fail --silent --cookie "$cookies" \
  --data-urlencode "session=$session" --data 'action=print-test-page' \
  "http://127.0.0.1:${port}/deskjet-test/" >/dev/null
for _ in $(seq 1 180); do
  [[ -s "$output" ]] && break
  sleep 0.5
done
if [[ ! -s "$output" ]]; then
  podman exec "$name" cat /var/lib/hplip-printer-app/hplip-printer-app.log >&2 || true
  printf 'FAIL: hpcups produced no socket bytes\n' >&2
  exit 1
fi
wait "$sink_pid"
sink_pid=
python3 - "$output" <<'PY'
from pathlib import Path
import sys

output = Path(sys.argv[1]).read_bytes()
assert b"\x1b*r" in output, "expected HPLIP PCL raster commands, not input PostScript"
assert not output.startswith(b"%!PS")
PY
jobs=
for _ in $(seq 1 120); do
  jobs="$(podman exec "$name" hplip-printer-app -u "$printer_uri" jobs)"
  [[ "$jobs" == *completed* ]] && break
  sleep 0.5
done
[[ "$jobs" == *completed* ]]
podman exec "$name" /usr/bin/bash -c 'printf "# saved by user\n" > /var/lib/hplip-printer-app/cups/snmp.conf'

# A killed container keeps its D-Bus socket and Avahi PID file, and must still
# start again. PID 1 always exists, so recording it makes Avahi refuse to start
# every time the old file is left in place, not only when the PIDs repeat.
podman exec "$name" /usr/bin/bash -c '
  set -e
  test -S /run/dbus/system_bus_socket
  test -s /run/avahi-daemon/pid
  printf "1\n" > /run/avahi-daemon/pid
'
podman kill --signal KILL "$name" >/dev/null
kill_status="$(podman wait "$name")"
if [[ "$kill_status" -ne 137 ]]; then
  printf 'FAIL: killed container ended with status %s, expected 137\n' "$kill_status" >&2
  exit 1
fi
# Without the old files the restart below would prove nothing.
podman cp "$name:/run/avahi-daemon/pid" - >/dev/null
podman start "$name" >/dev/null
wait_for_http "$port"

podman stop --time 15 "$name" >/dev/null
[[ "$(podman inspect "$name" --format '{{.State.ExitCode}}')" == 143 ]]
podman rm "$name" >/dev/null
podman run -d --name "$name" --network host -e PORT="$port" \
  -v "$state:/var/lib/hplip-printer-app:Z" "$image" >/dev/null
wait_for_http "$port"
podman exec "$name" /usr/bin/bash -c '[[ "$(< /var/lib/hplip-printer-app/cups/snmp.conf)" == "# saved by user" ]]'
printers="$(podman exec "$name" hplip-printer-app -u "$system_uri" printers)"
[[ "$printers" == *deskjet-test* ]]
podman stop --time 15 "$name" >/dev/null
podman rm "$name" >/dev/null

podman run -d --name "$failure_name" --network host -e PORT="$port" \
  -v "$state:/var/lib/hplip-printer-app:Z" "$image" >/dev/null
wait_for_http "$port"
podman exec "$failure_name" /usr/bin/bash -c '
  for proc in /proc/[0-9]*; do
    read -r comm < "$proc/comm" || continue
    if [[ "$comm" == avahi-daemon ]]; then
      kill -TERM "${proc##*/}"
      exit 0
    fi
  done
  exit 1
'
for _ in $(seq 1 150); do
  [[ "$(podman inspect "$failure_name" --format '{{.State.Running}}')" == false ]] && break
  sleep 0.1
done
[[ "$(podman inspect "$failure_name" --format '{{.State.Running}}')" == false ]]
[[ "$(podman inspect "$failure_name" --format '{{.State.ExitCode}}')" != 0 ]]

status=0
podman run --name "$invalid_name" -e PORT=invalid "$image" >/dev/null 2>&1 || status=$?
[[ "$status" == 64 ]]

# no-web-interface must close every web route, including the plugin admin
# form this application registers itself and the log views PAPPL registers in
# papplSystemRun() regardless of the web interface, while IPP keeps working.
http_status() {
  local scheme="$1" path="$2" address="${3:-127.0.0.1}"
  curl --insecure --silent --output /dev/null --write-out '%{http_code}' \
    "${scheme}://${address}:${port}${path}" || true
}

# The host's own non-loopback IPv4 address (the source address of its default
# route), used to check what a listener serves beyond loopback. No packet is
# sent: connecting a UDP socket only selects the route.
host_address="$(python3 -c '
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.connect(("192.0.2.1", 9))
print(s.getsockname()[0])
')"
if [[ -z "$host_address" || "$host_address" == 127.* ]]; then
  printf 'FAIL: no non-loopback IPv4 address to check the listener against (got %s)\n' "${host_address:-nothing}" >&2
  exit 1
fi
podman run -d --name "$no_web_name" --network host -e PORT="$port" \
  -e PRINTER_APP_SERVER_OPTIONS=no-web-interface "$image" >/dev/null
for _ in $(seq 1 90); do
  [[ "$(http_status http /)" == 404 && "$(http_status https /)" == 404 ]] && break
  sleep 1
done
if [[ "$(http_status http /)" != 404 || "$(http_status https /)" != 404 ]]; then
  podman logs "$no_web_name" >&2 || true
  printf 'FAIL: listener did not answer (with 404) after starting with no-web-interface\n' >&2
  exit 1
fi
for scheme in http https; do
  for path in / /addprinter /config /network /security /plugin /logs /logfile.txt; do
    status="$(http_status "$scheme" "$path")"
    if [[ "$status" != 404 ]]; then
      printf 'FAIL: %s://127.0.0.1:%s%s returned %s with no-web-interface, expected 404\n' "$scheme" "$port" "$path" "$status" >&2
      exit 1
    fi
  done
done
# Without PRINTER_APP_LISTEN_HOSTNAME the listener also answers on the host's
# network address; this is the control for the restricted listener below.
# curl reports 000 when it cannot connect.
status="$(http_status http / "$host_address")"
if [[ "$status" == 000* ]]; then
  printf 'FAIL: unrestricted listener did not answer on %s:%s\n' "$host_address" "$port" >&2
  exit 1
fi
podman exec "$no_web_name" hplip-printer-app -u "$system_uri" printers >/dev/null
podman stop --time 15 "$no_web_name" >/dev/null
podman rm "$no_web_name" >/dev/null

# PRINTER_APP_LISTEN_HOSTNAME=localhost must bind the listener to loopback in
# the built image: the host still reaches it on 127.0.0.1, but the host's
# network address is refused. tests/entrypoint-auth.sh only checks the
# argument the entrypoint passes; this checks that PAPPL honours it.
podman run -d --name "$listen_name" --network host -e PORT="$port" \
  -e PRINTER_APP_LISTEN_HOSTNAME=localhost "$image" >/dev/null
if ! wait_for_http "$port"; then
  podman logs "$listen_name" >&2 || true
  printf 'FAIL: listener did not answer on 127.0.0.1:%s with PRINTER_APP_LISTEN_HOSTNAME=localhost\n' "$port" >&2
  exit 1
fi
for scheme in http https; do
  status="$(http_status "$scheme" / "$host_address")"
  if [[ "$status" != 000* ]]; then
    printf 'FAIL: %s://%s:%s/ returned %s with PRINTER_APP_LISTEN_HOSTNAME=localhost, expected no connection\n' "$scheme" "$host_address" "$port" "$status" >&2
    exit 1
  fi
done
podman stop --time 15 "$listen_name" >/dev/null
podman rm "$listen_name" >/dev/null

# An upgrade killed after the plugin directories were exchanged but before
# the new version was registered (issue #16): the next start must complete
# it with the verified new plugin and leave nothing unexplained behind.
podman unshare chown 65532:65532 "$recovery_state"
podman run --rm --entrypoint /usr/bin/bash \
  -v "$recovery_state:/var/lib/hplip-printer-app:Z" "$image" -c '
  set -euo pipefail
  root=/var/lib/hplip-printer-app
  helper=/usr/share/hplip-printer-app/hplip-plugin-state.sh
  version= section=
  while IFS= read -r line; do
    case "$line" in
      "["*"]") section="$line" ;;
      version=*) [[ "$section" == "[hplip]" ]] && version="${line#version=}" ;;
    esac
  done < /etc/hp/hplip.conf
  [[ -n "$version" ]]
  mkdir "$root/plugin" "$root/plugin_tmp"
  printf old > "$root/plugin/marker"
  printf new > "$root/plugin_tmp/marker"
  printf "[plugin]\ninstalled = 1\neula = 1\nversion = 0.0.1\n" > "$root/hplip.state"
  "$helper" begin "$root" "$root" install "$version" >/dev/null
  "$helper" step "$root" "$root" >/dev/null
  "$helper" step "$root" "$root" >/dev/null
  [[ "$(< "$root/plugin/marker")" == new && -d "$root/plugin_old" && -f "$root/.plugin-txn" ]]
  grep -qx "version = 0.0.1" "$root/hplip.state"
  printf "%s\n" "$version" > "$root/expected-version"
'
podman run -d --name "$name" --network host -e PORT="$port" \
  -v "$recovery_state:/var/lib/hplip-printer-app:Z" "$image" >/dev/null
wait_for_http "$port"
podman exec "$name" /usr/bin/bash -c '
  set -euo pipefail
  root=/var/lib/hplip-printer-app
  version="$(< "$root/expected-version")"
  grep -qx "installed = 1" "$root/hplip.state"
  grep -qx "version = $version" "$root/hplip.state"
  [[ "$(< "$root/plugin/marker")" == new ]]
  test ! -e "$root/.plugin-txn"
  test ! -e "$root/plugin_old"
  test ! -e "$root/plugin_tmp"
'
podman stop --time 15 "$name" >/dev/null
podman rm "$name" >/dev/null
printf 'OK: HPLIP image printed PCL raster over IPP/socket, preserved state, closed every web route under no-web-interface, kept the localhost-only listener off the network and recovered an interrupted plugin upgrade\n'
