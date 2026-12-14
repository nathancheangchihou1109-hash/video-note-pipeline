# config.sh — your personal settings. Copy this file to config.sh in the install
# folder (default ~/.claude/video-notes/) and fill it in. config.sh is gitignored:
# never commit it, because anyone who knows your topic can queue jobs on your Mac.

# Absolute path to your Obsidian vault. Keep it OUTSIDE ~/Desktop, ~/Documents and
# ~/Downloads: macOS privacy rules block launchd background jobs from reading those.
VAULT="$HOME/Obsidian/My Vault"

# Your private ntfy.sh topic. Treat it like a password. Generate one with:
#   echo "vidnote-$(openssl rand -hex 8)"
TOPIC="vidnote-REPLACE_WITH_RANDOM_HEX"
