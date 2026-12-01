#!/bin/sh
# Prompt-cache countdown for the Claude Code status line.
#
# Shows how long the conversation's cached prefix stays warm, e.g. "cache 47m".
# Anthropic's prompt cache is refreshed for free on every use, and its lifetime
# is measured from the START of the last request that read or wrote it — so this
# is an idle timer, not a session budget. It resets to full every time you send
# anything. Hitting 0 means the next turn re-pays the cache-write premium on the
# whole prefix, which on a long session is the expensive part of the request.
#
# The TTL tier is detected, never assumed: the API default is 5 minutes, the
# 1-hour TTL is an opt-in at 2x the cache-write price, and Claude Code can drop
# from 1h to 5m if a session enters usage overage. Two sources, in order:
#
#   1. Claude Code 2.1.251 and later put a prompt_cache object in the status
#      line's own stdin JSON, carrying the tier ("ttl": "5m" or "1h") and the
#      moment the prefix goes cold ("expires_at", epoch seconds). Claude Code
#      derives both from the cache token counts in each response, subagents
#      excluded — the same evidence the transcript holds, one step closer to
#      the source. When both are present and well-formed they are used and
#      the transcript is not opened.
#   2. Otherwise (older builds, or a degenerate prompt_cache) the transcript.
#      Each response records which tier it wrote to under usage.cache_creation,
#      and before 2.1.251 that was the only place the split appeared. Once
#      established the tier is remembered for the session, so a turn that only
#      reads cache does not lose it. If it has never been established the
#      segment renders "cache ?" rather than guessing, because guessing 5m on
#      a 1h session reports "cold" with 55 minutes left.
#
# WHAT THIS SCRIPT DOES AND DOES NOT DO
#   Reads:   the JSON Claude Code sends on stdin. The tail of the session
#            transcript named in that JSON, and its own small state file, only
#            on builds older than 2.1.251 or when pricing is enabled (the
#            inference-geography flag is recorded nowhere else).
#   Writes:  one state file per session under $XDG_CACHE_HOME (or ~/.cache),
#            only when the transcript is read, holding four integers — tier,
#            anchor timestamp, a change token derived from the transcript's
#            mtime and size, and a pricing multiplier. No conversation content.
#            Files unused for 7 days are pruned. Nothing else is written
#            anywhere.
#   Sends:   nothing. There are no network calls of any kind.
#   Executes: jq, tail, stat, date, mkdir, mv, rm, find, basename, tr. No eval,
#            no sudo, no dynamic command construction.
#   Extracts from the transcript: two timestamps, two integer token counts and
#            the inference-geography flag of the last response. No message
#            content, no prompts, no tool output. The only strings this script
#            can print are "cache <value>", "cache cold" and "cache ?", the
#            first two optionally followed by a dollar figure when
#            CLAUDE_CACHE_STATUS_PRICING is set, and "cache cold" otherwise
#            by a token count such as "412k". Either may end with
#            "(miss: <cause>)" for ten minutes after a cache miss.
#
# INSTALL
#   "statusLine": { "type": "command",
#                   "command": "/abs/path/to/claude-cache-status.sh",
#                   "refreshInterval": 30 }
#
#   refreshInterval IS REQUIRED. Status lines are otherwise event-driven, so the
#   countdown would freeze at the prompt — exactly when you'd be looking at it.
#   (Claude Code 2.1.251+ does re-run the status line the moment the cache
#   expires, so the flip to "cold" is prompt either way; the numbers before it
#   still only move on the timer.)
#
#   To merge into an existing status line, copy the marked COMPUTE and RENDER
#   blocks plus the helpers and colours they reference. If your script uses
#   `echo "$input" | jq` or `printf '%b'`, read the two notes on those below
#   before you do — both are latent bugs.
#
# Requires: jq >= 1.5 (for fromdateiso8601), and a POSIX shell. Verified under
# bash-as-sh and dash, on macOS (BSD stat) and with GNU stat fallback.
#
# NOTE ON ERROR HANDLING: deliberately no `set -e`. A status line that errors is
# worse than one that omits a segment, so every failure path degrades to
# printing nothing.
#
# SPDX-License-Identifier: MIT

input=$(cat)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Real ESC byte, produced once. The line is emitted with printf '%s', never
# '%b': '%b' interprets backslash sequences inside the values being printed,
# and a directory literally named 'x\033]0;title\007' is legal on macOS and
# Linux — under '%b' that becomes a real terminal escape.
_esc=$(printf '\033')

# 256-colour indices. Indices >= 16 are a fixed cube and greyscale ramp rather
# than palette entries, so they render identically under any terminal theme.
# The basic 8 colours (30-37) are theme-defined; BOLD is promoted to bright
# variants by iTerm2's "Use Bright Bold"; DIM renders as 50%-alpha faint text.
# All three are avoided.
C_RESET="${_esc}[0m"
C_OK="${_esc}[38;5;108m"    # sage green - over half the window left
C_WARN="${_esc}[38;5;179m"  # amber      - 15-50% left
C_CRIT="${_esc}[38;5;203m"  # red        - under 15% left, or cold
C_UNKNOWN="${_esc}[38;5;245m" # grey     - tier not yet established

# NO_COLOR (https://no-color.org): any non-empty value disables styling.
if [ -n "${NO_COLOR:-}" ]; then
  C_RESET="" C_OK="" C_WARN="" C_CRIT="" C_UNKNOWN=""
fi

# Reject anything that is not a plain integer before it reaches arithmetic.
# Unvalidated shell arithmetic evaluates "abc" as 0 and overflows past 19
# digits, which renders confident nonsense instead of omitting the segment.
_is_int() {
  _v=${1#-}
  case "$_v" in
    '' | *[!0-9]*) return 1 ;;
  esac
  [ "${#_v}" -le 11 ] || return 1
  return 0
}

# A change-detection token for a file: modification time plus size, as one
# opaque string. It is only ever compared for equality, never used in
# arithmetic, so it does not need to be numeric — which lets us ask for
# FRACTIONAL mtime. Whole-second mtime is not enough: two writes inside the
# same second that leave the file the same length are indistinguishable, and
# the stale state then gets served.
#
# GNU is probed FIRST, and the order is load-bearing. The two implementations
# disagree about -f: on BSD it introduces the format string, on GNU it is
# --file-system, an unrelated flag that SUCCEEDS and prints filesystem details.
# Probing -f first therefore short-circuits on Linux with output that is not a
# token, no state is ever cached, and the tier is forgotten on every write-free
# turn. -c is safe to probe first because BSD stat has no such option and exits
# non-zero. Whole seconds are the last resort on either.
_stat_token() {
  stat -c '%.9Y-%s' "$1" 2>/dev/null ||
    stat -f '%Fm-%z' "$1" 2>/dev/null ||
    stat -c '%Y-%s' "$1" 2>/dev/null ||
    stat -f '%m-%z' "$1" 2>/dev/null
}

# Validate a change token: digits, dots and dashes only, bounded length. It is
# interpolated into a state file we later parse, so it must not be able to
# introduce whitespace or newlines.
_is_token() {
  case "$1" in
    '' | *[!0-9.-]*) return 1 ;;
  esac
  [ "${#1}" -le 40 ] || return 1
  return 0
}

# Base INPUT price in whole cents per million tokens, by model id. Only input
# pricing matters here: the cache multipliers apply to input tokens.
#
# Deliberately conservative. A model that is not listed yields no price, and no
# price means no figure is shown — a wrong number is worse than no number.
# Supply your own with CLAUDE_CACHE_STATUS_PRICING=<dollars per million> for a
# model that is missing, or when your rates are not list rates.
#
# $2 is the session's fast_mode flag from the status line input. Fast mode is a
# different price for the same model — double the standard input rate: $16/Mtok
# on Fable 5.2 and Mythos 5.2, $8 on Opus 5.5, $10 on Opus 5 — and the cache
# multipliers stack on top of it, so a fast-mode session that is priced at the
# standard rate shows half the real figure. Only those models have fast mode;
# the flag is ignored elsewhere. Opus 4.8 lost it on 2026-11-30, when a fast
# request to it started returning an error.
#
# $3 is the prompt size in tokens. Haiku 5.5 has two rate cards chosen by
# prompt length: $0.10/Mtok up to 100K tokens, $0.50 above. The prefix at risk
# IS the prompt, so its size picks the card. No other model uses it.
#
# Point releases must be matched before the family glob they also fall into:
# Fable / Mythos 5.2 are $8, not 5.1's $10, and Opus 5.5 is $4, not Opus 5's
# $5. Sonnet 5.5 shares Sonnet 5's $2, which was announced as introductory;
# Anthropic made it the standard price in August 2026 and cancelled the
# September rise to $3.
_price_cents_per_mtok() {
  case "$1" in
    *fable-5-2* | *mythos-5-2*) if [ "${2:-}" = true ]; then echo 1600; else echo 800; fi ;;
    *fable-5* | *mythos-5*) echo 1000 ;;
    *opus-5-5*) if [ "${2:-}" = true ]; then echo 800; else echo 400; fi ;;
    *opus-5*) if [ "${2:-}" = true ]; then echo 1000; else echo 500; fi ;;
    *opus-4-8* | *opus-4-7* | *opus-4-6* | *opus-4-5*) echo 500 ;;
    *sonnet-5-5* | *sonnet-5*) echo 200 ;;
    *sonnet-4-6* | *sonnet-4-5*) echo 300 ;;
    *haiku-5-5*) if _is_int "${3:-}" && [ "$3" -gt 100000 ]; then echo 50; else echo 10; fi ;;
    *haiku-4-5*) echo 100 ;;
    *) echo "" ;;
  esac
}

# Cache-READ price as a per-mille fraction of the base input price. Most models
# bill reads at 0.1x (100). The exceptions: Claude Fable 5.2 / 5.1 and Mythos
# 5.2 / 5.1 read at 0.025x (25) — $0.20/Mtok against $8, $0.25 against $10 —
# and Opus 5.5 and Sonnet 5.5 at 0.05x (50), $0.20/Mtok against $4 and $0.10
# against $2. Counter-intuitively that makes expiry slightly MORE expensive
# there, not less — the loss is the gap between the write you now pay and the
# read you would have paid, and the read just got cheaper. Keyed on the model
# id, so it applies to a hand-supplied base price too: the read discount is a
# property of the model, not the rate.
_read_permille() {
  case "$1" in
    *fable-5-2* | *mythos-5-2* | *fable-5-1* | *mythos-5-1*) echo 25 ;;
    *opus-5-5* | *sonnet-5-5*) echo 50 ;;
    *) echo 100 ;;
  esac
}

# Short label for a prompt_cache.last_miss_cause name, as Claude Code reports
# it. The names are open-ended (new causes have been added since v2.1.260), so
# an unknown one is shown as itself with underscores as spaces rather than
# dropped: by the time it reaches here it is [a-z0-9_] and at most 32 long.
_miss_label() {
  case "$1" in
    tools_changed) echo "tools changed" ;;
    system_prompt_changed) echo "system prompt changed" ;;
    ttl_expired_5m) echo "idle past 5m" ;;
    ttl_expired_1h) echo "idle past 1h" ;;
    likely_server_side) echo "server side" ;;
    *) printf '%s\n' "$1" | tr '_' ' ' ;;
  esac
}

# Validate the inference-geography multiplier read back from the state file.
# Exactly two values exist: 100 (global routing, standard pricing) and 110
# (US-only inference, which the API bills at 1.1x on every token category,
# cache writes and reads included).
_is_geo() {
  case "$1" in
    100 | 110) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# COMPUTE  (needs $input; sets $cache_ttl, $cache_left, $cache_state,
#           $cache_tokens, $cache_miss, and $cache_cents when pricing is
#           opted in)
# ---------------------------------------------------------------------------
#
# One jq pass. printf '%s' rather than echo: echo mangles backslash escapes in
# dash and in bash with xpg_echo, which breaks the parse outright for any JSON
# containing one — and backslashes are legal in filenames, so it is reachable.
#
# The session key is restricted to [A-Za-z0-9_-] because it is interpolated
# into a file path; without that, a session_id containing ../ would escape the
# state directory. Control characters are stripped from the transcript path so
# nothing downstream can emit a raw escape sequence.
#
# prompt_cache is normalised to an object first, so a build that sends
# something else there cannot fail the whole parse and take the transcript
# path down with it. Its numeric fields are accepted only as JSON numbers and
# floored: a string that merely looks like a number is not an epoch.
#
# [[:cntrl:]] is a POSIX class Oniguruma understands. Do NOT write it as
# "[\\u0000-\\u001f]": inside a jq string literal that is a literal backslash
# followed by "u0000", which becomes a class of the letters u/0/1/f and quietly
# corrupts ordinary values ("Opus" -> "ps", "/tmp/x" -> "//x").
ccs_fields=$(printf '%s' "$input" | jq -r '
    (.prompt_cache | if type == "object" then . else {} end) as $pc
    | ((.session_id // "") | tostring | gsub("[^A-Za-z0-9_-]"; "") | .[0:64]),
      ((.transcript_path // "") | tostring | gsub("[[:cntrl:]]"; "")),
      ((.model.id // .model.display_name // "") | tostring | gsub("[^A-Za-z0-9._-]"; "")),
      ((.context_window.total_input_tokens // "") | tostring),
      ((.fast_mode // false) | tostring | gsub("[^a-z]"; "")),
      (($pc.ttl // "") | tostring | gsub("[^0-9a-z]"; "")),
      ($pc.expires_at | if type == "number" then floor | tostring else "" end),
      ($pc.caching_observed | if type == "boolean" then tostring else "" end),
      ($pc.recache_tokens_if_cold
         | if type == "number" then floor | tostring
           elif ($pc | has("recache_tokens_if_cold")) then "null"
           else "" end),
      ($pc.warm | if type == "boolean" then tostring else "" end),
      ($pc.last_miss_at | if type == "number" then floor | tostring else "" end),
      ($pc.last_miss_cause
         | if type == "object" then (.causes | if type == "array" then (.[0] // "") else "" end)
           else "" end
         | tostring | gsub("[^a-z0-9_]"; "") | .[0:32])
  ' 2>/dev/null)
{
  IFS= read -r ccs_session
  IFS= read -r ccs_transcript
  IFS= read -r ccs_model
  IFS= read -r ccs_ctx_tokens
  IFS= read -r ccs_fast
  IFS= read -r ccs_pc_ttl
  IFS= read -r ccs_pc_expires
  IFS= read -r ccs_pc_observed
  IFS= read -r ccs_pc_tokens
  IFS= read -r ccs_pc_warm
  IFS= read -r ccs_pc_miss_at
  IFS= read -r ccs_pc_miss_cause
} <<EOF
$ccs_fields
EOF

# Fall back to the transcript's own filename, which is the session UUID, when
# session_id is absent (older Claude Code builds).
if [ -z "$ccs_session" ] && [ -n "$ccs_transcript" ]; then
  ccs_session=$(basename "$ccs_transcript" .jsonl | tr -c 'A-Za-z0-9_-' '_')
fi

cache_ttl=""
cache_left=""
cache_state=""   # "" = nothing to show, "unknown" = session known, tier not
cache_cents=""   # cost at risk in whole cents, only when pricing is opted in
cache_tokens=""  # tokens the next request re-caches if the prefix is cold
cache_miss=""    # likely cause of a recent cache miss, as a short label

ccs_now=$(date +%s)
ccs_tier=""      # TTL in seconds: 300 or 3600
ccs_anchor=""    # epoch of the request start the TTL counts from
ccs_geo=""       # 100 or 110, see _is_geo

# --- source 1: prompt_cache on stdin (Claude Code >= 2.1.251) --------------
# The anchor is back-derived from expires_at so that everything below — the
# remaining-time arithmetic, the clamp, the colour bands — is one code path
# for both sources. Anything missing or malformed leaves ccs_pc_anchor empty
# and the transcript decides, exactly as before 2.1.251.
ccs_pc_tier=""
ccs_pc_anchor=""
case "$ccs_pc_ttl" in
  5m) ccs_pc_tier=300 ;;
  1h) ccs_pc_tier=3600 ;;
esac
if [ -n "$ccs_pc_tier" ] && _is_int "$ccs_pc_expires" && [ "$ccs_pc_expires" -gt 0 ]; then
  ccs_pc_anchor=$(( ccs_pc_expires - ccs_pc_tier ))
fi

# Two states in which Claude Code knows the prefix is not warm while the
# numbers above would still show a countdown — or, with expires_at null,
# would fall through to a transcript that does not know:
#
#   - warm:false with expires_at null. The last response carried no cache
#     tokens at all, so nothing was read or refreshed. The transcript would
#     find an older write and count down from it.
#   - recache_tokens_if_cold present and null. Claude Code has just rewritten
#     the conversation (a compaction, or a clearing of old tool results) and
#     the cache does not cover the new one yet; expires_at still describes the
#     prefix that was replaced. The VS Code extension's own cache clock shows
#     cold here for the same reason.
#
# Both are reported as cold by placing the anchor exactly one TTL in the past,
# so the remaining-time path below is unchanged. The second also withholds
# the cost figure: the rewritten conversation's size is not known yet, and
# the context-window total still describes the old one.
ccs_pc_rebuild=""
if [ -n "$ccs_pc_tier" ] && [ "$ccs_pc_observed" != false ]; then
  if [ "$ccs_pc_tokens" = null ]; then
    ccs_pc_rebuild=1
  fi
  if [ -n "$ccs_pc_rebuild" ] || { [ "$ccs_pc_warm" = false ] && [ -z "$ccs_pc_anchor" ]; }; then
    ccs_pc_anchor=$(( ccs_now - ccs_pc_tier ))
  fi
fi

# The transcript is opened when stdin did not settle the tier, and — whatever
# stdin said — when pricing is on, because the inference-geography flag that
# sets the 1.1x multiplier is recorded only in the transcript. When neither
# applies the transcript is never touched and no state file is written.
#
# caching_observed:false is Claude Code reporting that no response this
# session has carried cache tokens: caching is disabled, or the provider or
# gateway does not report it. The transcript can hold nothing more, and there
# is no honest countdown, so the segment says so rather than staying silent.
ccs_need_transcript=""
[ -z "$ccs_pc_anchor" ] && ccs_need_transcript=1
[ -n "${CLAUDE_CACHE_STATUS_PRICING:-}" ] && ccs_need_transcript=1
if [ -z "$ccs_pc_anchor" ] && [ "$ccs_pc_observed" = false ]; then
  cache_state="unknown"
  ccs_need_transcript=""
fi

# --- source 2: the transcript ----------------------------------------------
# -f is true only for regular files, so a fifo, device, or directory supplied
# as transcript_path short-circuits here and `tail` can never block.
if [ -n "$ccs_need_transcript" ] && [ -n "$ccs_transcript" ] && [ -f "$ccs_transcript" ] && [ -n "$ccs_session" ]; then

  ccs_token=$(_stat_token "$ccs_transcript")
  _is_token "$ccs_token" || ccs_token=""

  ccs_dir="${XDG_CACHE_HOME:-$HOME/.cache}/claude-cache-status"
  ccs_state="$ccs_dir/$ccs_session"

  # --- try the cache -------------------------------------------------------
  # State line: "<tier> <anchor_epoch> <change_token> <geo_multiplier>".
  # Validated on read even though we wrote it: a torn or hand-edited file must
  # not reach arithmetic. A hit means the transcript has not changed since we
  # last parsed it, so the anchor and tier are still current and there is no
  # need to touch the transcript at all — which is the common case, because
  # refreshInterval re-runs this script repeatedly while the session sits idle.
  # The fourth field was added in v1.2.0; a three-field file from an earlier
  # release is still accepted and read as the standard (100) multiplier.
  if [ -f "$ccs_state" ] && [ -n "$ccs_token" ]; then
    IFS=' ' read -r s_tier s_anchor s_token s_geo < "$ccs_state" 2>/dev/null
    [ -z "$s_geo" ] && s_geo=100
    if _is_int "$s_tier" && _is_int "$s_anchor" && _is_token "$s_token" &&
       _is_geo "$s_geo" && [ "$s_tier" -gt 0 ]; then
      if [ "$s_token" = "$ccs_token" ]; then
        ccs_tier="$s_tier"      # full hit: tier and anchor both reusable
        ccs_anchor="$s_anchor"
        ccs_geo="$s_geo"
      else
        ccs_tier_prev="$s_tier" # stale: keep the remembered tier as a fallback
        ccs_geo_prev="$s_geo"
      fi
    fi
  fi

  # --- parse the transcript only when it has changed -----------------------
  if [ -z "$ccs_anchor" ]; then
    # Three values: the newest user-side entry (the prompt or tool result
    # Claude Code appends immediately before firing a request — a closer
    # anchor than the assistant timestamp, which is response *end*), the tier
    # from the most recent response that actually wrote to cache, and that
    # response's inference geography. "-" marks an undeterminable tier so it
    # can be distinguished from a determinable one.
    #
    # Subagents are excluded. Current builds keep each subagent's transcript in
    # its own file under <session-id>/subagents/, so nothing of theirs is in
    # this file to begin with; older builds interleaved subagent turns here
    # flagged isSidechain, and the filter stays for them. Either way a subagent
    # refreshes its own prefix, not this conversation's, and it writes at 5m
    # even when the main conversation is on 1h — so counting one would also
    # corrupt tier detection.
    #
    # 400 lines rather than 200: Claude Code now interleaves several small
    # bookkeeping entries per turn (attachment, permission-mode, mode,
    # last-prompt, ai-title, bridge-session, atis-latch ...), so the same
    # number of lines covers fewer turns than it used to. The window is only a
    # cost bound; the remembered tier covers any write-free stretch that
    # exceeds it.
    ccs_raw=$(tail -n 400 "$ccs_transcript" 2>/dev/null | jq -rs '
      def epoch: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
      [ .[] | select(.isSidechain != true) ] as $main
      | ([ $main[] | select(.type == "user") | .timestamp // empty | epoch ] | max) as $start
      | ([ $main[] | select(.type == "assistant")
             | .message.usage // empty
             | select(((.cache_creation.ephemeral_1h_input_tokens // 0)
                     + (.cache_creation.ephemeral_5m_input_tokens // 0)) > 0) ]
         | last) as $u
      | ($u.cache_creation) as $cc
      # Each request writes exactly one tier, and the tier can change mid-session
      # (a subscription that starts drawing on usage credits drops from 1h to
      # 5m). The most recent write is therefore the operative tier. A tier
      # change is accompanied by a full re-write at cache_read 0, so it is
      # never missed.
      #
      # If a single write ever reports BOTH tiers, the shorter one wins: part of
      # the prefix dies in 5 minutes, and over-reporting warmth is the dangerous
      # direction. Not observed in practice, but free to be safe about.
      | (if $cc == null then "-"
         elif (($cc.ephemeral_5m_input_tokens // 0) > 0) then "300"
         else "3600" end) as $ttl
      # inference_geo is "us" when the workspace pins inference to the US, which
      # is billed at 1.1x across the board. Anything else ("global",
      # "not_available", absent) is standard pricing.
      | (if ($u.inference_geo // "") == "us" then "110" else "100" end) as $geo
      | if $start == null then empty else "\($ttl) \(($start | floor)) \($geo)" end
    ' 2>/dev/null)
    IFS=' ' read -r r_tier r_anchor r_geo <<EOF
$ccs_raw
EOF

    if _is_int "$r_anchor"; then
      ccs_anchor="$r_anchor"
      if _is_int "$r_tier" && [ "$r_tier" -gt 0 ]; then
        ccs_tier="$r_tier"
        ccs_geo="$r_geo"
      elif _is_int "${ccs_tier_prev:-}" ; then
        # No cache write in this window, but we established the tier earlier in
        # this session. Remembering it is what lets us avoid defaulting to 5m.
        # The geography travels with it: it was read from the same response.
        ccs_tier="$ccs_tier_prev"
        ccs_geo="${ccs_geo_prev:-100}"
      fi
      _is_geo "$ccs_geo" || ccs_geo=100
    fi

    # --- persist, best effort -------------------------------------------
    # Written only when the transcript changed (roughly once per turn), never
    # on an idle render. Atomic rename so a concurrent reader cannot see a
    # torn line. Every failure here is ignored: the state file is an
    # optimisation, not a dependency.
    if [ -n "$ccs_tier" ] && [ -n "$ccs_anchor" ] && [ -n "$ccs_token" ]; then
      if mkdir -p "$ccs_dir" 2>/dev/null; then
        ccs_tmp="$ccs_state.$$"
        if printf '%s %s %s %s\n' "$ccs_tier" "$ccs_anchor" "$ccs_token" "$ccs_geo" >"$ccs_tmp" 2>/dev/null; then
          mv -f "$ccs_tmp" "$ccs_state" 2>/dev/null || rm -f "$ccs_tmp" 2>/dev/null
        else
          rm -f "$ccs_tmp" 2>/dev/null
        fi
        # Prune abandoned sessions. Guarded so an empty variable can never
        # turn this into a find over the filesystem root.
        case "$ccs_dir" in
          */claude-cache-status) find "$ccs_dir" -maxdepth 1 -type f -mtime +7 -delete 2>/dev/null ;;
        esac
      fi
    fi
  fi
fi

# --- merge: stdin settles tier and anchor when it can ----------------------
# The transcript may still have run above, for the geography or because an
# older state file existed; stdin's figures are the more direct evidence and
# take precedence. Only the multiplier is kept from the transcript.
if [ -n "$ccs_pc_anchor" ]; then
  ccs_tier="$ccs_pc_tier"
  ccs_anchor="$ccs_pc_anchor"
fi
_is_geo "${ccs_geo:-}" || ccs_geo=100

# --- remaining --------------------------------------------------------------
if _is_int "$ccs_tier" && _is_int "$ccs_anchor" && [ "$ccs_tier" -gt 0 ] && _is_int "$ccs_now"; then
  cache_ttl="$ccs_tier"
  cache_left=$(( ccs_tier - (ccs_now - ccs_anchor) ))
  cache_state=""

  # ---- cost at risk (opt-in) --------------------------------------------
  # What expiry costs: you write the prefix again instead of reading it.
  # Cache pricing is a multiple of the normal input price — reads 0.1x (less
  # on a few models, see _read_permille), 5-minute writes 1.25x, 1-hour writes 2x — so
  # the loss is the gap:
  #   5m tier: 1.25 - 0.1 = 1.15x     1h tier: 2.0 - 0.1 = 1.9x
  # At Opus's $5/Mtok that is $5.75/Mtok on the short tier and $9.50 on the
  # long one. The multiplier depends on the tier, which is why this is worth
  # doing here and hard to do without tier detection.
  #
  # Opt-in, because on a Pro or Max subscription you are not billed per token
  # and the figure would imply a cost you will never see. Nothing in the
  # status line input says which billing you are on, so the opt-in IS the
  # signal. All arithmetic is integer cents; no shell float rounding.
  #
  # The token count is prompt_cache.recache_tokens_if_cold when Claude Code
  # supplies it — literally "tokens the next request re-caches if the cache
  # has gone cold by then" — and the context window's total input otherwise
  # (builds before 2.1.251). The two agree to within a turn. Right after a
  # compaction the first is null and the second may still describe the old
  # conversation, so no count is used at all; see ccs_pc_rebuild above.
  #
  # Two modifiers stack on the base price. Fast mode (Fable / Mythos 5.2,
  # Opus 5.5, Opus 5, from the fast_mode flag on stdin) doubles the input rate; it is applied only to
  # the built-in table, because a hand-supplied price is taken as given.
  # US-only inference (from the transcript, remembered with the tier) is a
  # flat 1.1x on everything, so it applies to either.
  ccs_tokens="$ccs_ctx_tokens"
  if _is_int "$ccs_pc_tokens" && [ "$ccs_pc_tokens" -gt 0 ]; then
    ccs_tokens="$ccs_pc_tokens"
  fi
  [ -n "$ccs_pc_rebuild" ] && ccs_tokens=""
  _is_int "$ccs_tokens" && [ "$ccs_tokens" -gt 0 ] && cache_tokens="$ccs_tokens"
  if [ -n "${CLAUDE_CACHE_STATUS_PRICING:-}" ] && _is_int "$ccs_tokens" &&
     [ "$ccs_tokens" -gt 0 ]; then
    case "$CLAUDE_CACHE_STATUS_PRICING" in
      api) ccs_price=$(_price_cents_per_mtok "$ccs_model" "$ccs_fast" "$ccs_tokens") ;;
      *.*) # dollars per million, one or two decimal places
        ccs_p_whole=${CLAUDE_CACHE_STATUS_PRICING%%.*}
        ccs_p_frac=${CLAUDE_CACHE_STATUS_PRICING#*.}00
        _is_int "$ccs_p_whole" && _is_int "${ccs_p_frac%"${ccs_p_frac#??}"}" &&
          ccs_price=$(( ccs_p_whole * 100 + ${ccs_p_frac%"${ccs_p_frac#??}"} )) ;;
      *) _is_int "$CLAUDE_CACHE_STATUS_PRICING" &&
           ccs_price=$(( CLAUDE_CACHE_STATUS_PRICING * 100 )) ;;
    esac

    if _is_int "${ccs_price:-}" && [ "$ccs_price" -gt 0 ]; then
      # Per-mille multipliers: write 2000 (1h) or 1250 (5m), read 100, 50 or
      # 25. Loss = write - read: 1900 / 1150 on most models, 1950 / 1200 on
      # Opus 5.5 and Sonnet 5.5, 1975 / 1225 on Fable and Mythos 5.2 / 5.1.
      if [ "$ccs_tier" -ge 3600 ]; then ccs_write=2000; else ccs_write=1250; fi
      ccs_mult=$(( ccs_write - $(_read_permille "$ccs_model") ))
      # Divide the token count first so the product cannot overflow a 32-bit
      # shell: (tokens/1000) * cents_per_mtok / 1000 == tokens * cents / 1e6
      ccs_loss=$(( ccs_price * ccs_mult / 1000 * ccs_geo / 100 ))
      cache_cents=$(( (ccs_tokens / 1000) * ccs_loss / 1000 ))
    fi
  fi

elif _is_int "$ccs_anchor"; then
  # The session is real and we know when it last spoke, but no cache write has
  # been seen, so the tier is unknown. Distinct from "not a Claude session".
  cache_state="unknown"
fi

# ---- recent miss (Claude Code >= 2.1.260) ---------------------------------
# A miss is a request that re-processed what the cache already held: Claude
# Code paid the write price again for a prefix it should have read. When it
# can tell why, it names the cause, and the segment shows that for ten
# minutes after the miss — long enough to be seen on return to the terminal,
# short enough not to linger into unrelated work. Compactions and tool-result
# clearing are expected rebuilds, not misses, and never appear here.
# CLAUDE_CACHE_STATUS_MISS=0 turns it off.
if [ "${CLAUDE_CACHE_STATUS_MISS:-1}" != 0 ] && [ -n "$ccs_pc_miss_cause" ] &&
   _is_int "$ccs_pc_miss_at" && _is_int "$ccs_now"; then
  ccs_miss_age=$(( ccs_now - ccs_pc_miss_at ))
  if [ "$ccs_miss_age" -ge -60 ] && [ "$ccs_miss_age" -lt 600 ]; then
    cache_miss=$(_miss_label "$ccs_pc_miss_cause")
  fi
fi
# ---- end COMPUTE ----------------------------------------------------------

line=""

# ---------------------------------------------------------------------------
# RENDER  (needs $cache_ttl, $cache_left, $cache_state, $cache_tokens,
#          $cache_cents, $cache_miss, the C_* colours)
# ---------------------------------------------------------------------------
if [ "$cache_state" = "unknown" ]; then
  # An anchor exists but no cache write has been seen, so the tier is unknown
  # and no honest countdown is possible. Say so rather than printing nothing:
  # in a status line, silence is indistinguishable from a broken script.
  line="${C_UNKNOWN}cache ?${C_RESET}"

elif [ -n "$cache_left" ] && [ -n "$cache_ttl" ]; then
  # Clamp: clock skew, or an anchor from a request still in flight, can read as
  # more than a full TTL.
  [ "$cache_left" -gt "$cache_ttl" ] && cache_left="$cache_ttl"

  if [ "$cache_left" -le 0 ]; then
    cache_color="$C_CRIT"
    cache_text="cache cold"
  else
    # Granularity adapts to how much is left. Seconds are noise for most of an
    # hour-long window, but they are the only thing that matters in the last
    # minutes — and a number that never visibly moves is indistinguishable from
    # a frozen one. Because the switch points are absolute, the 5m tier gets
    # M:SS from the start, which is what it needs.
    if [ "$cache_left" -ge 600 ]; then
      cache_text="cache $(( cache_left / 60 ))m"
    elif [ "$cache_left" -ge 60 ]; then
      cache_text="cache $(( cache_left / 60 )):$(printf '%02d' "$(( cache_left % 60 ))")"
    else
      cache_text="cache ${cache_left}s"
    fi

    # Colour bands are fractions of the DETECTED tier, so the same colour means
    # the same urgency whether the window is 5 minutes or an hour. Absolute
    # thresholds cannot do this: "red under 300s" is the entire 5m window and
    # only the last 8% of the 1h one. The 60s floor keeps the short tier from
    # going red too late (15% of 300s is only 45s).
    cache_pct=$(( cache_left * 100 / cache_ttl ))
    if [ "$cache_left" -lt 60 ] || [ "$cache_pct" -lt 15 ]; then
      cache_color="$C_CRIT"
    elif [ "$cache_pct" -lt 50 ]; then
      cache_color="$C_WARN"
    else
      cache_color="$C_OK"
    fi
  fi

  # Cost at risk, when priced. Suppressed below a dime: at the start of a
  # session the figure is pennies and reads as noise.
  if _is_int "${cache_cents:-}" && [ "$cache_cents" -ge 10 ]; then
    cache_text="$cache_text \$$(( cache_cents / 100 )).$(printf '%02d' "$(( cache_cents % 100 ))")"

  # Unpriced and cold: the size of the re-write instead, "cache cold 412k".
  # It is the number Claude Code's own "/clear to save 412k tokens" nudge
  # shows on return, and on a subscription it is the meaningful one — it is
  # what the next message draws from plan usage at the uncached rate. Only
  # when cold: while warm it is the context size, which most status lines
  # already show. Under 1k it is noise.
  elif [ -z "${CLAUDE_CACHE_STATUS_PRICING:-}" ] && [ "$cache_left" -le 0 ] &&
       _is_int "${cache_tokens:-}" && [ "$cache_tokens" -ge 1000 ]; then
    if [ "$cache_tokens" -ge 999500 ]; then   # else "1000k"
      cache_tok_c=$(( (cache_tokens + 50000) / 100000 ))   # tenths of a million
      cache_text="$cache_text $(( cache_tok_c / 10 )).$(( cache_tok_c % 10 ))M"
    else
      cache_text="$cache_text $(( (cache_tokens + 500) / 1000 ))k"
    fi
  fi

  line="${cache_color}${cache_text}${C_RESET}"

  # A recent miss, in amber whatever the countdown's colour: it is a past
  # event to explain, not part of the current urgency.
  if [ -n "$cache_miss" ]; then
    line="$line ${C_WARN}(miss: ${cache_miss})${C_RESET}"
  fi
fi
# ---- end RENDER ----------------------------------------------------------

# '%s', never '%b' — see the _esc note above.
printf '%s\n' "$line"
