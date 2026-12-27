#!/usr/bin/env bash
set -euo pipefail

# Offline checks of scripts/fsdk-pin.sh against a local fsdk-containers
# stand-in: it must accept any freedesktop-sdk-<version>-<n>-g<commit> ref
# (publishing once accepted only -0-g) and fail on anything else.
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Only the retry cases at the end wait between attempts.
export FSDK_PIN_RETRY_DELAYS=''
remote="$tmp/fsdk-containers"
git init -q "$remote"
git -C "$remote" config uploadpack.allowAnySHA1InWant true
sha="0123456789abcdef0123456789abcdef01234567"

# commit <freedesktop-sdk.bst contents, empty to omit the file>
commit() {
  git -C "$remote" rm -q -r --ignore-unmatch elements >/dev/null
  if [[ -n "$1" ]]; then
    mkdir -p "$remote/elements"
    printf '%s\n' "$1" > "$remote/elements/freedesktop-sdk.bst"
    git -C "$remote" add elements
  fi
  git -C "$remote" -c user.name=test -c user.email=test@example.invalid \
    commit -q --allow-empty -m test
  git -C "$remote" rev-parse HEAD
}
bst() { printf 'kind: junction\nsources:\n- kind: git_repo\n  url: gitlab:freedesktop-sdk/freedesktop-sdk.git\n  ref: %s\n' "$1"; }
pin() { bash "$root/scripts/fsdk-pin.sh" "$1" "$remote"; }
reject() {
  if pin "$1" 2>/dev/null; then
    echo "fsdk-pin.sh accepted $2" >&2; exit 1
  fi
}

[[ "$(pin "$(commit "$(bst "freedesktop-sdk-25.08.4-0-g$sha")")")" == "25.08.4 $sha" ]]
valid="$(commit "$(bst "freedesktop-sdk-26.08.4-3-g$sha")")"
[[ "$(pin "$valid")" == "26.08.4 $sha" ]]
reject "$(commit "$(bst "freedesktop-sdk-25.08.4")")" 'a ref without a commit'
reject "$(commit "$(bst "$sha")")" 'a bare commit ref'
reject "$(commit '')" 'a commit with no elements/freedesktop-sdk.bst'
reject "$(printf '%040d' 0)" 'a commit the remote does not have'

# A fetch that fails briefly is retried, and a lasting failure still fails after
# a bounded number of attempts. The stand-in git fails its first $FAIL_TIMES
# fetches as an outage does; the stand-in sleep only records its delay.
REAL_GIT="$(command -v git)"
export REAL_GIT COUNT="$tmp/count" SLEEPS="$tmp/sleeps"
mkdir "$tmp/bin"
cat > "$tmp/bin/git" <<'GIT'
#!/usr/bin/env bash
if [[ "${3:-}" == fetch ]]; then
  count=$(( $(< "$COUNT") + 1 ))
  echo "$count" > "$COUNT"
  if [[ "$count" -le "$FAIL_TIMES" ]]; then
    echo 'fatal: The requested URL returned error: 503' >&2
    exit 128
  fi
fi
exec "$REAL_GIT" "$@"
GIT
cat > "$tmp/bin/sleep" <<'SLEEP'
#!/usr/bin/env bash
echo "$1" >> "$SLEEPS"
SLEEP
chmod +x "$tmp/bin/git" "$tmp/bin/sleep"

# expect <case> <failing fetches> <exit code> <attempts> <delays>
expect() {
  local rc=0
  echo 0 > "$COUNT"
  : > "$SLEEPS"
  FAIL_TIMES="$2" PATH="$tmp/bin:$PATH" "$root/scripts/fsdk-pin.sh" "$valid" "$remote" \
    > "$tmp/out" 2> "$tmp/err" || rc=$?
  if [[ "$rc" -ne "$3" || "$(< "$COUNT")" -ne "$4" || "$(paste -sd' ' "$SLEEPS")" != "$5" ]]; then
    cat "$tmp/err" >&2
    echo "$1: exit $rc after $(< "$COUNT") attempt(s), expected exit $3 after $4 with delays '$5'" >&2
    exit 1
  fi
}

unset FSDK_PIN_RETRY_DELAYS
expect 'no outage' 0 0 1 ''
expect 'brief outage' 2 0 3 '2 5'
[[ "$(< "$tmp/out")" == "26.08.4 $sha" ]]
expect 'lasting outage' 99 128 4 '2 5 10'
[[ ! -s "$tmp/out" ]]
grep -q 'error: 503' "$tmp/err"
FSDK_PIN_RETRY_DELAYS='' expect 'retries disabled' 99 128 1 ''
FSDK_PIN_RETRY_DELAYS='2 soon' expect 'invalid delay' 0 2 0 ''
echo 'OK: fsdk-pin.sh'
