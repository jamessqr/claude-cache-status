#!/bin/sh
# Test suite for claude-cache-status.sh
#
#   sh tests/claude-cache-status.test.sh
#   SCRIPT=/path/to/x.sh sh tests/claude-cache-status.test.sh
#   SH=dash sh tests/claude-cache-status.test.sh
#
# SH is the shell the script under test is executed with, which is the thing
# portability claims are about. It is independent of the shell running this
# harness: `bash tests/...` with SH unset still exercises the script under sh.
#
# Fixtures are generated at run time rather than committed, because every
# meaningful case depends on a timestamp relative to now. No control characters
# are written literally into this file; they are produced via printf.

SCRIPT=${SCRIPT:-$(cd "$(dirname "$0")/.." && pwd)/claude-cache-status.sh}
SH=${SH:-sh}
command -v "$SH" >/dev/null 2>&1 || { echo "no such shell: $SH" >&2; exit 1; }
W=$(mktemp -d) || exit 1
export XDG_CACHE_HOME="$W/cache"
trap 'rm -rf "$W"' EXIT INT TERM

pass=0; fail=0
ESC=$(printf '\033')
strip() { sed "s/${ESC}\[[0-9;]*m//g"; }

iso_ago() {  # $1 = seconds ago -> ISO8601 with milliseconds
  _e=$(( $(date +%s) - $1 ))
  date -u -r "$_e" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null ||
    date -u -d "@$_e" +%Y-%m-%dT%H:%M:%S.000Z
}

# fixture <file> <secs-ago> <1h-tokens> <5m-tokens> [sidechain-last | us | global]
#   sidechain  appends a subagent 5m write flagged isSidechain (older builds
#              interleaved these in the main transcript)
#   us/global  sets usage.inference_geo on the write, as the API reports it
fixture() {
  _f=$1; _ts=$(iso_ago "$2")
  printf '{"type":"user","timestamp":"%s","message":{}}\n' "$_ts" > "$_f"
  case "${5:-}" in
    us | global) _geo=",\"inference_geo\":\"$5\"" ;;
    *) _geo="" ;;
  esac
  if [ "$3" != "-" ]; then
    printf '{"type":"assistant","timestamp":"%s","message":{"usage":{"cache_creation":{"ephemeral_1h_input_tokens":%s,"ephemeral_5m_input_tokens":%s}%s}}}\n' \
      "$_ts" "$3" "$4" "$_geo" >> "$_f"
  fi
  if [ "${5:-}" = "sidechain" ]; then
    printf '{"type":"assistant","timestamp":"%s","isSidechain":true,"message":{"usage":{"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":9999}}}}\n' \
      "$_ts" >> "$_f"
  fi
}

run() {  # run <transcript> <session> -> stripped output
  jq -nc --arg t "$1" --arg s "$2" '{transcript_path:$t,session_id:$s}' | "$SH" "$SCRIPT" 2>&1 | strip
}
run_raw() { jq -nc --arg t "$1" --arg s "$2" '{transcript_path:$t,session_id:$s}' | "$SH" "$SCRIPT" 2>&1; }

check() {  # check <label> <expected> <actual>
  if [ "$2" = "$3" ]; then
    pass=$((pass+1)); printf '  ok   %-46s %s\n' "$1" "$3"
  else
    fail=$((fail+1)); printf '  FAIL %-46s got [%s] want [%s]\n' "$1" "$3" "$2"
  fi
}
contains() {  # contains <label> <needle> <haystack>
  case "$3" in
    *"$2"*) pass=$((pass+1)); printf '  ok   %-46s\n' "$1" ;;
    *) fail=$((fail+1)); printf '  FAIL %-46s [%s] lacks [%s]\n' "$1" "$3" "$2" ;;
  esac
}

# Any assertion on a rendered value that shows seconds is racing the wall clock:
# the fixture stamps a timestamp, and the script reads the clock again a moment
# later. When a second ticks over in between, the value is one lower and the
# check is wrong about nothing. Accept the next second down as well. Values that
# render only whole minutes are not affected and use plain check().
check_t() {  # check_t <label> <expected> <expected-one-second-later> <actual>
  if [ "$2" = "$4" ] || [ "$3" = "$4" ]; then
    pass=$((pass+1)); printf '  ok   %-46s %s\n' "$1" "$4"
  else
    fail=$((fail+1)); printf '  FAIL %-46s got [%s] want [%s] or [%s]\n' "$1" "$4" "$2" "$3"
  fi
}

echo "script: $SCRIPT"
echo "shell:  $SH ($("$SH" -c 'echo ${BASH_VERSION:-POSIX sh}' 2>/dev/null))"
echo

echo "-- syntax --------------------------------------------------------------"
for sh_bin in sh dash bash; do
  command -v "$sh_bin" >/dev/null 2>&1 || continue
  if "$sh_bin" -n "$SCRIPT" 2>/dev/null; then
    pass=$((pass+1)); printf '  ok   parses under %s\n' "$sh_bin"
  else
    fail=$((fail+1)); printf '  FAIL parses under %s\n' "$sh_bin"
  fi
done

echo
echo "-- tier detection ------------------------------------------------------"
fixture "$W/h1.jsonl"    30 5000 0;    check "1h tier, 30s elapsed"   "cache 59m"  "$(run "$W/h1.jsonl" s1)"
fixture "$W/m5.jsonl"    30 0 5000;    check_t "5m tier, 30s elapsed"   "cache 4:30" "cache 4:29" "$(run "$W/m5.jsonl" s2)"
fixture "$W/mixed.jsonl" 30 5000 1200; check_t "mixed write -> shorter" "cache 4:30" "cache 4:29" "$(run "$W/mixed.jsonl" s3)"

echo
echo "-- adaptive granularity ------------------------------------------------"
fixture "$W/g1.jsonl" 30   5000 0; check "1h, 59m left  -> coarse minutes" "cache 59m"  "$(run "$W/g1.jsonl" g1)"
fixture "$W/g2.jsonl" 3000 5000 0; check_t "1h, 10m left  -> coarse minutes" "cache 10m"  "cache 9:59"  "$(run "$W/g2.jsonl" g2)"
fixture "$W/g3.jsonl" 3100 5000 0; check_t "1h, 8m left   -> M:SS"           "cache 8:20" "cache 8:19" "$(run "$W/g3.jsonl" g3)"
fixture "$W/g4.jsonl" 3570 5000 0; check_t "1h, 30s left  -> seconds"        "cache 30s"  "cache 29s"  "$(run "$W/g4.jsonl" g4)"
fixture "$W/g5.jsonl" 7200 5000 0; check "1h, expired   -> cold"           "cache cold" "$(run "$W/g5.jsonl" g5)"
fixture "$W/g6.jsonl" 30   0 5000; check_t "5m, 4:30 left -> M:SS"           "cache 4:30" "cache 4:29" "$(run "$W/g6.jsonl" g6)"
fixture "$W/g7.jsonl" 250  0 5000; check_t "5m, 50s left  -> seconds"        "cache 50s"  "cache 49s"  "$(run "$W/g7.jsonl" g7)"

echo
echo "-- colour bands are fractions of the detected tier ---------------------"
band() { # band <label> <secs-ago> <1h> <5m> <expected-index>
  fixture "$W/c.jsonl" "$2" "$3" "$4"
  rm -f "$XDG_CACHE_HOME/claude-cache-status/cb"
  _o=$(run_raw "$W/c.jsonl" cb)
  _i=$(printf '%s' "$_o" | sed 's/.*38;5;\([0-9]*\)m.*/\1/')
  check "$1" "$5" "$_i"
}
band "1h  59m left -> green  108" 30   5000 0 108
band "1h  25m left -> amber  179" 2100 5000 0 179
band "1h   5m left -> red    203" 3300 5000 0 203
band "5m  4:30     -> green  108" 30   0 5000 108
band "5m  2:00     -> amber  179" 180  0 5000 179
band "5m  0:45     -> red    203" 255  0 5000 203

echo
echo "-- explicit unknown state ----------------------------------------------"
fixture "$W/u1.jsonl" 30 - -;      check "no cache write, no memory -> unknown" "cache ?" "$(run "$W/u1.jsonl" u1)"
fixture "$W/u2.jsonl" 30 0 0;      check "zero-token write        -> unknown"   "cache ?" "$(run "$W/u2.jsonl" u2)"

echo
echo "-- tier memory ---------------------------------------------------------"
fixture "$W/mem.jsonl" 30 5000 0
check "v1 establishes 1h" "cache 59m" "$(run "$W/mem.jsonl" mem)"
sleep 1
fixture "$W/mem.jsonl" 30 0 0
check "v2 has no write, keeps 1h" "cache 59m" "$(run "$W/mem.jsonl" mem)"

echo
echo "-- sidechain exclusion -------------------------------------------------"
fixture "$W/sc.jsonl" 30 5000 0 sidechain
check "subagent 5m write ignored" "cache 59m" "$(run "$W/sc.jsonl" sc)"

echo
echo "-- NO_COLOR ------------------------------------------------------------"
fixture "$W/nc.jsonl" 30 5000 0
_o=$(NO_COLOR=1 jq -nc --arg t "$W/nc.jsonl" --arg s nc '{transcript_path:$t,session_id:$s}' | NO_COLOR=1 "$SH" "$SCRIPT")
case "$_o" in
  *"$ESC"*) fail=$((fail+1)); printf '  FAIL %-46s escapes still present\n' "NO_COLOR=1 emits no escapes" ;;
  *) pass=$((pass+1)); printf '  ok   %-46s %s\n' "NO_COLOR=1 emits no escapes" "$_o" ;;
esac

echo
echo "-- malformed and hostile input all fail safe ---------------------------"
printf '{"type":"user","timestamp":"not-a-date","message":{}}\n' > "$W/bad.jsonl"
: > "$W/empty.jsonl"
printf 'not json\n' > "$W/garbage.jsonl"
printf '{"type":"user","timestamp":"%s","message":{}}\n{"type":"assistant","timestamp":"%s","message":{"usage":{"cache_creation":{"ephemeral_1h_input_tokens":"9e99","ephemeral_5m_input_tokens":-5}}}}\n' \
  "$(iso_ago 30)" "$(iso_ago 30)" > "$W/hostile.jsonl"
mkfifo "$W/fifo.jsonl" 2>/dev/null
for n in bad empty garbage hostile fifo; do
  ( run "$W/$n.jsonl" "z$n" > "$W/o" 2>&1 ) & _bg=$!
  _i=0; while kill -0 $_bg 2>/dev/null && [ $_i -lt 6 ]; do sleep 0.5; _i=$((_i+1)); done
  if kill -0 $_bg 2>/dev/null; then kill $_bg 2>/dev/null; check "$n" "<no hang>" "HUNG"
  else check "$n omits cleanly" "" "$(cat "$W/o")"; fi
done
check "missing file"      "" "$(run /nope/missing.jsonl zm)"
check "directory as path" "" "$(run "$W" zd)"
check "no transcript field" "" "$(printf '{}' | "$SH" "$SCRIPT" 2>&1 | strip)"
_o=$(jq -nc --arg t '/tmp/back\slash' '{transcript_path:$t,session_id:"zb"}' | "$SH" "$SCRIPT" 2>&1 | strip)
check "backslash in JSON parses" "" "$_o"

echo
echo "-- state file integrity ------------------------------------------------"
fixture "$W/st.jsonl" 30 5000 0
run "$W/st.jsonl" st >/dev/null
_sf="$XDG_CACHE_HOME/claude-cache-status/st"
contains "state file written" "3600" "$(cat "$_sf" 2>/dev/null)"
check "state file has four fields, geo 100" "4 100" "$(awk '{print NF, $4}' "$_sf" 2>/dev/null)"
for bad in "abc def ghi" "" "99999999999999999999 1 1" "3600 1" "3600 1 1 extra"; do
  printf '%s\n' "$bad" > "$_sf"
  check "corrupt state recomputes [$bad]" "cache 59m" "$(run "$W/st.jsonl" st)"
done
# A state file from before v1.2.0 has three fields. It must still be honoured
# as a cache hit, not thrown away: prove it by planting a legacy line whose
# anchor disagrees with the fixture (30m ago, not 30s) under the REAL change
# token. Accepted -> 30m from the state; rejected -> 59m recomputed.
run "$W/st.jsonl" st >/dev/null
_tok=$(awk '{print $3}' "$_sf")
printf '3600 %s %s\n' "$(( $(date +%s) - 1800 ))" "$_tok" > "$_sf"
check_t "legacy 3-field state accepted" "cache 30m" "cache 29m" "$(run "$W/st.jsonl" st)"
# The same line with a fourth field that is not a known multiplier is rejected
# whole: a half-trusted line must not reach arithmetic.
printf '3600 %s %s 999\n' "$(( $(date +%s) - 1800 ))" "$_tok" > "$_sf"
check "unknown geo field rejects state"   "cache 59m" "$(run "$W/st.jsonl" st)"

echo
echo "-- path traversal in session_id ----------------------------------------"
fixture "$W/pt.jsonl" 30 5000 0
run "$W/pt.jsonl" '../../../../tmp/ESCAPED' >/dev/null
if [ -e /tmp/ESCAPED ]; then
  fail=$((fail+1)); printf '  FAIL %-46s escaped the state dir\n' "session_id traversal neutralised"
else
  pass=$((pass+1)); printf '  ok   %-46s\n' "session_id traversal neutralised"
fi

echo
echo "-- control characters cannot reach the output --------------------------"
_o=$(jq -nc --arg t "$W/h1.jsonl" --arg s nc2 --arg esc "$(printf '\033')" \
  '{transcript_path:($t + $esc + "]0;x"),session_id:$s}' | "$SH" "$SCRIPT" 2>&1)
case "$_o" in
  *"]0;x"*) fail=$((fail+1)); printf '  FAIL %-46s escape reached output\n' "ESC in transcript_path stripped" ;;
  *) pass=$((pass+1)); printf '  ok   %-46s\n' "ESC in transcript_path stripped" ;;
esac

echo
echo "-- cost at risk (opt-in) -----------------------------------------------"
# loss per Mtok = base_input_price x (write_multiplier - 0.1x read)
#   1h tier: 1.9x   5m tier: 1.15x
priced() {  # priced <transcript> <session> <model-id> <ctx-tokens> [pricing-env] [fast_mode]
  jq -nc --arg t "$1" --arg s "$2" --arg m "$3" --argjson n "$4" --argjson f "${6:-false}" \
    '{transcript_path:$t,session_id:$s,model:{id:$m},context_window:{total_input_tokens:$n},fast_mode:$f}' \
    | CLAUDE_CACHE_STATUS_PRICING="${5:-api}" "$SH" "$SCRIPT" 2>&1 | strip
}
fixture "$W/p1h.jsonl" 30 5000 0
fixture "$W/p5m.jsonl" 30 0 5000

# default off: no env var means no figure at all
_o=$(jq -nc --arg t "$W/p1h.jsonl" --arg s pd --arg m claude-opus-5 \
  '{transcript_path:$t,session_id:$s,model:{id:$m},context_window:{total_input_tokens:700000}}' \
  | "$SH" "$SCRIPT" 2>&1 | strip)
check "off by default (no env var)"        "cache 59m"        "$_o"

check "1h Opus   700K -> 0.7 x \$9.50"    "cache 59m \$6.65"  "$(priced "$W/p1h.jsonl" p1 claude-opus-5     700000)"
check_t "5m Opus 700K -> 0.7 x \$5.75"   "cache 4:30 \$4.02" "cache 4:29 \$4.02" "$(priced "$W/p5m.jsonl" p2 claude-opus-5     700000)"
check "1h Sonnet 5   700K -> 0.7 x \$3.80" "cache 59m \$2.66" "$(priced "$W/p1h.jsonl" p3 claude-sonnet-5   700000)"
# Sonnet 5 is $2/Mtok and Sonnet 4.6 is $3. They shared a price table entry
# until they did not; pin both so the split cannot silently collapse again.
check "1h Sonnet 4.6 700K -> 0.7 x \$5.70" "cache 59m \$3.99" "$(priced "$W/p1h.jsonl" p3b claude-sonnet-4-6 700000)"
# Opus 4.5 and Sonnet 4.5 carry dated snapshot ids, unlike everything newer;
# these also pin that the table's substring match works on the dated form.
check "1h Sonnet 4.5 700K -> 0.7 x \$5.70" "cache 59m \$3.99" "$(priced "$W/p1h.jsonl" p3c claude-sonnet-4-5-20250929 700000)"
check "1h Opus 4.5  700K -> 0.7 x \$9.50"  "cache 59m \$6.65" "$(priced "$W/p1h.jsonl" p3d claude-opus-4-5-20251101  700000)"
check "1h Haiku  700K -> 0.7 x \$1.90"    "cache 59m \$1.33"  "$(priced "$W/p1h.jsonl" p4 claude-haiku-4-5  700000)"
check "1h Fable  700K -> 0.7 x \$19.00"   "cache 59m \$13.30" "$(priced "$W/p1h.jsonl" p5 claude-fable-5    700000)"
check "1h Fable    1M -> no overflow"     "cache 59m \$19.00" "$(priced "$W/p1h.jsonl" p6 claude-fable-5   1000000)"
check "unknown model  -> no figure"       "cache 59m"         "$(priced "$W/p1h.jsonl" p7 claude-future-9   700000)"
check "tiny context   -> under a dime"    "cache 59m"         "$(priced "$W/p1h.jsonl" p8 claude-opus-5       5000)"
check "zero context   -> no figure"       "cache 59m"         "$(priced "$W/p1h.jsonl" p9 claude-opus-5          0)"
check "explicit price 5"                  "cache 59m \$6.65"  "$(priced "$W/p1h.jsonl" pa claude-future-9   700000 5)"
check "explicit price 12.50"              "cache 59m \$16.62" "$(priced "$W/p1h.jsonl" pb claude-future-9   700000 12.50)"
check "garbage price   -> no figure"      "cache 59m"         "$(priced "$W/p1h.jsonl" pc claude-opus-5     700000 garbage)"
check "price 0         -> no figure"      "cache 59m"         "$(priced "$W/p1h.jsonl" pd2 claude-opus-5    700000 0)"
check "negative price  -> no figure"      "cache 59m"         "$(priced "$W/p1h.jsonl" pe claude-opus-5     700000 -5)"
# Cold still shows the figure, and should: once expired it is no longer "at
# risk", it is what the next message costs extra. That is the moment it matters.
fixture "$W/pcold.jsonl" 7200 5000 0
check "cold prices the next turn"         "cache cold \$6.65" "$(priced "$W/pcold.jsonl" pf claude-opus-5   700000)"

echo
echo "-- fast mode doubles Opus 5 input price ---------------------------------"
# Fast mode is $10/Mtok input on Opus 5 and Opus 4.8, and the cache multipliers
# stack on top: 1h loss = 10 x 1.9 = $19.00/Mtok, 5m loss = 10 x 1.15 = $11.50.
check "1h Opus 5   fast 700K -> 0.7 x \$19.00" "cache 59m \$13.30" "$(priced "$W/p1h.jsonl" f1 claude-opus-5   700000 api true)"
# Opus 4.8 lost fast mode on 2026-11-30; the flag no longer doubles it.
check "fast flag on Opus 4.8 -> standard"    "cache 59m \$6.65"  "$(priced "$W/p1h.jsonl" f2 claude-opus-4-8 700000 api true)"
fixture "$W/f5m.jsonl" 30 0 5000   # fresh: an M:SS value is racing the clock
check_t "5m Opus 5 fast 700K -> 0.7 x \$11.50" "cache 4:30 \$8.05" "cache 4:29 \$8.05" "$(priced "$W/f5m.jsonl" f3 claude-opus-5 700000 api true)"
# Only those two models have fast mode. A stale flag must not double anything
# else, and a hand-supplied price is taken as given.
check "fast flag on Opus 4.7 -> standard"    "cache 59m \$6.65"  "$(priced "$W/p1h.jsonl" f4 claude-opus-4-7  700000 api true)"
check "fast flag on Sonnet 5 -> standard"    "cache 59m \$2.66"  "$(priced "$W/p1h.jsonl" f5 claude-sonnet-5  700000 api true)"
check "fast flag on Fable    -> standard"    "cache 59m \$13.30" "$(priced "$W/p1h.jsonl" f6 claude-fable-5   700000 api true)"
check "fast flag + explicit price -> as given" "cache 59m \$6.65" "$(priced "$W/p1h.jsonl" f7 claude-opus-5    700000 5 true)"
check "fast_mode false is the default"       "cache 59m \$6.65"  "$(priced "$W/p1h.jsonl" f8 claude-opus-5    700000 api false)"

echo
echo "-- US-only inference is 1.1x on everything ------------------------------"
# usage.inference_geo is "us" when the workspace pins inference to the US; the
# API bills every token category at 1.1x, cache writes and reads included.
# Opus 1h: 9.50 x 1.1 = $10.45/Mtok; x 0.7M = $7.315 -> $7.31 (integer cents).
fixture "$W/geo-us.jsonl" 30 5000 0 us
fixture "$W/geo-gl.jsonl" 30 5000 0 global
check "1h Opus  us 700K -> 0.7 x \$10.45"   "cache 59m \$7.31"  "$(priced "$W/geo-us.jsonl"  g1 claude-opus-5   700000)"
check "1h Opus  global -> standard"         "cache 59m \$6.65"  "$(priced "$W/geo-gl.jsonl"  g2 claude-opus-5   700000)"
check "1h Opus  absent -> standard"         "cache 59m \$6.65"  "$(priced "$W/p1h.jsonl"     g3 claude-opus-5   700000)"
fixture "$W/geo-us5.jsonl" 30 0 5000 us   # fresh: an M:SS value is racing the clock
check_t "5m Sonnet 5 us 700K -> 0.7 x \$2.53" "cache 4:30 \$1.77" "cache 4:29 \$1.77" "$(priced "$W/geo-us5.jsonl" g4 claude-sonnet-5 700000)"
# It stacks with the other two price sources: fast mode, and a hand-supplied
# rate (a contracted discount is still billed 1.1x for US-only inference).
check "us + fast Opus 5  -> 0.7 x \$20.90"  "cache 59m \$14.63" "$(priced "$W/geo-us.jsonl"  g5 claude-opus-5   700000 api true)"
check "us + explicit 5   -> 0.7 x \$10.45"  "cache 59m \$7.31"  "$(priced "$W/geo-us.jsonl"  g6 claude-future-9 700000 5)"
# The geography was read from the same response as the tier, so it is
# remembered the same way across a window that contains no cache write.
fixture "$W/geo-mem.jsonl" 30 5000 0 us
check "v1 establishes us"                   "cache 59m \$7.31"  "$(priced "$W/geo-mem.jsonl" g7 claude-opus-5   700000)"
sleep 1
fixture "$W/geo-mem.jsonl" 30 0 0
check "v2 has no write, keeps us"           "cache 59m \$7.31"  "$(priced "$W/geo-mem.jsonl" g7 claude-opus-5   700000)"

echo
echo "-- prompt_cache on stdin (Claude Code >= 2.1.251) ----------------------"
# Claude Code now hands the status line the tier and the expiry directly. When
# both are present the transcript is not opened, so these run against a path
# that does not exist.
pc() {  # pc <ttl> <secs-until-expiry> [transcript] [session] -> stripped output
  jq -nc --arg t "${3:-/nope/none.jsonl}" --arg s "${4:-pc}" --arg ttl "$1" \
    --argjson e "$(( $(date +%s) + $2 ))" \
    '{transcript_path:$t,session_id:$s,prompt_cache:{ttl:$ttl,expires_at:$e,caching_observed:true,warm:true}}' \
    | "$SH" "$SCRIPT" 2>&1 | strip
}
pc_raw() {  # pc_raw <transcript> <session> <prompt_cache JSON literal>
  jq -nc --arg t "$1" --arg s "$2" --argjson pc "$3" \
    '{transcript_path:$t,session_id:$s,prompt_cache:$pc}' \
    | "$SH" "$SCRIPT" 2>&1 | strip
}
check   "stdin 1h, 59m left, no transcript"  "cache 59m"  "$(pc 1h 3570)"
check_t "stdin 5m, 4:30 left, no transcript" "cache 4:30" "cache 4:29" "$(pc 5m 270)"
check   "stdin 1h, expired -> cold"          "cache cold" "$(pc 1h -120)"
check   "stdin expiry past a full TTL clamps" "cache 60m" "$(pc 1h 7200)"
check   "stdin expires_at as float is floored" "cache 59m" \
  "$(pc_raw /nope/none.jsonl pcfl '{"ttl":"1h","expires_at":'"$(( $(date +%s) + 3570 ))"'.6,"caching_observed":true}')"
# stdin wins when both are present: the transcript says 5m written 30 seconds
# ago, stdin says 1h with 40 minutes left.
fixture "$W/pcx.jsonl" 30 0 5000
check_t "stdin overrides transcript tier+anchor" "cache 40m" "cache 39m" "$(pc 1h 2400 "$W/pcx.jsonl" pcx)"
# And, unpriced, the transcript was never opened: no state file appeared.
check   "unpriced stdin path writes no state" "" "$(ls "$XDG_CACHE_HOME/claude-cache-status/pcx" 2>/dev/null)"
# Anything missing or malformed falls through to the transcript, which here
# holds a 1h write 30 seconds old.
fixture "$W/pcf.jsonl" 30 5000 0
_soon=$(( $(date +%s) + 100 ))
check "ttl unknown value -> transcript"       "cache 59m" "$(pc_raw "$W/pcf.jsonl" pcf1 '{"ttl":"2h","expires_at":'"$_soon"'}')"
check "expires_at null -> transcript"         "cache 59m" "$(pc_raw "$W/pcf.jsonl" pcf2 '{"ttl":"1h","expires_at":null,"caching_observed":true}')"
check "expires_at as string -> transcript"    "cache 59m" "$(pc_raw "$W/pcf.jsonl" pcf3 '{"ttl":"1h","expires_at":"'"$_soon"'"}')"
check "prompt_cache not an object -> transcript" "cache 59m" "$(pc_raw "$W/pcf.jsonl" pcf4 '"junk"')"
check "prompt_cache absent (older build)"     "cache 59m" "$(run "$W/pcf.jsonl" pcf5)"
# caching_observed:false is Claude Code saying no response has carried cache
# tokens. Nothing to count down; say so rather than staying silent.
check "caching_observed false -> unknown"     "cache ?"   "$(pc_raw /nope/none.jsonl pcf6 '{"caching_observed":false,"warm":false,"expires_at":null}')"
# Two states where Claude Code knows the prefix is not warm, though the
# transcript (a 1h write 30 seconds old) would say it is.
check "warm false, expires null -> cold"      "cache cold" "$(pc_raw "$W/pcf.jsonl" pcf7 '{"ttl":"1h","warm":false,"expires_at":null,"caching_observed":true}')"
check "recache null after compaction -> cold" "cache cold" "$(pc_raw "$W/pcf.jsonl" pcf8 '{"ttl":"1h","warm":true,"expires_at":'"$_soon"',"caching_observed":true,"recache_tokens_if_cold":null}')"
# ...but warm:false with a live expiry is left to the expiry, and an absent
# recache field (as opposed to null) is not a compaction.
# (_soon is about 100 seconds out; only the shape of the value is asserted.)
contains "warm false, expires live -> expiry" "cache 1:" "$(pc_raw /nope/none.jsonl pcf9 '{"ttl":"1h","warm":false,"expires_at":'"$_soon"',"caching_observed":true}')"
contains "recache absent -> countdown"        "cache 1:" "$(pc_raw /nope/none.jsonl pcfa '{"ttl":"1h","expires_at":'"$_soon"',"caching_observed":true}')"

echo
echo "-- cold shows the re-write size when unpriced --------------------------"
# The same number as Claude Code's "/clear to save N tokens" nudge: what the
# next message re-sends uncached. Only when cold, only when unpriced (pricing
# shows dollars instead), and not under 1k.
pct() {  # pct <secs-until-expiry> <recache-tokens JSON> -> stripped output, unpriced
  jq -nc --argjson e "$(( $(date +%s) + $1 ))" --argjson rc "$2" \
    '{transcript_path:"/nope/none.jsonl",session_id:"pct",
      prompt_cache:{ttl:"1h",expires_at:$e,caching_observed:true,warm:false,recache_tokens_if_cold:$rc}}' \
    | "$SH" "$SCRIPT" 2>&1 | strip
}
check "cold, 412,345 tokens -> 412k"          "cache cold 412k"  "$(pct -120 412345)"
check "cold, 1,250,000 tokens -> 1.3M"        "cache cold 1.3M"  "$(pct -120 1250000)"
check "cold, 999,600 tokens -> 1.0M not 1000k" "cache cold 1.0M" "$(pct -120 999600)"
check "cold, 800 tokens -> no count"          "cache cold"       "$(pct -120 800)"
check "warm -> no count"                      "cache 59m"        "$(pct 3570 412345)"
# The transcript path (builds before 2.1.251) uses the context total.
_o=$(jq -nc --arg t "$W/g5.jsonl" '{transcript_path:$t,session_id:"pct2",context_window:{total_input_tokens:700000}}' \
  | "$SH" "$SCRIPT" 2>&1 | strip)
check "transcript path, cold -> context total" "cache cold 700k" "$_o"

echo
echo "-- pricing on the stdin path -------------------------------------------"
# recache_tokens_if_cold is the purpose-built count ("tokens the next request
# re-caches if the cache has gone cold") and is preferred over the context
# window's total input. When it is present but null, Claude Code has just
# compacted: the cache does not cover the new conversation, so it is cold, and
# no figure is shown because neither count describes the new size yet.
pcp() {  # pcp <ttl> <secs> <model> <recache-tokens JSON> <total-input> [transcript] [session]
  jq -nc --arg t "${6:-/nope/none.jsonl}" --arg s "${7:-pcp}" --arg ttl "$1" \
    --argjson e "$(( $(date +%s) + $2 ))" --arg m "$3" --argjson rc "$4" --argjson n "$5" \
    '{transcript_path:$t,session_id:$s,model:{id:$m},context_window:{total_input_tokens:$n},
      prompt_cache:{ttl:$ttl,expires_at:$e,caching_observed:true,recache_tokens_if_cold:$rc}}' \
    | CLAUDE_CACHE_STATUS_PRICING=api "$SH" "$SCRIPT" 2>&1 | strip
}
check   "recache tokens preferred over total"  "cache 59m \$6.65"  "$(pcp 1h 3570 claude-opus-5 700000 100)"
check   "recache null (compacted) -> cold, no \$" "cache cold"       "$(pcp 1h 3570 claude-opus-5 null 700000)"
check_t "stdin 5m tier prices at 1.15x"        "cache 4:30 \$4.02" "cache 4:29 \$4.02" "$(pcp 5m 270 claude-opus-5 700000 0)"
# US-only inference is recorded only in the transcript, so pricing still
# consults it when stdin has settled the tier. The transcript here says 5m;
# the tier and anchor nonetheless come from stdin, only the 1.1x is taken.
fixture "$W/pcg.jsonl" 30 0 5000 us
check   "stdin tier + transcript geography"    "cache 59m \$7.31"  "$(pcp 1h 3570 claude-opus-5 700000 0 "$W/pcg.jsonl" pcg)"

echo
echo "-- recent miss cause (Claude Code >= 2.1.260) ---------------------------"
# Shown for ten minutes after last_miss_at, first cause only, unknown causes
# passed through with underscores as spaces, anything hostile stripped.
pcm() {  # pcm <secs-since-miss> <last_miss_cause JSON> [env-assignment]
  jq -nc --argjson e "$(( $(date +%s) + 3570 ))" --argjson m "$(( $(date +%s) - $1 ))" --argjson c "$2" \
    '{transcript_path:"/nope/none.jsonl",session_id:"pcm",
      prompt_cache:{ttl:"1h",expires_at:$e,caching_observed:true,warm:true,last_miss_at:$m,last_miss_cause:$c}}' \
    | env ${3:-CLAUDE_CACHE_STATUS_MISS=1} "$SH" "$SCRIPT" 2>&1 | strip
}
check "miss 2m ago, tools changed"       "cache 59m (miss: tools changed)"    "$(pcm 120 '{"causes":["tools_changed"],"tools_added":2}')"
check "miss, idle past 5m"               "cache 59m (miss: idle past 5m)"     "$(pcm 120 '{"causes":["ttl_expired_5m"]}')"
check "miss, two causes -> first"        "cache 59m (miss: system prompt changed)" "$(pcm 120 '{"causes":["system_prompt_changed","tools_changed"]}')"
check "miss, unknown cause passed through" "cache 59m (miss: thinking mode changed)" "$(pcm 120 '{"causes":["thinking_mode_changed"]}')"
check "miss, hostile cause stripped"     "cache 59m (miss: rm31mx)"               "$(pcm 120 '{"causes":["X$(rm)\u001b[31m x"]}')"
check "miss 11m ago -> not shown"        "cache 59m"                          "$(pcm 660 '{"causes":["tools_changed"]}')"
check "miss cause null -> not shown"     "cache 59m"                          "$(pcm 120 'null')"
check "miss cause empty -> not shown"    "cache 59m"                          "$(pcm 120 '{"causes":[]}')"
check "CLAUDE_CACHE_STATUS_MISS=0 -> off" "cache 59m"                         "$(pcm 120 '{"causes":["tools_changed"]}' CLAUDE_CACHE_STATUS_MISS=0)"

echo
echo "-- Opus 5.5 and Sonnet 5.5 -------------------------------------------"
# Opus 5.5 is $4/Mtok, not Opus 5's $5, and reads at 0.05x ($0.20): the loss is
# (2 - 0.05) = 1.95x on 1h, (1.25 - 0.05) = 1.20x on 5m, $7.80 and $4.80 per
# Mtok. It has fast mode at $8. Its id contains "opus-5", so a glob that
# reached the Opus 5 entry first would price it at $9.50.
check "1h Opus 5.5   700K -> 0.7 x \$7.80"   "cache 59m \$5.46"  "$(priced "$W/p1h.jsonl" o1 claude-opus-5-5   700000)"
fixture "$W/o5m.jsonl" 30 0 5000
check_t "5m Opus 5.5 700K -> 0.7 x \$4.80"   "cache 4:30 \$3.36" "cache 4:29 \$3.36" "$(priced "$W/o5m.jsonl" o2 claude-opus-5-5 700000)"
check "1h Opus 5.5 fast  -> 0.7 x \$15.60"   "cache 59m \$10.92" "$(priced "$W/p1h.jsonl" o3 claude-opus-5-5   700000 api true)"
check "explicit 4 + Opus 5.5 -> 0.05x read"  "cache 59m \$5.46"  "$(priced "$W/p1h.jsonl" o4 claude-opus-5-5   700000 4)"
# Sonnet 5.5 shares Sonnet 5's $2 but reads at 0.05x ($0.10): 1.95x, $3.90.
check "1h Sonnet 5.5 700K -> 0.7 x \$3.90"   "cache 59m \$2.73"  "$(priced "$W/p1h.jsonl" o5 claude-sonnet-5-5 700000)"
check "fast flag on Sonnet 5.5 -> standard"  "cache 59m \$2.73"  "$(priced "$W/p1h.jsonl" o6 claude-sonnet-5-5 700000 api true)"

echo
echo "-- Fable 5.1 / Mythos 5.1 bill cache reads at 0.025x -------------------"
# Reads are $0.25/Mtok against a $10 base, so the loss on expiry widens to
# (2 - 0.025) = 1.975x on 1h and (1.25 - 0.025) = 1.225x on 5m: $19.75 and
# $12.25 per Mtok. Fable 5 keeps the 0.1x read and $19.00.
check "1h Fable 5.1  700K -> 0.7 x \$19.75"  "cache 59m \$13.82" "$(priced "$W/p1h.jsonl" q1 claude-fable-5-1  700000)"
check "1h Mythos 5.1 700K -> 0.7 x \$19.75"  "cache 59m \$13.82" "$(priced "$W/p1h.jsonl" q2 claude-mythos-5-1 700000)"
fixture "$W/q5m.jsonl" 30 0 5000   # fresh: an M:SS value is racing the clock
check_t "5m Fable 5.1 700K -> 0.7 x \$12.25" "cache 4:30 \$8.57" "cache 4:29 \$8.57" "$(priced "$W/q5m.jsonl" q3 claude-fable-5-1 700000)"
check "1h Fable 5    700K -> still \$19.00"  "cache 59m \$13.30" "$(priced "$W/p1h.jsonl" q4 claude-fable-5    700000)"
# The read rate is a property of the model, so it follows a hand-supplied
# base price too.
check "explicit 10 + Fable 5.1 -> 0.7 x \$19.75" "cache 59m \$13.82" "$(priced "$W/p1h.jsonl" q5 claude-fable-5-1 700000 10)"
fixture "$W/qus.jsonl" 30 5000 0 us
check "us + Fable 5.1 -> 0.7 x \$21.72"      "cache 59m \$15.20" "$(priced "$W/qus.jsonl" q6 claude-fable-5-1 700000)"

echo
echo "-- Fable 5.2 / Mythos 5.2 and Haiku 5.5 -------------------------------"
# Fable 5.2 is $8 with the 0.025x read ($0.20): 1.975x = $15.80/Mtok on 1h,
# 1.225x = $9.80 on 5m. Fast mode is $16. Its id also matches *fable-5*, so a
# glob that reached that entry first would price it at $10.
check "1h Fable 5.2  700K -> 0.7 x \$15.80"  "cache 59m \$11.06" "$(priced "$W/p1h.jsonl" r1 claude-fable-5-2  700000)"
check "1h Mythos 5.2 700K -> 0.7 x \$15.80"  "cache 59m \$11.06" "$(priced "$W/p1h.jsonl" r2 claude-mythos-5-2 700000)"
fixture "$W/r5m.jsonl" 30 0 5000
check_t "5m Fable 5.2 700K -> 0.7 x \$9.80"  "cache 4:30 \$6.86" "cache 4:29 \$6.86" "$(priced "$W/r5m.jsonl" r3 claude-fable-5-2 700000)"
check "1h Fable 5.2 fast -> 0.7 x \$31.60"   "cache 59m \$22.12" "$(priced "$W/p1h.jsonl" r4 claude-fable-5-2  700000 api true)"
check "explicit 8 + Fable 5.2 -> 0.025x read" "cache 59m \$11.06" "$(priced "$W/p1h.jsonl" r5 claude-fable-5-2 700000 8)"
# Haiku 5.5 has two rate cards by prompt length: $0.10/Mtok up to 100K, $0.50
# above. 1h loss is 1.9x: $0.19 or $0.95 per Mtok. At 100K the small card
# gives under a dime, so no figure; at 200K the large card gives $0.19.
check "1h Haiku 5.5  700K -> 0.7 x \$0.95"   "cache 59m \$0.66"  "$(priced "$W/p1h.jsonl" r6 claude-haiku-5-5  700000)"
check "1h Haiku 5.5  200K -> 0.2 x \$0.95"   "cache 59m \$0.19"  "$(priced "$W/p1h.jsonl" r7 claude-haiku-5-5  200000)"
check "1h Haiku 5.5  100K -> small card"     "cache 59m"         "$(priced "$W/p1h.jsonl" r8 claude-haiku-5-5  100000)"
check "fast flag on Haiku 5.5 -> standard"   "cache 59m \$0.66"  "$(priced "$W/p1h.jsonl" r9 claude-haiku-5-5  700000 api true)"

echo
echo "========================================================================"
printf 'passed %d, failed %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
