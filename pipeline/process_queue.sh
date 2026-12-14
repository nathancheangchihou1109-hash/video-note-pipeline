#!/bin/bash
# process_queue.sh
# Poll the private ntfy.sh topic for newly-shared video URLs and, for each one,
# run the note-generation prompt (prompt.txt) (URL substituted) via a headless `claude`
# run inside the vault. Triggered every 2 minutes by the launchd agent in launchd/
#
# Success is judged by FILES ACTUALLY WRITTEN, not by claude's exit code —
# claude can exit 0 having produced nothing (e.g. if it backgrounds work and
# quits). Failures are retried once, then recorded in failed-links.txt.

set -uo pipefail

# --- Config ---------------------------------------------------------------
BASE="${VIDNOTE_HOME:-$HOME/.claude/video-notes}"
# config.sh sets VAULT (your Obsidian vault) and TOPIC (your private ntfy topic).
# shellcheck source=/dev/null
source "$BASE/config.sh" || { echo "missing $BASE/config.sh (copy config.example.sh)" >&2; exit 1; }
PROMPT_FILE="$BASE/prompt.txt"
POLLER="$BASE/ntfy_poll.py"
STATE="$BASE/ntfy.state"
LOG="$BASE/watcher.log"
FAILED="$BASE/failed-links.txt"
PENDING="$BASE/pending.txt"
LOCKDIR="$BASE/.lock.d"
CLAUDE="${CLAUDE:-$HOME/.local/bin/claude}"
TIMEOUT=5400   # 90 min hard cap per link (long uncaptioned lectures need it)

PY="${PY:-$(command -v python3 || echo /usr/bin/python3)}"

# launchd gives a minimal PATH; make sure claude + curl + yt-dlp/ffmpeg are reachable.
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG"; }

# --- Single-instance lock --------------------------------------------------
if [ -d "$LOCKDIR" ] && [ -n "$(find "$LOCKDIR" -maxdepth 0 -mmin +120 2>/dev/null)" ]; then
  log "Removing stale lock"
  rmdir "$LOCKDIR" 2>/dev/null
fi
if ! mkdir "$LOCKDIR" 2>/dev/null; then
  exit 0
fi
trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT

# --- Baseline on first run -------------------------------------------------
if [ ! -f "$STATE" ]; then
  date +%s > "$STATE"
  exit 0
fi
LAST="$(cat "$STATE" 2>/dev/null)"
case "$LAST" in
  ''|*[!0-9]*) LAST="$(date +%s)"; printf '%s' "$LAST" > "$STATE" ;;
esac

# --- Run claude once; return 0 only if it actually wrote files -------------
process_one() {
  local url="$1" attempt="$2"
  local marker="$BASE/.marker.$$"
  rm -f "$marker"; touch "$marker"; sleep 1

  local filled="${TEMPLATE//__URL__/$url}"
  if [ "$attempt" -ge 2 ]; then
    filled="${filled}

RETRY NOTICE: a previous attempt for this exact video ended WITHOUT writing any files. Do not repeat that mistake. Run every command in the foreground and block until it finishes (especially transcription). Before you end, verify both the .md note and the .canvas file exist in the vault root."
  fi

  local run_out="$BASE/.run_out.$$"
  # </dev/null: `claude -p` appends piped stdin to its prompt. Without it, the
  # first run swallows every remaining link from the loop's stdin below.
  ( cd "$VAULT" && caffeinate -i perl -e 'alarm shift @ARGV; exec @ARGV' "$TIMEOUT" \
      "$CLAUDE" -p "$filled" --permission-mode bypassPermissions ) </dev/null >"$run_out" 2>&1
  local rc=$?
  cat "$run_out" >>"$LOG"
  # Credentials unreachable (locked Keychain / expired session)? Signal HOLD (2),
  # so the caller re-queues the link instead of consuming it as a failure.
  if grep -qi "internal error occurred (EPERM)\|Not logged in\|Failed to authenticate\|OAuth session expired" "$run_out"; then
    rm -f "$run_out" "$marker"
    return 2
  fi
  rm -f "$run_out"

  # Did it really produce a note? Judge by IDENTITY, not timestamps: look for a
  # note anywhere in the vault that cites this video. That survives notes being
  # filed into subfolders (the old -maxdepth 1 root-only check missed those and
  # reported false failures, causing a wasted retry on nearly every video).
  local created vid
  vid="$(printf '%s' "$url" | grep -oE '(watch\?v=|youtu\.be/|/video/|/embed/)[A-Za-z0-9_-]{6,}' | head -1 | grep -oE '[A-Za-z0-9_-]{6,}$')"
  [ -z "$vid" ] && vid="$url"
  created="$(find "$VAULT" -name '*.md' -not -path '*/.obsidian/*' -exec grep -lF -- "$vid" {} + 2>/dev/null | head -3)"
  # Fallback for notes that don't embed the link: any new file since we started.
  if [ -z "$created" ]; then
    created="$(find "$VAULT" \( -name '*.md' -o -name '*.canvas' \) -not -path '*/.obsidian/*' -newer "$marker" -print 2>/dev/null | head -5)"
  fi
  rm -f "$marker"

  if [ -n "$created" ]; then
    log "  wrote: $(printf '%s' "$created" | sed 's|.*/||' | paste -sd '; ' -)"
    return 0
  fi
  log "  attempt $attempt wrote NO files (claude exit=$rc)"
  return 1
}

# --- Fetch new messages ----------------------------------------------------
RESP="$(curl -s --max-time 30 "https://ntfy.sh/${TOPIC}/json?poll=1&since=${LAST}")" \
  || { log "ntfy curl failed"; exit 1; }

MSGS="$(printf '%s' "$RESP" | "$PY" "$POLLER" "$LAST" "$STATE" 2>>"$LOG")" \
  || { log "ntfy parse failed"; exit 1; }

# Carry over anything held back from an earlier run (e.g. expired login).
CARRIED=""
if [ -s "$PENDING" ]; then
  CARRIED="$(cat "$PENDING")"
fi
MSGS="$(printf '%s\n%s' "$CARRIED" "$MSGS" | grep -vE '^[[:space:]]*$' || true)"

if [ -z "$(printf '%s' "$MSGS" | tr -d '[:space:]')" ]; then
  exit 0
fi

# Auth gate: a run with an expired login burns every queued link through two
# instant failures. Check once, and if it fails hold the links for next time
# instead of consuming them. Only runs when there is actually work to do.
AUTH_OUT="$(perl -e 'alarm 90; exec @ARGV' "$CLAUDE" -p "ok" </dev/null 2>&1)"
if printf '%s' "$AUTH_OUT" | grep -qi "Failed to authenticate\|OAuth session expired\|Invalid API key\|Please run .*login\|Not logged in\|internal error occurred (EPERM)\|EPERM"; then
  printf '%s\n' "$MSGS" > "$PENDING"
  log "CREDENTIALS UNAVAILABLE (expired login or locked Keychain) — holding $(printf '%s\n' "$MSGS" | grep -c .) link(s) in pending.txt. Will retry automatically; if it persists run: claude login"
  curl -s --max-time 15 -H "Content-Type: application/json" \
    -d "{\"topic\":\"${TOPIC}\",\"title\":\"Video notes paused\",\"message\":\"Claude login expired on your Mac. Will retry automatically; if it persists run: claude login\",\"tags\":[\"warning\"]}" \
    "https://ntfy.sh" >/dev/null 2>&1
  exit 0
fi
: > "$PENDING"

TEMPLATE="$(cat "$PROMPT_FILE")"

while IFS= read -r msg; do
  msg="$(printf '%s' "$msg" | tr -d '\r')"
  [ -z "$(printf '%s' "$msg" | tr -d '[:space:]')" ] && continue

  # Shares can be clean URLs or text blobs (Douyin/Xiaohongshu "copy link" text).
  url="$(printf '%s' "$msg" | grep -oE 'https?://[^[:space:]]+' | head -1)"
  if [ -z "$url" ]; then
    log "Skipping message with no URL: $msg"
    continue
  fi

  # Already have a note for this exact link? Skip it. Without this, a re-shared
  # link burns two full runs and gets logged as a bogus failure, because a
  # correct "nothing to do" run writes no new files.
  # Match on the video's stable id, and search the WHOLE vault (notes get filed
  # into subfolders), so re-shares and short/long URL forms both dedupe.
  vid="$(printf '%s' "$url" | grep -oE '(watch\?v=|youtu\.be/|/video/|/embed/)[A-Za-z0-9_-]{6,}' | head -1 | grep -oE '[A-Za-z0-9_-]{6,}$')"
  [ -z "$vid" ] && vid="$url"
  if find "$VAULT" -name '*.md' -not -path '*/.obsidian/*' -exec grep -lF -- "$vid" {} + 2>/dev/null | grep -q .; then
    log "Already have a note for $url (id=$vid) — skipping"
    continue
  fi

  # Keep the lock's mtime fresh so a long multi-link batch is never mistaken
  # for a stale lock by the next launchd invocation.
  touch "$LOCKDIR" 2>/dev/null

  log "Processing: $url"
  process_one "$url" 1; r=$?
  if [ $r -eq 0 ]; then
    log "Done: $url"
  elif [ $r -eq 2 ]; then
    # Credentials unreachable — hold this link AND everything still unprocessed,
    # then stop. Nothing is lost; the next run retries once login works again.
    { printf '%s\n' "$url"; cat; } >> "$PENDING"
    log "CREDENTIALS UNAVAILABLE — held $url (and any remaining links) for a later run. Unlock/login on the Mac; no action needed beyond using it normally."
    break
  else
    log "Retrying once: $url"
    process_one "$url" 2; r=$?
    if [ $r -eq 0 ]; then
      log "Done (2nd attempt): $url"
    elif [ $r -eq 2 ]; then
      { printf '%s\n' "$url"; cat; } >> "$PENDING"
      log "CREDENTIALS UNAVAILABLE — held $url (and any remaining links) for a later run."
      break
    else
      log "FAILED after 2 attempts: $url"
      printf '%s\n' "$url" >> "$FAILED"
    fi
  fi
done <<< "$MSGS"
