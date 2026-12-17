#!/usr/bin/env bash
# Runs the scripts on a real Redis or Valkey server with redis-cli.
# Usage: REDIS_HOST=127.0.0.1 REDIS_PORT=6379 bash test/integration.sh
set -euo pipefail
cd "$(dirname "$0")/.."

cli() { redis-cli -h "${REDIS_HOST:-127.0.0.1}" -p "${REDIS_PORT:-6379}" "$@"; }
run() { local name=$1; shift; cli EVAL "$(cat "scripts/$name.lua")" "$@" | tr '\n' ' ' | sed 's/ $//'; }
fail() { echo "FAIL: $*" >&2; exit 1; }
expect() { [[ "$2" == "$3" ]] || fail "$1: expected '$3', got '$2'"; echo "ok   $1"; }
between() { (( $2 >= $3 && $2 <= $4 )) || fail "$1: expected $3 to $4, got $2"; echo "ok   $1"; }

for i in $(seq 1 30); do cli PING > /dev/null 2>&1 && break; sleep 1; done
cli PING > /dev/null || fail "no server at ${REDIS_HOST:-127.0.0.1}:${REDIS_PORT:-6379}"

user="it$RANDOM$RANDOM"
req="llmquota:{$user}:requests"
tok="llmquota:{$user}:tokens"
limits=(2 60000 1 1000 60000)

expect "first request is allowed and charged" "$(run acquire 2 "$req" "$tok" "${limits[@]}" 600)" "1 0 0 1 400"

read -r -a second <<< "$(run acquire 2 "$req" "$tok" "${limits[@]}" 600)"
# Tokens keep refilling between calls (1000 a minute), so allow for a little time passing.
expect "second request is refused by the token limit" "${second[0]} ${second[2]} ${second[3]}" "0 2 1"
between "tokens left" "${second[4]}" 400 420
between "it says to wait about 12 seconds" "${second[1]}" 10500 12000

expect "a request larger than the limit never fits" "$(run acquire 2 "$req" "$tok" "${limits[@]}" 5000 | cut -d' ' -f1-3)" "0 -1 2"

between "settle gives back 300 tokens" "$(run settle 1 "$tok" 1000 60000 -300)" 700 725

read -r -a peek <<< "$(run peek 2 "$req" "$tok" 2 60000 1000 60000)"
between "peek shows the tokens left" "${peek[2]}" 700 725
between "peek shows when the tokens are full" "${peek[3]}" 16000 18000

between "keys expire once full" "$(cli PTTL "$tok")" 16000 19000

error=$(run acquire 1 "$req" 1 2 2>&1 || true)
[[ "$error" == *"three arguments per key"* ]] || fail "bad arguments: got '$error'"
echo "ok   bad arguments are refused"

cli DEL "$req" "$tok" > /dev/null
echo "all integration checks passed on $(cli INFO server | grep -E '^(redis|valkey)_version' | tr -d '\r')"
