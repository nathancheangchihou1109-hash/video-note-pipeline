# Video → Obsidian Note Pipeline

Share a video link from your phone or Mac. A few minutes later a structured,
bilingual (Chinese + English) **Obsidian knowledge note** and a matching
**Canvas mind map** appear in your vault, with no other steps on your part.

Each morning, the new notes can also be placed in **Gmail drafts**, so Claude
voice mode on your phone can talk you through them like a podcast.

Works with YouTube (with or without captions) and Xiaohongshu. Douyin is
best-effort, because its signed API often blocks downloaders.

## How it works

```mermaid
flowchart LR
    A[iPhone / iPad<br/>Share Sheet shortcut] -->|POST link| N[(ntfy.sh<br/>private topic)]
    B[Mac<br/>vidnote CLI] -->|POST link| N
    B -.->|kick now| W
    L[launchd<br/>every 2 min] --> W[process_queue.sh]
    N -->|poll since last timestamp| W
    W -->|prompt.txt + URL| C[claude -p<br/>headless]
    C -->|captions or<br/>yt-dlp + faster-whisper| T[Transcript]
    T --> C
    C -->|writes| V[(Obsidian vault<br/>.md + .canvas)]
    M[launchd<br/>06:00 daily] --> BR[briefing.sh]
    V --> BR
    BR -->|one draft per new note,<br/>full text, never sent| G[(Gmail drafts)]
    G --> P[Claude voice mode<br/>on phone]
```

1. **Capture.** An iOS Shortcut (Share Sheet) or the `vidnote` command posts the
   link to a private [ntfy.sh](https://ntfy.sh) topic. ntfy is a free pub/sub
   relay, so the phone never needs to reach the Mac directly.
2. **Watch.** A launchd agent runs `process_queue.sh` every 2 minutes. It polls
   the topic for messages newer than the last one it saw.
3. **Generate.** For each link it runs a headless `claude -p` session inside the
   vault, using `prompt.txt` with the URL filled in. Claude fetches captions, or
   downloads the audio with `yt-dlp` and transcribes it with `faster-whisper`,
   then writes the note and the Canvas.
4. **Brief (optional).** At 06:00 `briefing.sh` finds notes that haven't been
   briefed yet and saves each one, verbatim, as a Gmail draft. Nothing is
   summarized twice: the note already is the summary, so voice mode gets the
   full text and you steer how deep it goes.

## Reliability details

The interesting parts are the failure modes this handles:

| Problem | How it's handled |
|---|---|
| `claude` exits 0 without writing anything | Success is judged by **files actually written**, not the exit code. Failures retry once with a stricter notice, then go to `failed-links.txt`. |
| Notes get moved into subfolders | Detection is by **identity**: the video ID is extracted from the URL and searched across the whole vault, never by timestamps or the vault root only. |
| The same link is shared twice | Same identity check: skipped before any work is done. |
| Expired login or locked Keychain | An **auth gate** runs a cheap `claude -p ok` first. On failure, links are held in `pending.txt` and retried later instead of burning through failures. |
| Several links in one batch, only the first processed | `claude -p` appends piped stdin to its prompt, so it was swallowing the loop's remaining links. Every call now gets `</dev/null`. |
| Long uncaptioned lectures | 90-minute cap per link (`perl alarm`), with `caffeinate -i` so the Mac doesn't sleep mid-transcription. |
| Overlapping runs | `mkdir` lock with stale-lock cleanup, refreshed during long batches. |
| Background job can't see the vault | macOS privacy (TCC) blocks launchd jobs from `~/Desktop`, `~/Documents` and `~/Downloads`. Keep the vault elsewhere. |
| Briefing draft is truncated or paraphrased | A second `claude -p` reads the draft back and checks that it contains the note's middle line and ends with its last line. Only then is the note marked as briefed. |

## Requirements

- macOS (uses launchd, `caffeinate`, `pbpaste`, BSD `stat`)
- [Claude Code](https://claude.com/claude-code) CLI, logged in (`claude login`)
- `yt-dlp`, `ffmpeg`, and the `faster-whisper` Python package
- Python 3 (standard library only, for `ntfy_poll.py`)
- Optional, for the morning briefing: the Gmail connector enabled for Claude

## Install

```bash
git clone https://github.com/<you>/video-note-pipeline.git
cd video-note-pipeline

# 1. Install the scripts
mkdir -p ~/.claude/video-notes ~/.local/bin
cp pipeline/* ~/.claude/video-notes/
cp bin/vidnote bin/briefing ~/.local/bin/
chmod +x ~/.claude/video-notes/*.sh ~/.claude/video-notes/ntfy_poll.py ~/.local/bin/vidnote ~/.local/bin/briefing

# 2. Personal settings: set VAULT and a random TOPIC
cp config.example.sh ~/.claude/video-notes/config.sh
open -e ~/.claude/video-notes/config.sh

# 3. Background agents
for p in launchd/*.plist; do
  sed "s#__HOME__#$HOME#g" "$p" > ~/Library/LaunchAgents/"$(basename "$p")"
  launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/"$(basename "$p")"
done
```

The first watcher run only records a starting timestamp. Links shared after
that are processed.

### iOS Shortcut

Create a Shortcut that shows in the Share Sheet (accepts URLs and text):

1. **Get URLs from** Shortcut Input
2. **Get Contents of URL** `https://ntfy.sh`, Method **POST**, Request Body
   **JSON**: `topic` = your topic, `message` = the URL from step 1

## Usage

```bash
vidnote "https://youtu.be/VIDEO_ID"   # or with no argument, uses the clipboard
```

```bash
briefing --dry-run   # list notes that would go into the next briefing
```

```bash
briefing --seed      # mark everything already in the vault as briefed
```

```bash
briefing             # create the drafts now
```

In the morning, open Claude voice mode on your phone and say something like:
*"Open my Morning Briefing drafts. Go through each one section by section, in full
detail, and wait for me to say 'next'."*

Logs go to `~/.claude/video-notes/watcher.log` and `briefing.log`.

## Customizing

Edit `prompt.txt` to change the note format, language, or where files are saved.
`__URL__` is replaced with the shared link. The "unattended job" rules in it
matter: without them, a headless run may start transcription in the background
and exit before anything is written.

## Security notes

- Anyone who knows your ntfy topic can queue jobs on your Mac. Use a long random
  topic and keep `config.sh` out of version control (it is gitignored).
- The watcher runs Claude with `--permission-mode bypassPermissions`, because no
  one is there to approve prompts. Only run it on a machine and vault you are
  comfortable with that.
- Briefing drafts are only created, never sent.
