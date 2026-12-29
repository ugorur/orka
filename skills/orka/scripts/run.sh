#!/usr/bin/env bash
# Run one task card on a headless CLI, or prepare it for a native sub-agent, and record the attempt.
#
#   .orka/bin/run.sh <card> <role> [worktree]                   # role from .orka/orka.json
#   .orka/bin/run.sh <card> <cli> <model> <effort> [worktree]   # explicit override
#
# <card> is .orka/tasks/<card>.md. The worktree defaults to <worktreeDir>/<card> and is created
# from the current HEAD on branch orka/<card> if missing. Output: .orka/runs/<card>/attempt-N/
# (report.txt = the worker's final message, meta.json = exit code/seconds/commits/usage). Native
# sub-agents leave pending after preparation; finish.sh writes their meta.json.
# Per-slot values (.orka/env/<slot>.env, slot = card id before the first "-") are exported
# and appended to the prompt. One worker per worktree at a time; review/QA cards pass the
# implementation's worktree. Do not edit files in .orka/bin while any card is running.
set -u
orka=$(cd "$(dirname "$0")/.." && pwd)
project=$(dirname "$orka")
conf="$orka/orka.json"
# shellcheck source=/dev/null
. "$orka/bin/lib.sh"
die() { echo "orka: $*" >&2; exit 2; }
[ $# -ge 2 ] || die "usage: run.sh <card> <role> [worktree] | run.sh <card> <cli> <model> <effort> [worktree]"
[ -f "$conf" ] || die "missing $conf (run the Orka bootstrap first)"
card=$1
task="$orka/tasks/$card.md"
[ -f "$task" ] || die "missing card $task"

role_run=0
fallback_model=
if jq -e --arg r "$2" '.team[$r]' "$conf" >/dev/null 2>&1; then
  role_run=1
  role=$2
  cli=$(jq -r --arg r "$role" '.team[$r].cli' "$conf")
  model=$(jq -r --arg r "$role" '.team[$r].model // ""' "$conf")
  effort=$(jq -r --arg r "$role" '.team[$r].effort // ""' "$conf")
  fallback_model=$(jq -r --arg r "$role" '.team[$r].fallbackModel // ""' "$conf")
  wt=${3:-}
else
  [ $# -ge 4 ] || die "'$2' is not a role in orka.json; explicit form needs <cli> <model> <effort>"
  role=custom cli=$2 model=$3 effort=$4 wt=${5:-}
fi

jq -e 'if has("budget") then
         (.budget | type == "number" and . >= 0 and floor == .)
       else true end' "$conf" >/dev/null 2>&1 \
  || die "budget must be an integer >= 0"
if [ "${ORKA_BUDGET+x}" = x ]; then
  budget=$ORKA_BUDGET
else
  budget=$(jq -r '.budget // 0' "$conf")
fi
case $budget in ''|*[!0-9]*) die "budget must be an integer >= 0" ;; esac
budget=$(awk -v n="$budget" 'BEGIN {printf "%.0f", n}')

if [ "$role_run" -eq 1 ] && [ "$effort" != minimal ]; then
  original_effort=$effort
  steps=0
  while [ "$steps" -lt "$budget" ]; do
    case $effort in
      max) effort=xhigh ;;
      xhigh) effort=high ;;
      high) effort=medium ;;
      medium) effort=low ;;
      low) break ;;
      *) break ;;
    esac
    steps=$((steps + 1))
  done
  [ "$effort" = "$original_effort" ] \
    || echo "orka: budget $budget: $role effort $original_effort -> $effort" >&2
fi
native=0
[ "$cli" != subagent ] || native=1
transport="" conversation="" as_user=false
if [ "$cli" = agy ]; then
  transport=$(jq -er '.antigravity.transport // "cli" | strings' "$conf") || die "invalid antigravity.transport"
  conversation=$(jq -er '.antigravity.conversation // "" | strings' "$conf") || die "invalid conversation setting"
  if [ -n "$conversation" ]; then
    [[ $conversation =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]] || die "invalid conversation UUID"
  fi
  case "$transport" in
    desktop)
      [ -n "$conversation" ] && jq -e '.antigravity.readOnly == true' "$conf" >/dev/null || die "desktop requires a pinned UUID and readOnly: true"
      [ -z "$effort" ] || die "desktop agentapi has no separate effort flag"
      if [ -n "$model" ]; then
        jq -e '.antigravity.asUser == true' "$conf" >/dev/null || die "desktop model override requires explicit asUser: true"
        as_user=true
      fi
      native=1 ;;
    cli)
      [ -n "$conversation" ] || jq -e '.antigravity.allowNew == true' "$conf" >/dev/null || die "pin a CLI conversation or opt into allowNew: true"
      export ORKA_AGY_CONVERSATION="$conversation"
      if jq -e '.antigravity.readOnly == true' "$conf" >/dev/null; then
        export ORKA_AGY_READ_ONLY=1
      else export ORKA_AGY_READ_ONLY=0; fi ;;
    *) die "unknown antigravity.transport" ;;
  esac
fi
adapter="$orka/bin/workers/$cli.sh"
[ "$cli" = subagent ] || [ -x "$adapter" ] || die "no worker adapter $adapter"

if [ -z "$wt" ]; then
  wtdir=$(jq -r '.worktreeDir // empty' "$conf")
  [ -n "$wtdir" ] || wtdir="../$(basename "$project")-wt"
  case $wtdir in /*) ;; *) wtdir="$project/$wtdir" ;; esac
  wt="$wtdir/$card"
fi
if [ ! -d "$wt" ]; then
  mkdir -p "$(dirname "$wt")"
  git -C "$project" worktree add -q -b "orka/$card" "$wt" HEAD || die "could not create worktree $wt"
fi
# Workers run unrestricted: only ever at the root of a linked (non-main) worktree of this repository.
real() { (cd "$1" 2>/dev/null && pwd -P); }
wt=$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null) && wt=$(real "$wt") || die "$wt is not inside a git worktree"
gitdir() { real "$(git -C "$1" rev-parse --path-format=absolute "$2" 2>/dev/null)"; }
[ "$(gitdir "$wt" --git-common-dir)" = "$(gitdir "$project" --git-common-dir)" ] || die "$wt is not a worktree of $project"
[ "$(gitdir "$wt" --git-dir)" != "$(gitdir "$wt" --git-common-dir)" ] || die "refusing to run a worker in the main checkout ($wt)"

# One worker per worktree at a time. The lock is a symlink whose target is the owner's pid:
# creating it is atomic and publishes the owner in the same step; only the owner removes it.
# A lock whose owner died (runner killed with -9) is never taken over automatically: two runners
# reclaiming it at once could both win. Fail closed and let the orchestrator remove it.
lock="$orka/runs/.locks/$(printf '%s' "$wt" | tr '/ ' '__')"
mkdir -p "$orka/runs/.locks"
tries=0
until orka_lock_claim "$lock" "$$"; do
  tries=$((tries + 1)); [ $tries -le 20 ] || die "could not lock $wt ($lock)"
  owner=$(orka_lock_owner "$lock" 2>/dev/null) || continue   # released meanwhile: try again
  kill -0 "$owner" 2>/dev/null && die "a worker (pid $owner) is already running in $wt"
  die "stale lock: pid $owner is gone. Check that no worker is still running in $wt, then: rm $lock"
done
a=
card_lock=
chat_lock=
cleanup() {
  orka_lock_release "$lock" "$$" || true
  [ -n "$a" ] && rm -f "$a/running"
  if [ -n "$chat_lock" ] && { [ -z "$a" ] || [ ! -f "$a/pending" ]; }; then
    rmdir "$chat_lock" 2>/dev/null || true
  fi
  if [ -n "$card_lock" ] && [ -n "$a" ] &&
     [ "$(orka_lock_owner "$card_lock" 2>/dev/null)" = "$a/pending" ] && [ ! -f "$a/pending" ]; then
    orka_lock_release "$card_lock" "$a/pending" || true
  fi
}
trap cleanup EXIT
# One live request per pinned conversation, even across different card worktrees.
if [ "$cli" = agy ] && [ -n "$conversation" ]; then
  chat_dir="$orka/runs/.locks/agy-$conversation"
  mkdir "$chat_dir" 2>/dev/null || die "this Antigravity conversation already has an open attempt (inspect stale locks manually)"
  chat_lock=$chat_dir
fi

# Native sub-agents outlive this runner. Check pending state only while holding the worktree
# lock, so no worker can slip in between this scan and attempt allocation.
for pending in "$orka"/runs/*/attempt-*/pending; do
  [ -f "$pending" ] || continue
  pending_wt=$(jq -er '.worktree | strings | select(length > 0)' "$pending" 2>/dev/null) \
    || die "invalid pending state in $pending"
  if [ "$pending_wt" = "$wt" ]; then
    pending_card=$(jq -r '.card // "unknown"' "$pending")
    die "subagent card $pending_card is still pending in $wt; finish or abandon it first"
  fi
done

out="$orka/runs/$card"
mkdir -p "$out"
n=$(ls "$out" | sed -n 's/^attempt-\([0-9]*\)$/\1/p' | sort -n | tail -1)
n=$((${n:-0} + 1))
until mkdir "$out/attempt-$n" 2>/dev/null; do n=$((n + 1)); done
a="$out/attempt-$n"

# A native sub-agent may be prepared in a caller-supplied worktree, so the worktree lock alone
# cannot prevent two open attempts for one card. This persistent marker is claimed atomically and
# is released only by finish/--abandon (or cleanup if preparation fails before pending is written).
if [ "$native" -eq 1 ]; then
  card_lock="$orka/runs/.locks/card-$card"
  if ! orka_lock_claim "$card_lock" "$a/pending"; then
    rmdir "$a" 2>/dev/null || true
    a=
    die "subagent card $card already has an open attempt; finish or abandon it first"
  fi
fi

start=$(date +%s)
printf '%s\n' "$wt" > "$a/worktree"
echo "$$ $start $role" > "$a/running"

slot=${card%%-*}
envf="$orka/env/$slot.env"
{
  printf 'ORKA_WORKER — you are a worker on an Orka team. Do this card; do not orchestrate.\n'
  if [ "$transport" = desktop ]; then
    # This is not a linked-worktree agent. Do not send contradictory build/commit
    # instructions, environment facts, or incidental common project information.
    echo "Read-only desktop handoff: do not execute tools, edit files or commit."
    cat "$task"
  elif [ "$cli" = agy ] && { [ -n "$conversation" ] || [ "${ORKA_AGY_READ_ONLY:-0}" = 1 ]; }; then
    echo "Read-only CLI planning: no tools, edits, external actions or commits."
    cat "$task"
  else
  if [ "$native" -eq 1 ]; then
    printf 'Your working directory is `%s` — `cd` there in every shell command or use absolute paths; work and commit only there.\n\n' "$wt"
  else
    printf '\n'
  fi
  cat "$orka/bin/rules.md"; echo
  [ -f "$orka/COMMON.md" ] && { cat "$orka/COMMON.md"; echo; }
  cat "$task"
  printf '\n## Run facts (literal values; your tool shell may not inherit variables)\n'
  printf -- '- Card: `%s` · slot: `%s` · worktree: `%s` · branch: `%s`\n' "$card" "$slot" "$wt" "$(git -C "$wt" branch --show-current)"
  printf -- '- Orka home: `%s` (sub-cards, runner and templates live here)\n' "$orka"
  if [ -f "$envf" ]; then
    while IFS= read -r assignment || [ -n "$assignment" ]; do
      case $assignment in
        APP_PORT=*|DB_PORT=*|PORT=*) [[ ${assignment#*=} =~ ^[0-9]+$ ]] || continue ;;
        DB_NAME=*) [[ ${assignment#*=} =~ ^[a-zA-Z0-9_-]+$ ]] || continue ;;
        *) continue ;;
      esac
      export "$assignment"
      printf -- '- %s\n' "$assignment"
    done < "$envf"
  fi
  fi
} > "$a/prompt.md"

before=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
if [ "$native" -eq 1 ]; then
  jq -n --arg card "$card" --arg role "$role" --arg cli "$cli" --arg model "$model" --arg effort "$effort" \
    --arg wt "$wt" --arg base "$before" --argjson started "$start" --arg transport "$transport" --arg conversation "$conversation" --argjson as_user "$as_user" \
    '{card:$card, role:$role, cli:$cli, model:$model, effort:$effort, worktree:$wt, base:$base, started:$started} + (if $cli == "agy" then {transport:$transport,conversation:$conversation,as_user:$as_user} else {} end)' \
    > "$a/pending.tmp" && mv "$a/pending.tmp" "$a/pending" || die "could not write $a/pending"
  if [ "$cli" = agy ]; then
    echo "Antigravity desktop: pending (NOT delivered). See docs/antigravity.md."
    printf '  attempt:  %s\n' "$a"
  fi
  printf 'subagent %s attempt %s\n' "$card" "$n"
  printf '  model:    %s\n' "$model"
  printf '  worktree: %s      (the sub-agent must work only here)\n' "$wt"
  printf '  prompt:   %s\n' "$a/prompt.md"
  printf '  report:   %s   (save the sub-agent'"'"'s final message here)\n' "$a/report.txt"
  printf '  then:     .orka/bin/orka finish %s [exit-code]\n' "$card"
  exit 0
fi

timeout_min=$(jq -r '.timeoutMinutes // 120' "$conf")
tbin=$(command -v timeout || command -v gtimeout) || die "'timeout' is required (macOS: brew install coreutils)"
cliv=$(command -v "$cli" >/dev/null && "$cli" --version 2>/dev/null < /dev/null | head -1)
# Workers must not inherit the orchestrator's own agent session (a Claude Code orchestrator exports
# its session id and messaging socket/token to child processes).
unset CLAUDECODE CLAUDE_CODE_SESSION_ID CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_EXECPATH \
  CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_MESSAGING_TOKEN CLAUDE_CODE_SESSION_ATTENDED CLAUDE_PID CLAUDE_EFFORT
stopped=0
wpid=
run_adapter() {
  # timeout runs the worker in its own process group and passes signals on to the whole group,
  # so stopping this runner (TERM/INT/HUP) stops the worker too, and we still write meta.json.
  ORKA_WT=$wt ORKA_MODEL=$model ORKA_EFFORT=$effort ORKA_PROMPT="$a/prompt.md" ORKA_OUT=$a \
    "$tbin" --kill-after=60 "${timeout_min}m" bash "$adapter" < /dev/null 2> "$a/err.txt" &
  wpid=$!
  trap 'kill -TERM $wpid 2>/dev/null; stopped=1' TERM INT HUP
  # A signal interrupts `wait`; keep waiting until the worker group is really gone.
  while :; do wait $wpid; rc=$?; kill -0 $wpid 2>/dev/null || break; done
  # Whatever is left in the worker's process group (children that ignored TERM) goes too,
  # before the lock and running marker are released.
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 -- -"$wpid" 2>/dev/null || break
    kill -TERM -- -"$wpid" 2>/dev/null; sleep 1
  done
  kill -KILL -- -"$wpid" 2>/dev/null
  [ "$stopped" -eq 1 ] && [ "$rc" -eq 0 ] && rc=143
}

model_rejection() {
  local f
  for f in "$a/err.txt" "$a"/log*; do
    [ -f "$f" ] || continue
    awk '{
      line = tolower($0)
      if (line ~ /model/ && line ~ /(not found|not supported|unsupported|does not exist|invalid|unknown|not available|no access|not allowed)/) {
        print substr($0, 1, 200)
        exit
      }
    }' "$f"
  done | awk 'NR == 1 {print; exit}'
}

fallback_used=0
fallback_from=
fallback_reason=
run_adapter
end=$(date +%s)
after=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
commits=$(git -C "$wt" rev-list --count "$before..$after" 2>/dev/null || echo 0)

if [ "$cli" != agy ] && [ "$role_run" -eq 1 ] && [ "$stopped" -eq 0 ] \
   && [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ "$rc" -ne 137 ] \
   && [ "${commits:-0}" -eq 0 ] \
   && [ $((end - start)) -le 120 ] && [ -n "$model" ] && [ "$model" != "$fallback_model" ]; then
  fallback_reason=$(model_rejection)
  if [ -n "$fallback_reason" ]; then
    fallback_used=1
    fallback_from=$model
    if [ -n "$fallback_model" ]; then fallback_label=$fallback_model; else fallback_label="the CLI default"; fi
    fallback_message="orka: $cli rejected model $model; retrying with $fallback_label"
    echo "$fallback_message" >&2
    echo "$fallback_message" >> "$a/fallback.txt"
    mv "$a/err.txt" "$a/err.first.txt"
    rm -f "$a/report.txt" "$a/usage.json"
    model=$fallback_model
    run_adapter
    end=$(date +%s)
    after=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
    commits=$(git -C "$wt" rev-list --count "$before..$after" 2>/dev/null || echo 0)
  fi
fi

usage=null
jq -se 'length == 1 and (.[0] | type == "object")' "$a/usage.json" >/dev/null 2>&1 && usage=$(jq -c '.' "$a/usage.json")
timed_out=0
[ "$stopped" -eq 0 ] && { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; } && timed_out=1
orka_write_meta "$a/meta.json" "$card" "$cliv" "$role" "$cli" "$model" "$effort" "$wt" \
  "$before" "$after" "$n" "$rc" "$((end - start))" "$start" "${commits:-0}" "$usage" "$stopped" "$timed_out" \
  || { echo "orka: could not write $a/meta.json" >&2; [ "$rc" -eq 0 ] && rc=70; }
[ "$fallback_used" -eq 0 ] || {
  jq --arg from "$fallback_from" --arg reason "$fallback_reason" \
    '. + {modelFallback:{from:$from, reason:$reason}}' "$a/meta.json" > "$a/meta.json.tmp" \
    && mv "$a/meta.json.tmp" "$a/meta.json" \
    || { echo "orka: could not record model fallback in $a/meta.json" >&2; [ "$rc" -eq 0 ] && rc=70; }
}
# The orchestrator reads reports; mask obvious secrets a worker may have echoed.
# ponytail: pattern-based, catches KEY=value / Bearer / sk- style only; not a DLP.
[ -f "$a/report.txt" ] && orka_mask_report "$a/report.txt"
[ -s "$a/report.txt" ] || echo "orka: worker left no report (see $a/err.txt)" >&2
echo "done $card rc=$rc $((end - start))s commits=$commits -> $a"
exit "$rc"
