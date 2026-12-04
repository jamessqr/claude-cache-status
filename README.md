# claude-cache-status

[![tests](https://github.com/jamessqr/claude-cache-status/actions/workflows/test.yml/badge.svg)](https://github.com/jamessqr/claude-cache-status/actions/workflows/test.yml)

A status line segment for [Claude Code](https://code.claude.com) that shows how
long your prompt cache stays warm.

```
dev@host  ~/code/app  main ±  |  Opus  ▓▓▓▓░░░░▏░ 42%  cache 47m
                                                       ─────────
```

POSIX shell and `jq`. No daemon, no background process, no configuration.

## The problem

Anthropic caches your conversation prefix server-side. A cache read costs about
a tenth of what re-processing the same tokens costs, and the cache is refreshed
for free every time you use it. Walk away for long enough and it expires — your
next message silently re-pays the full write price on the entire conversation.
On a large session that is the most expensive request you will make all day.

Claude Code tells you some of this, after the fact. `/usage` says whether the
cache is warm right now. Come back to a stale session in the terminal and a
footer nudge offers `/clear to save 412k tokens`: that is the size of what your
next message re-sends uncached, but it appears on a fixed 75-minute idle timer
rather than when your cache actually expires, which on the 5-minute tier is
seventy minutes earlier. The VS Code extension has a cache clock beside its
context indicator; the terminal has nothing that counts down. Nothing tells you
how long you have left before you leave, or what missing it costs. This does.

## Two cache lifetimes

There are two cache lifetimes. The API default is **5 minutes**; there is an
opt-in **1-hour** tier that costs 2× on writes. Claude Code picks one per
request, and until v2.1.251 nothing in the UI or the status line input said
which one this session got.

The rules are
[documented](https://code.claude.com/docs/en/prompt-caching#cache-lifetime),
and they have grown. Requests fall into two buckets: the main conversation, and
everything else (subagents, forks, compaction, session titles). By default the
main conversation gets 1 hour on a Claude subscription within plan usage, and 5
minutes on an API key, on a cloud provider, or once a subscription starts
drawing on usage credits; the other bucket gets 5 minutes everywhere. Each
bucket then has its own override — the `promptCacheTtl` and
`subagentPromptCacheTtl` settings, or the `CLAUDE_CODE_PROMPT_CACHE_TTL` and
`CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL` environment variables — and the older
`ENABLE_PROMPT_CACHING_1H` and `FORCE_PROMPT_CACHING_5M` still sit above and
below those in a five-step precedence order, any step of which can come from
managed settings you do not control. Predicting the tier means re-implementing
that table and tracking every revision of it. The docs' own suggestion for
finding out is to run `claude -p "hello" --output-format json` and read
`usage.cache_creation` from the result, which costs a request.

Getting it wrong is not a small error. Assume 5 minutes on a 1-hour session and
the cache is reported dead with 55 minutes still on the clock. Assume 1 hour on
a 5-minute session and 50 minutes of warmth are reported that do not exist.

And the tier can change mid-session. Here is a real transcript switching from
the 5-minute tier to the 1-hour tier, paying a full 728,000-token re-write to
do it:

```
20:23:40   5m   write 986       read 727254
20:24:12   1h   write 728046    read 0        <- tier change, total cache loss
20:24:26   1h   write 980       read 728046
```

It can also change without anything changing on your side. In March 2026 a
[report built on 120,000 logged API
calls](https://github.com/anthropics/claude-code/issues/46829) saw 5-minute
writes go from none to 83% of all cache writes within three days, at roughly
17% more spend over the quarter, with no change to the user's configuration. A
constant that was right in February was wrong in March.

So the tier is read, per session, and re-read as the session goes on. Since
Claude Code v2.1.251 the status line input carries it directly, in a
`prompt_cache` object with the tier and the moment the prefix goes cold; on
older builds it is read from the transcript, where each response records which
tier it wrote to. See [How it works](#how-it-works).

## Install

### As a Claude Code mod (recommended)

Claude Code 2.1.333 and later can run mods, and the countdown now ships as one.
The mod reads the cache tier, expiry and miss causes straight from Claude Code,
so it needs no `jq`, no transcript parsing and no `refreshInterval`: it wakes
when the text would next change. At the prompt of a terminal session:

```text
/plugin install cache-status --marketplace jamessqr/claude-cache-status
```

Answer `y` to add the marketplace, then pick a scope. From a shell:

```sh
claude plugin install cache-status --marketplace jamessqr/claude-cache-status
```

The entry appears under the prompt as `cache 47m`, `cache 4:30`, `cache cold
412k` or, for a terminal session of 200K tokens or more on the 1-hour tier,
`cache 44m to compact`, the time until idle compaction rewrites the
conversation. `/cache-status` prints the figures behind it. Options, set in
`/plugin`:

| Option | Default | |
| --- | --- | --- |
| `pricing` | `off` | `api` for list prices, or your own dollars per million input tokens (`5`, `12.50`) |
| `showMiss` | on | the likely cause of a miss, for ten minutes after it |
| `warnSeconds` | `0` | a toast this many seconds before expiry; `0` is off |

The mod's source is in [`mod/`](mod). The shell script below keeps working for
older Claude Code builds and other status lines, but from v1.6.0 it only gets
price fixes; new features go into the mod.

### As a status line script

Requires `jq` 1.5 or newer (`brew install jq` / `apt install jq`).

```sh
curl -fsSL https://raw.githubusercontent.com/jamessqr/claude-cache-status/v1.6.0/claude-cache-status.sh \
  -o ~/.claude/claude-cache-status.sh
chmod +x ~/.claude/claude-cache-status.sh
```

Then add this to `~/.claude/settings.json`, verbatim — there is nothing to
substitute:

```json
{
  "statusLine": {
    "type": "command",
    "command": "~/.claude/claude-cache-status.sh",
    "refreshInterval": 30
  }
}
```

**`refreshInterval` is required.** Status lines are event-driven: without it the
countdown freezes while you sit at the prompt, which is exactly when you are
looking at it. `30` suits the 1-hour tier. Use `1`–`5` if you want a live
seconds readout — an idle render costs a few milliseconds, so a 1 Hz refresh is
safe. Claude Code v2.1.251 and later also re-run the status line the moment the
cache expires, so the flip to `cache cold` is prompt either way; the numbers
before it still only move on the timer.

The URL is pinned to a release tag, so the bytes you audit are the bytes you
run. There is deliberately no `curl | sh` installer: this reads your session
transcripts, and piping it straight into a shell is the one arrangement that
guarantees nobody read it first. See [Security and
privacy](#security-and-privacy) for what it does and does not touch.

To read it in a checkout, or to run the tests, clone instead — the script has no
dependencies on the rest of the repo and works from anywhere you point at it:

```sh
git clone https://github.com/jamessqr/claude-cache-status
```

Already have a status line? See [Adding this to an existing status
line](#adding-this-to-an-existing-status-line).

#### Or have Claude Code install it

The same result, delegated. In any Claude Code session, prompt:

```text
/statusline Add https://github.com/jamessqr/claude-cache-status to my status
line. Put it on a newline beneath everything else, and set refreshInterval
to 30.
```

and allow the permission prompts as Claude fetches the script and edits your
settings. This is the easy path when you already have a status line you like:
Claude does the merging described in [Adding this to an existing status
line](#adding-this-to-an-existing-status-line) for you. Say `refreshInterval`
explicitly — without it the countdown freezes while you sit at the prompt.

The tradeoff is the obvious one: what runs is whatever was fetched from `main`,
not the tag you audited, and the reading has been delegated to the model. The
script lands on disk either way, so it can still be read — just after the fact
rather than before.

## What you see

| Display | Meaning |
|---|---|
| `cache 47m` (green) | More than half the window remaining |
| `cache 22m` (amber) | 15–50% remaining |
| `cache 6:30` (red) | Under 15% remaining |
| `cache 42s` (red) | Final minute |
| `cache cold 412k` (red) | Expired — your next turn re-pays the write on 412k tokens |
| `cache 47m (miss: tools changed)` | A cache miss in the last 10 minutes, and its likely cause |
| `cache ?` (grey) | Session is live but no cache write has been seen, so the tier is unknown — or caching is off or unreported |
| *(nothing)* | Not a Claude Code session, or no transcript available |

The token count on `cache cold` is the same number Claude Code's
`/clear to save …` nudge shows, and the one that matters on a subscription:
what your next message draws from plan usage at the uncached rate, and roughly
what `/clear` or `/compact` would avoid. It is shown only once the cache is
cold — while warm it is just your context size, which your status line
probably already shows — and not under 1k.

With pricing enabled (below), every countdown and `cache cold` carry a dollar
figure instead: `cache 47m $6.65`.

### Recent misses

A **miss** is a turn that paid to rebuild cache it should have read for
cheap. The cache was still warm, but something about the request changed, so
the API couldn't reuse it and rewrote it at the write price. That is the same
cost as letting it expire, except it happened while you were still working.

Since v2.1.260 Claude Code works out the likely cause, and for ten minutes
after a miss the segment shows it in amber: `cache 47m (miss: tools changed)`.

| Shown | Usually means |
|---|---|
| `tools changed` | An MCP server connected or a plugin or tool was added or removed |
| `system prompt changed` | The system prompt itself changed, for example a different `--append-system-prompt` on resume |
| `idle past 5m` / `idle past 1h` | You were away longer than the cache lifetime. Repeated `idle past 5m` is a sign `promptCacheTtl: "1h"` would pay for itself |
| `server side` | Probably nothing you did: the request matched, but the API had no entry to read |

Other causes are shown under their own names, underscores turned to spaces.
Compactions and tool-result clearing are expected rebuilds, not misses, and
never appear. `CLAUDE_CACHE_STATUS_MISS=0` turns this off.

Two deliberate choices there.

**Precision follows urgency.** Minutes above ten, `M:SS` below, seconds in the
last minute. Seconds are noise for most of an hour, and they are the only thing
that matters at the end — and a number that never visibly changes is
indistinguishable from a frozen one. Because the switch points are absolute, the
5-minute tier gets `M:SS` from the start, which is what it needs.

**Colour is a fraction of the detected tier, never an absolute time.** Green
above 50%, amber 15–50%, red below, with a hard 60-second floor. This is the
whole reason detecting the tier is worth doing: "red under 5 minutes" is the
*entire* 5-minute window and only the last 8% of the 1-hour one. The same colour
means the same urgency on either.

## How it works

Two values are needed: which tier, and when the clock started. There are two
places to get them, tried in order.

### From the status line input (Claude Code v2.1.251 and later)

Claude Code now keeps a per-session ledger of the main conversation's cache
activity and hands the status line a summary of it in a
[`prompt_cache`](https://code.claude.com/docs/en/statusline#prompt-cache-fields)
object. Two of its fields are exactly the two values above:

| Field | Meaning |
|---|---|
| `ttl` | `"5m"` or `"1h"` — the tier of the current cached prefix |
| `expires_at` | Epoch seconds when that prefix leaves its TTL and goes cold |

Claude Code derives the tier from each response's `cache_creation` breakdown,
the same evidence the transcript holds, and falls back to the TTL it asked for
when a response wrote nothing — so a read-only turn never loses the tier. The
ledger also sees things the transcript cannot: a `fork` subagent that reads the
parent's prefix touches the parent's timer, and a compaction is marked so the
next request's size is reported honestly as `recache_tokens_if_cold`. When
`ttl` and `expires_at` are both present and well-formed they are used and the
transcript is not opened. Anything missing or malformed — an older build, a
gateway that strips cache tokens, a value that is not a number — falls through
to the transcript. The countdown then agrees with the `warm`/`cold` word on
`/usage`'s `Prompt cache (main)` line, because it is the same clock.

`prompt_cache` excludes subagents and appears after the main conversation's
first response. `caching_observed: false` means no response this session has
carried cache tokens at all: caching is disabled, or the provider or gateway
does not report it. There is nothing to count down, and the segment says
`cache ?` rather than staying silent.

Two other states read as `cache cold` even though `expires_at` alone would
not say so:

- **Just compacted.** `recache_tokens_if_cold` is `null` right after a
  compaction or a clearing of old tool results, until the next request records
  the rewritten conversation's size. The cache does not cover the new
  conversation yet, and `expires_at` still describes the prefix that was
  replaced. No figure is shown, because nothing yet knows the new size. The
  VS Code extension's cache clock goes red here for the same reason.
- **The last response carried no cache tokens.** `warm` is `false` and
  `expires_at` is `null`: nothing was read or refreshed. Falling back to the
  transcript here would find an older write and count down from it.

### From the transcript (older builds)

Before v2.1.251 the 1h/5m split appeared nowhere but the session transcript,
and that path is kept as the fallback.

**The tier** comes from the most recent response that wrote to cache, via
`usage.cache_creation.ephemeral_1h_input_tokens` versus
`ephemeral_5m_input_tokens`. Each request writes exactly one tier, so the newest
write is the operative one. If a single write ever reports both, the shorter
wins — part of that prefix dies in five minutes, and over-reporting warmth is the
dangerous direction.

**The anchor** is the newest user-side transcript entry: your prompt, or a tool
result. Claude Code appends those immediately before firing a request, which
makes them a close proxy for request *start* — and the cache lifetime is measured
from the start of the request, not the end of the response. Anchoring on the
assistant entry instead would overstate remaining time by the whole streaming
duration of a long turn.

Subagent turns are excluded. A subagent runs against its own cache prefix, so
its activity must not refresh the main conversation's countdown — and it writes
at the 5-minute TTL even when the main conversation is on the 1-hour tier, so
counting one would also corrupt tier detection. Current builds keep each
subagent's transcript in its own file under `<session-id>/subagents/`, so
nothing of theirs is in the main transcript to begin with; older builds
interleaved subagent turns flagged `isSidechain`, and the filter for those
stays in place.

The transcript is also read, on any build, when [pricing](#cost-at-risk-opt-in)
is enabled: the inference-geography flag that sets the 1.1× multiplier is
recorded only there. The tier and anchor still come from the status line input
when it has them; only the multiplier is taken from the transcript.

### Two behaviours of the transcript path that matter more than the detection itself

**The tier is remembered per session.** A cache-read-only turn writes nothing, so
the tier is momentarily invisible in the transcript. Rather than falling back to
a guess, the established tier persists for the session. A tier change is never
missed, because it arrives with an unmissable full re-write at `read 0`.

**When the tier has never been established, it says so.** No cache write seen
means no honest countdown is possible, so it renders `cache ?` instead of
inventing a number. Silence would be worse — in a status line, silence is
indistinguishable from a crashed script.

### Cost at risk (opt-in)

Set `CLAUDE_CACHE_STATUS_PRICING=api` and the segment also shows what expiry
costs you: `cache 47m $6.65`.

The arithmetic is short. Cache pricing is a multiple of the normal input price:
reads are 0.1x, five-minute writes 1.25x, one-hour writes 2x. Expiry means you
write instead of read, so the loss is the gap between them:

| Tier | Loss per million tokens |
|---|---|
| 5-minute | (1.25 − 0.1) = **1.15x** input price |
| 1-hour | (2 − 0.1) = **1.9x** input price |

At Opus 5's $5 per million that is $5.75/M on the short tier and **$9.50/M on
the long one**. A 700,000-token conversation on the 1-hour tier has $6.65
riding on it. The multiplier depends on the tier, which is why a tool that
hardcodes one cannot get this right — hardcoding 1.25x understates a 1-hour
session by 65%.

Several models break the pattern with cheaper reads — and because the loss is
the gap between the write and the read you would have made, a cheaper read
makes expiry slightly *more* expensive, not less:

| Model | Read rate | Loss, 1-hour | Loss, 5-minute |
|---|---|---|---|
| Fable 5.2, Mythos 5.2 ($8) | 0.025x | 1.975x = $15.80/M | 1.225x = $9.80/M |
| Fable 5.1, Mythos 5.1 ($10) | 0.025x | 1.975x = $19.75/M | 1.225x = $12.25/M |
| Opus 5.5 ($4) | 0.05x | 1.95x = $7.80/M | 1.20x = $4.80/M |
| Sonnet 5.5 ($2) | 0.05x | 1.95x = $3.90/M | 1.20x = $2.40/M |

Fable 5 and Mythos 5 keep the standard read rate. The read rate is keyed on the
model id, so it follows a hand-supplied base price too.

The token count is `prompt_cache.recache_tokens_if_cold` when Claude Code
supplies it — literally the tokens the next request re-caches if the cache is
cold by then — and the context window's total input on older builds. The two
agree to within a turn. Right after a compaction the first is `null` and the
second may still describe the old conversation, so no figure is shown until
the next request.

Once the cache is cold the figure stays, because it is then no longer a risk: it
is what your next message costs extra.

**Why opt-in.** On a Pro or Max subscription you are not billed per token, so a
dollar figure would imply a cost you will never see. Nothing in the status line
input reveals which billing you are on, so the opt-in is the signal.

The price table covers Fable 5.2 / 5.1 / 5, Mythos 5.2 / 5.1 / 5, Opus 5.5 /
5 / 4.8 / 4.7 / 4.6 / 4.5, Sonnet 5.5 / 5 / 4.6 / 4.5 and Haiku 5.5 / 4.5 at
list input rates. (Sonnet 5's $2 rate was announced as introductory; Anthropic
made it the standard price in August 2026 and cancelled the September rise to
$3. Sonnet 5.5 launched at the same $2.) Haiku 5.5 has two rate cards chosen
by prompt length — $0.10 per million up to 100K tokens, $0.50 above — and the
prefix size picks between them. An unrecognised model
shows no figure rather than a guess. To price a model that is missing, or if
your rates are not list rates — including rates an organisation has set through
the `modelPricing` managed setting, which this script cannot see — give the
number instead of `api`:

```sh
CLAUDE_CACHE_STATUS_PRICING=5      # $5.00 per million input tokens
CLAUDE_CACHE_STATUS_PRICING=12.50
```

Two billing modifiers are applied on top of the base price:

- **Fast mode.** `/fast` doubles the input rate — $16/Mtok on Fable 5.2 and
  Mythos 5.2, $8 on Opus 5.5, $10 on Opus 5 — and the cache multipliers stack
  on it, so a fast-mode session priced at the standard rate would show half
  the real figure. The status line input carries a `fast_mode` flag, and the
  table doubles those models when it is set. (Opus 4.8 lost fast mode on
  2026-11-30.) A hand-supplied number is taken as given. One
  imprecision: during a fast-mode rate-limit cooldown Claude Code runs at
  standard speed while the flag stays on, so the figure is briefly high — the
  safe direction.
- **US-only inference.** A workspace that pins inference to the US is billed
  1.1x on every token category, cache reads and writes included. Each response
  records this as `usage.inference_geo`, so it is read from the transcript
  alongside the tier and remembered the same way. It applies to a hand-supplied
  number too, since a contracted rate is still billed 1.1x.

Not modelled: the 1.1x premium on regional endpoints under Bedrock and Google
Cloud, which errs toward understating. Figures under ten cents are suppressed as
noise.

### Render cost

On Claude Code v2.1.251 and later, without pricing, a render is one `jq` pass
over stdin and nothing else: no file is opened, no state is written.

When the transcript is needed it is parsed only when it has changed, tracked by
a small per-session state file keyed on the transcript's modification time and
size. The mtime is
read at **fractional** precision deliberately: whole seconds cannot distinguish
two writes in the same second that leave the file the same length, and stale
state would then be served.

Idle re-renders — the common case under `refreshInterval` — reuse the cached
anchor and never touch the transcript. Measured on an M4 Max against a 78 MB
transcript:

| | CPU per render |
|---|---|
| Cold (transcript parsed) | 0.070 s |
| Warm (state reused) | 0.011 s |

## Configuration

There is no config file. Four environment knobs:

- **`CLAUDE_CACHE_STATUS_PRICING`** — unset (default) shows no dollar figure.
  `api` uses the built-in price table; a number is treated as dollars per
  million input tokens. See [Cost at risk](#cost-at-risk-opt-in).
- **`CLAUDE_CACHE_STATUS_MISS`** — `0` hides the [recent-miss
  cause](#recent-misses). Shown by default.
- **`NO_COLOR`** — any non-empty value disables all styling
  ([no-color.org](https://no-color.org)).
- **`XDG_CACHE_HOME`** — where the state file lives (default `~/.cache`).

To change the colours, edit the three `C_*` lines at the top of the script. They
are 256-colour indices; anything ≥ 16 renders identically under every terminal
theme, unlike the basic 8 colours, `BOLD` (which iTerm2 promotes to bright
variants by default) and `DIM` (drawn as 50%-alpha faint text).

## Adding this to an existing status line

The script is marked with two blocks, `---- COMPUTE ----` and
`---- RENDER ----`. Copy both into your own script along with the `_esc`,
`_is_int`, `_stat_token`, `_is_token`, `_is_geo`, `_price_cents_per_mtok` and
`_read_permille` helpers and the `C_*` colours. COMPUTE
goes after the line where you read stdin into `$input`; RENDER goes wherever the
segment belongs.

Two things to fix in your own script while you are there, if they apply:

- **`echo "$input" | jq`** corrupts any JSON containing a backslash under `dash`
  and under `bash` with `xpg_echo`. Backslashes are legal in filenames, so this
  is reachable. Use `printf '%s'`.
- **`printf '%b'`** interprets backslash sequences *inside the values you print*.
  A directory literally named `x\033]0;title\007` is legal, and `%b` turns it
  into a real terminal escape that rewrites your title bar. Use `printf '%s'` and
  build colours from a real `ESC` byte.

## Security and privacy

This reads your session transcripts, so it should be read before it is run. It is
short enough to audit in one sitting.

| | |
|---|---|
| **Reads** | stdin JSON from Claude Code. On builds older than v2.1.251, or when pricing is enabled: the last 400 lines of the transcript it names, and its own state file |
| **Writes** | one state file per session under `$XDG_CACHE_HOME`, only when the transcript is read, holding four integers. No conversation content. Pruned after 7 days |
| **Sends** | nothing. There are no network calls — `grep -E 'curl\|wget\|nc \|ssh' claude-cache-status.sh` comes back empty |
| **Runs** | `jq`, `tail`, `stat`, `date`, `mkdir`, `mv`, `rm`, `find`, `basename`, `tr`. No `eval`, no `sudo`, no constructed commands |

From the transcript it extracts two timestamps, two integer token counts and the
inference-geography flag of one response. No message content, no prompts, no
tool output. The only string it can print is `cache <value>`, optionally
followed by a token count or a dollar figure and a `(miss: <cause>)` note. The
cause name comes from Claude Code and is reduced to `[a-z0-9_]` before it is
printed.

Properties worth stating explicitly:

- The session key is restricted to `[A-Za-z0-9_-]` before it reaches a file path,
  so a `session_id` containing `../` cannot escape the state directory.
- Control characters are stripped from JSON-sourced values, so a filename holding
  a real `ESC` byte cannot emit an escape sequence.
- `prompt_cache` is normalised to an object before its fields are read, and its
  numbers are accepted only as JSON numbers, so a malformed object cannot fail
  the parse and take the transcript path down with it.
- Every integer is validated before arithmetic, including values read back from
  the state file. Unvalidated shell arithmetic evaluates `"abc"` as `0` and
  overflows past 19 digits.
- The transcript read is gated on `[ -f ]`, true only for regular files, so a
  fifo, device, or directory supplied as `transcript_path` can never make `tail`
  block and hang the status line.
- The state file is written by atomic rename, so a concurrent reader cannot see a
  torn line.
- There is no `set -e`, deliberately. A status line that errors is worse than one
  that omits a segment, so malformed input, a missing file, an unwritable cache
  directory, the wrong `jq` version and unparseable timestamps all end in the
  segment simply not appearing.

## Limitations

- **The fallback path depends on transcript fields that are not a documented
  contract** — `.type`, `.timestamp`, `.isSidechain`,
  `.message.usage.cache_creation` and `.message.usage.inference_geo`. The status
  line *input* schema is documented and stable; the transcript JSONL shape is
  not, and the docs [say so
  explicitly](https://code.claude.com/docs/en/sessions): the entry format is
  internal and can change between versions. On Claude Code v2.1.251 and later
  the tier and countdown come from the documented `prompt_cache` object and
  this exposure shrinks to the 1.1× US-only multiplier, read from the
  transcript only when pricing is on. On older builds it is unavoidable: the
  1h/5m split appeared nowhere else, and if a release renames those fields the
  segment vanishes silently and needs a fix.
- **Some of your own actions are invisible misses.** The countdown times the
  cached prefix; it cannot know that your next request will not match it.
  Switching models with `/model`, changing effort on most models (Opus 5.5,
  Sonnet 5.5 and Fable 5.1 keep the cache on the Claude API), connecting an
  MCP server when tool search is off, and turning fast mode on all make the
  next request re-read the whole conversation uncached while the segment still
  shows it warm. Fast mode's header is fixed when a turn starts, so turning it
  on mid-turn costs on the first request of your *next* turn, at fast-mode
  rates; turning it off, the cooldown fallback and turning it back on later all
  keep the cache. The VS Code extension's clock has the same blind spot. See
  [actions that invalidate the
  cache](https://code.claude.com/docs/en/prompt-caching#actions-that-invalidate-the-cache).
- **With prompt caching disabled** (`DISABLE_PROMPT_CACHING` and its per-model
  variants), no cache write ever appears and the segment reads `cache ?`
  indefinitely — which is accurate, if unhelpful: there is no cache to time.
- **A conversation can hold up to four cache breakpoints**, each with its own
  lifetime. This reports one number, tracking the prefix every request reads.
- **On older builds, `/compact` is not seen.** Compaction destroys the prefix.
  On the `prompt_cache` path this reads as `cache cold` until your next request;
  on the transcript path the countdown still refers to the old prefix for that
  window, and corrects itself on the following turn.
- **On older builds, a fork refreshes the cache invisibly.** A `fork` subagent
  inherits this conversation's exact prefix, so its first request reads — and
  therefore refreshes — this conversation's cache. Its transcript is a separate
  file, so the transcript path does not see that and can show less time than
  you actually have while a fork is running; it corrects on your next turn.
  Claude Code's own ledger does account for it, so the `prompt_cache` path is
  not affected.
- **Timing is approximate.** The anchor is a proxy for request start, and the
  display only moves as often as `refreshInterval`.
- **One input is unbounded.** A transcript consisting of a single enormous line
  is handed to `jq` whole, because `tail -n 400` has nothing to trim. Real
  transcripts are many small lines. A byte cap is not implemented because slicing
  mid-line would break the parse and disable the feature more often than the case
  it guards.

## Development

```sh
claude plugin test mod      # the mod: pricing vectors shared with the script, rendering, timers
claude plugin validate .    # the marketplace file, manifest and hooks module
```

```sh
sh tests/claude-cache-status.test.sh          # script under /bin/sh
SH=dash sh tests/claude-cache-status.test.sh  # script under a named shell
```

`SH` selects the shell the *script* is executed with, which is what the
portability claim is about. It is independent of the shell running the harness.

137 checks: the `prompt_cache` path on both tiers with no transcript present,
expiry, clamping, precedence over a disagreeing transcript, no state file
written, five malformed shapes (unknown `ttl`, null or string `expires_at`,
a non-object, absence) each falling back to the transcript, and the two
not-warm states — just compacted, and a response with no cache tokens — read
as cold over a transcript that says otherwise; the cold-state token count at
each rounding boundary, and withheld while warm or under 1k; the recent-miss
note's labels, its ten-minute window, first-cause-only, an unknown cause
passed through, a hostile one stripped, and the off switch; tier detection on
both tiers and on a mixed write, every display granularity boundary, all six
colour bands, tier memory across a write-free window, subagent exclusion,
`NO_COLOR`, corrupt state files and a pre-1.2.0 three-field state file still
honoured, path traversal via `session_id`, control-character stripping, nine
malformed or hostile inputs verified to omit the segment without hanging, and
every pricing path — each model in the table hand-checked against the
arithmetic, the 0.025x read rate on Fable and Mythos 5.2 / 5.1 and the 0.05x
on Opus 5.5 and Sonnet 5.5, Fable 5.2 and Opus 5.5 kept out of the family
entries their ids also match, Haiku 5.5's two rate cards either side of 100K,
fast mode on the models that have it and on those that do not, US-only
inference stacked with each price source, remembered across a write-free window and still applied
when the tier came from stdin, `recache_tokens_if_cold` preferred over the
context total and its `null` withholding the figure, unknown models and garbage
prices producing no figure, and a 1M-token context confirming the integer maths
cannot overflow. Fixtures are generated at run time because every meaningful
case is relative to the current time.

CI runs the suite on every push across six combinations: `sh`, `dash` and `bash`
on Linux, and `sh`, `bash` and `zsh` on macOS. That spread is deliberate — it
covers GNU against BSD `stat` and `date`, and bash 5 against the bash 3.2 that
ships on macOS, which is where portability bugs in a script like this surface.

## Prior art

Claude Code itself now covers part of this, in three places:

- **`/usage`** (v2.1.251+) has a `Prompt cache (main)` line — request count,
  hit ratio, misses with a likely cause, and whether the cache is warm right
  now with its TTL — and the same ledger reaches status lines as
  `prompt_cache`. This script is built on that where it exists.
- **The idle-return nudge** in the terminal (v2.1.84+) suggests `/clear to save
  N tokens` when you come back after 75 minutes or more, with N the current
  context size; Pro plans also get a footer hint once the cache has expired
  (v2.1.92+). Both arrive when you return, not before you leave, and the
  75-minute timer is unrelated to either TTL. `cache cold 412k` is the same
  number, shown from the moment it applies.
- **The VS Code extension** has a prompt cache clock beside its context
  indicator that counts down from the detected 5-minute or 1-hour lifetime and
  turns red when it runs out or right after a compaction. If you work in VS
  Code, you may not need this. In the terminal there is no equivalent, and the
  clock has no cost figure, colour bands, seconds readout or miss cause.

Several other projects address this, with different tradeoffs. Worth reading
before choosing:

- **[KatsuJinCode/claude-cache-countdown](https://github.com/KatsuJinCode/claude-cache-countdown)**
  — the most featured. A standalone Python ticker with escalating audible alerts,
  multi-session tracking, a dollars-at-risk readout, and four display backends.
  Its TTL is a CLI flag defaulting to 295 s, and its clock starts at the `Stop`
  hook, i.e. after the response finished streaming.
- **[joeyda3rd/claude-cache-timer](https://github.com/joeyda3rd/claude-cache-timer)**
  — closest in spirit: a hook stamps an expiry, the status line counts down.
  ~30 lines. TTL hardcoded to 3600 with instructions to hand-edit two files for
  the other tier.
- **[fifthadj/claude-cache-keepalive](https://github.com/fifthadj/claude-cache-keepalive)**
  — also detects the tier from `cache_creation`, and adds a PTY-host keepalive
  that injects a cheap request to hold the cache open. If you would rather
  prevent expiry than watch it, start here.
- **[ilia-pluzhnikov/claude-code-statusline](https://github.com/ilia-pluzhnikov/claude-code-statusline)**
  — a full status line in dependency-free Node.js (model, git state, context,
  rate limits) whose cache segment detects the tier from the transcript the
  same way this does, alongside read/write counters from the status line input.
- **[cnighswonger/claude-code-coffee](https://github.com/cnighswonger/claude-code-coffee)**
  — infers the tier from quota state rather than from cache writes, and sets a
  cron cadence accordingly.
- **[she-llac/claude-counter](https://github.com/she-llac/claude-counter)** — by
  far the most popular cache timer, but a browser extension for claude.ai rather
  than the CLI. It cannot detect the tier: the endpoint it intercepts returns no
  usage data.
- **[jesserobbins gist](https://gist.github.com/jesserobbins/ff344a13f3b90cddb8e6b1e19e7e604e)**
  — the smallest version of the idea, in about 20 lines.

This one detects the tier rather than taking it as configuration, remembers it
across turns that write nothing, and reports it as unknown rather than guessed
when it has never been seen; on builds that expose it, the tier and expiry come
straight from Claude Code's own ledger. The cost figure follows from the same
detection, since the write multiplier differs by tier and the read rate by
model.

## Licence

MIT. Unofficial and not affiliated with Anthropic.
