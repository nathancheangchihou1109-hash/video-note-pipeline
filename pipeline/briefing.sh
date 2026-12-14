#!/bin/bash
# briefing.sh — put new video notes into Gmail drafts for the morning voice-mode briefing.
#
# Each note not yet briefed becomes one Gmail DRAFT (never sent) whose body is the
# COMPLETE note, verbatim. In the morning, Claude voice mode on the phone reads the
# drafts and talks them through. Nothing is pre-summarised: the notes are already a
# summary of each video, and a summary of that would lose detail.
#
# "Briefed" is tracked by video id (from each note's `source:` line), never by
# timestamps, so moving notes into folders or re-sharing links can't confuse it.
#
#   briefing.sh            create drafts for every unbriefed note
#   briefing.sh --dry-run  list what would be briefed, change nothing
#   briefing.sh --seed     mark every note currently in the vault as briefed
set -uo pipefail

BASE="${VIDNOTE_HOME:-$HOME/.claude/video-notes}"
# shellcheck source=/dev/null
source "$BASE/config.sh" || { echo "missing $BASE/config.sh (copy config.example.sh)" >&2; exit 1; }
BRIEFED="$BASE/briefed-ids.txt"
LOG="$BASE/briefing.log"
LOCKDIR="$BASE/.briefing.lock.d"
WORK="$BASE/.briefing-work"
CLAUDE="${CLAUDE:-$HOME/.local/bin/claude}"
TIMEOUT=900   # per claude call
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

MODE="${1:-run}"
log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG"; if [ "$MODE" != run ] || [ -t 1 ]; then echo "$*"; fi; }

# --- one briefing at a time ------------------------------------------------
if [ -d "$LOCKDIR" ] && [ -n "$(find "$LOCKDIR" -maxdepth 0 -mmin +120 2>/dev/null)" ]; then rmdir "$LOCKDIR"; fi
mkdir "$LOCKDIR" 2>/dev/null || { echo "briefing already running"; exit 0; }
trap 'rmdir "$LOCKDIR" 2>/dev/null; rm -rf "$WORK"' EXIT
touch "$BRIEFED"

# If the watcher is mid-way through writing a note, wait for it (up to 2h) so a
# half-written note is never briefed. Its lock dir exists only while it runs.
for _ in $(seq 1 120); do [ -d "$BASE/.lock.d" ] || break; sleep 60; done

# The video id a note is about: its frontmatter source:/source_url: link, reduced
# with the same pattern the watcher uses; other links fall back to the bare URL.
note_id() {
  local src id
  src="$(awk 'NR==1 && !/^---[[:space:]]*$/ {exit}
              /^---[[:space:]]*$/ {n++; if (n==2) exit; next}
              n==1 && /^source(_url)?:/ {sub(/^source(_url)?:[[:space:]]*/,""); gsub(/["'\'']/,""); print; exit}' "$1")"
  case "$src" in http*) ;; *) return 1 ;; esac
  id="$(printf '%s' "$src" | grep -oE '(watch\?v=|youtu\.be/|/video/|/embed/|/shorts/)[A-Za-z0-9_-]{6,}' | head -1 | grep -oE '[A-Za-z0-9_-]{6,}$')"
  [ -n "$id" ] || id="$(printf '%s' "$src" | sed -E 's|[?#].*||; s|/+$||')"
  printf '%s' "$id"
}
note_title() {
  local t; t="$(awk '/^title:/ {sub(/^title:[[:space:]]*/,""); gsub(/["]/,""); print; exit}' "$1")"
  [ -n "$t" ] && printf '%s' "$t" || basename "$1" .md
}

# --- every video note in the vault, oldest first: "mtime<TAB>id<TAB>path" ---
mkdir -p "$WORK"
find "$VAULT" -name '*.md' -not -path '*/.obsidian/*' -not -path '*/.archify/*' -not -path '*/.trash/*' -print0 \
| while IFS= read -r -d '' f; do
    id="$(note_id "$f")" || continue
    printf '%s\t%s\t%s\n' "$(stat -f %m "$f")" "$id" "$f"
  done | sort -n > "$WORK/all.tsv"

if [ "$MODE" = "--seed" ]; then
  cut -f2 "$WORK/all.tsv" | sort -u > "$BRIEFED"
  echo "seeded: $(wc -l < "$BRIEFED" | tr -d ' ') notes marked as already briefed"
  exit 0
fi

# Unbriefed notes; if two notes cite the same video, the newest one wins.
# FILENAME==ARGV[1], not NR==FNR: the briefed list is empty on the first run.
awk -F'\t' 'FILENAME==ARGV[1] {done[$0]=1; next} !($2 in done) {last[$2]=$0; order[$2]=FNR}
            END {for (k in last) print order[k] "\t" last[k]}' "$BRIEFED" "$WORK/all.tsv" \
  | sort -n | cut -f2- > "$WORK/todo.tsv"
N=$(grep -c . "$WORK/todo.tsv")

if [ "$N" -eq 0 ]; then log "nothing new to brief"; exit 0; fi
if [ "$MODE" = "--dry-run" ]; then
  echo "would brief $N note(s):"
  cut -f3 "$WORK/todo.tsv" | while IFS= read -r f; do echo "  - $(note_title "$f")  [$(note_id "$f")]"; done
  exit 0
fi

# --- auth gate: an expired login or locked Keychain means try again next run ---
AUTH="$(perl -e 'alarm 90; exec @ARGV' "$CLAUDE" -p "ok" </dev/null 2>&1)"
if printf '%s' "$AUTH" | grep -qi "Failed to authenticate\|OAuth session expired\|Not logged in\|EPERM\|Please run .*login"; then
  log "CREDENTIALS UNAVAILABLE — $N note(s) left unbriefed; will retry next run"
  exit 0
fi

DATE="$(date '+%Y-%m-%d')"
TITLES="$(cut -f3 "$WORK/todo.tsv" | while IFS= read -r f; do note_title "$f"; echo; done)"
i=0; ok=0
while IFS=$'\t' read -r _ id f; do
  i=$((i+1))
  title="$(note_title "$f")"
  subject="Morning Briefing $DATE ($i/$N) — $title"

  # Body = a short header (overview on draft 1) + the complete note, verbatim.
  body="$WORK/body-$i.txt"
  {
    echo "Morning Briefing $DATE — note $i of $N: $title"
    if [ "$i" -eq 1 ]; then
      echo "New notes since the last briefing:"
      printf '%s\n' "$TITLES" | grep . | awk '{print "  " NR ". " $0}'
    fi
    echo "========================================"
    echo
    cat "$f"
  } > "$body"

  # Create the draft. </dev/null so claude never reads this loop's input.
  out="$( (cd "$WORK" && caffeinate -i perl -e 'alarm shift @ARGV; exec @ARGV' "$TIMEOUT" "$CLAUDE" -p \
"Use the Gmail create_draft tool exactly once to create a DRAFT. Never send anything.
- subject: $subject
- leave to, cc and bcc empty; no attachments
- body: the complete contents of the file $body, copied verbatim, character for character. Read the whole file first. Do not summarize, translate, reformat, re-wrap, or omit anything, however long it is.
After creating it, print exactly one line: DRAFT_ID=<the draft id>" \
      --permission-mode bypassPermissions ) </dev/null 2>&1)"
  draft="$(printf '%s' "$out" | grep -oE 'DRAFT_ID=[^[:space:]]+' | tail -1 | cut -d= -f2)"
  if [ -z "$draft" ]; then
    log "FAILED to create draft for: $title [$id]"; continue
  fi

  # Verify independently: the draft must end with the note's last line and contain
  # a line from its middle (lines with links are skipped: Gmail rewrites URLs).
  lastl="$(grep -v 'http' "$f" | grep -vE '^[[:space:]]*$' | tail -1 | sed 's/[[:space:]]*$//')"
  midl="$(grep -v 'http' "$f" | awk 'length($0) >= 20' | awk '{a[NR]=$0} END {print a[int((NR+1)/2)]}' | sed 's/[[:space:]]*$//')"
  ver="$( (cd "$WORK" && perl -e 'alarm shift @ARGV; exec @ARGV' 300 "$CLAUDE" -p \
"Call the Gmail get_draft tool for draftId $draft. Then answer about its plaintextBody, printing exactly two lines and nothing else:
ENDS_OK=yes if this exact line appears among the last 15 non-empty lines of the body (ignoring trailing spaces): $lastl  (otherwise ENDS_OK=no)
MID_OK=yes if the body contains this exact line: $midl  (otherwise MID_OK=no)" \
      --permission-mode bypassPermissions ) </dev/null 2>&1)"
  if printf '%s' "$ver" | grep -q 'ENDS_OK=yes' && printf '%s' "$ver" | grep -q 'MID_OK=yes'; then
    echo "$id" >> "$BRIEFED"; ok=$((ok+1))
    log "briefed ($i/$N): $title [$id] draft=$draft"
  else
    log "UNVERIFIED draft $draft for: $title [$id] — not marked briefed; will retry next run ($(printf '%s' "$ver" | tr '\n' ' ' | cut -c1-80))"
  fi
done < "$WORK/todo.tsv"

log "done: $ok of $N note(s) briefed"
