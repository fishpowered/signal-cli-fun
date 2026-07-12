#!/usr/bin/env bash
# signal-bot.sh — Read Signal messages and reply via lmstudio
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ── config ─────────────────────────────────────────────────────────────────
# Personal details (your phone number, contacts, group IDs) live in a
# gitignored config.sh so they never end up in version control — see
# config.example.sh for the format and copy it to get started.
CONFIG_FILE="$SCRIPT_DIR/config.sh"
if [ ! -f "$CONFIG_FILE" ]; then
  echo "signal-bot: missing config.sh" >&2
  echo "  Copy config.example.sh to config.sh and fill in your own phone number," >&2
  echo "  contacts, and group IDs, then run this again." >&2
  exit 1
fi
# Defines ACCOUNT, SENDER_NAMES, GROUP_NAMES — see config.example.sh
source "$CONFIG_FILE"

ALLOWED_SENDERS=("${!SENDER_NAMES[@]}")
ALLOWED_GROUPS=("${!GROUP_NAMES[@]}")

# The bot never replies to every group message — with several people talking
# that would be way too chatty. Instead, each qualifying message from a
# whitelisted sender in a whitelisted group has a GROUP_REPLY_CHANCE% chance
# of getting a reply, with at least GROUP_REPLY_COOLDOWN_SECONDS between the
# bot's own replies in that group so it doesn't reply back-to-back.
GROUP_REPLY_CHANCE=70
GROUP_REPLY_COOLDOWN_SECONDS=300
declare -A LAST_GROUP_REPLY_TS=()

# Marker prepended to every message the bot sends to itself (Note to Self).
# Signal echoes our own outgoing self-chat messages back through `receive`
# just like a real incoming message — without this marker the bot would see
# its own reply next poll and reply to itself forever.
SELF_ECHO_PREFIX="🤖"

# When true, the bot proactively messages any whitelisted 1:1 sender it has no
# history with yet on startup.
ENABLE_OPENERS=true

LOG_FILE="$SCRIPT_DIR/signal-bot.log"
INBOX="$SCRIPT_DIR/inbox"
HISTORY_DIR="$SCRIPT_DIR/history"
CHARACTER_FILE="$SCRIPT_DIR/character_profile.md"
LMSTUDIO_URL="http://localhost:1234/v1/chat/completions"
# LLM_MODEL is set in config.sh; fall back to this default if an older
# config.sh (from before this was configurable) doesn't define it.
LLM_MODEL="${LLM_MODEL:-qwen/qwen3.6-35b-a3b}"

# Your bot's persona lives in a gitignored character_profile.md so it's not
# forced into version control — see character_profile.example.md for a
# template and copy it to get started.
if [ ! -f "$CHARACTER_FILE" ]; then
  echo "signal-bot: missing character_profile.md" >&2
  echo "  See character_profile.example.md for a template describing your bot's" >&2
  echo "  persona, copy it to character_profile.md, and fill it in." >&2
  exit 1
fi

# ── helpers ────────────────────────────────────────────────────────────────
# Single logging function — everything goes through here so the log file and
# the live tmux view (watch.sh) always show the exact same, human-readable output.
log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" | tee -a "$LOG_FILE"; }

# Friendly name for a sender id (falls back to the raw id if unknown)
display_name() {
  local id="$1"
  echo "${SENDER_NAMES[$id]:-$id}"
}

# Friendly name for a group id (falls back to the raw id if unknown)
group_display_name() {
  local id="$1"
  echo "${GROUP_NAMES[$id]:-$id}"
}

log "Initializing..."
mkdir -p "$INBOX" "$HISTORY_DIR"
log "Inbox ready: $INBOX"

# Extract body text from a top-level (unindented) "Body:" field — this is how
# a normal incoming message from another person shows up.
extract_body() {
  local receipt="$1"
  local body
  # Non-text envelopes (reactions, typing indicators, receipts) have no
  # Body: field, which makes grep exit 1 with no match — guard with `|| true`
  # so that doesn't propagate through this assignment and trip `set -e`.
  body=$(echo "$receipt" | sed -n '/^Body:/,/^With profile key/p' | grep '^Body:' | sed 's/^Body: //' || true)
  echo "$body"
}

# Note-to-Self replies (typed on your own phone) arrive as a nested, indented
# "Received sync sent message" block addressed "To: ... $ACCOUNT" rather than a
# top-level Envelope Body — this pulls the body out of that nested section, but
# only when you're the sole recipient (i.e. an actual self-note, not you
# messaging someone else, which would list their name/number instead).
extract_self_note_body() {
  local block="$1"
  echo "$block" | grep -q "Received sync sent message" || { echo ""; return; }
  echo "$block" | grep -qP "^\s*To:.*\Q$ACCOUNT\E" || { echo ""; return; }
  # A self-sync with no Body: (e.g. a reaction to a past message) makes grep
  # exit 1 with no match — guard with `|| true` so that doesn't propagate and
  # trip `set -e`, same issue as extract_body above.
  echo "$block" | sed -n '/^\s*Body:/,/^\s*With profile key/p' | grep -oP '^\s*Body:\s*\K.*' | head -1 || true
}

# A message you type directly into a group (from your phone) arrives as a
# nested, indented "Received sync sent message" block just like a self-note,
# but addressed to the other group members rather than "To: $ACCOUNT" — so
# extract_self_note_body's To-check would wrongly reject it. This pulls the
# body out of that same nested section for the group case instead, gated on
# Group info: being present rather than a self-addressed To:.
extract_group_self_body() {
  local block="$1"
  echo "$block" | grep -q "Received sync sent message" || { echo ""; return; }
  echo "$block" | grep -qP '^\s*Group [Ii]nfo:' || { echo ""; return; }
  echo "$block" | sed -n '/^\s*Body:/,/^\s*With profile key/p' | grep -oP '^\s*Body:\s*\K.*' | head -1 || true
}

# Extract sender identifier (phone number or UUID) from a single envelope block
extract_sender() {
  local block="$1"
  echo "$block" | grep "Envelope from:" | grep -oP '”\s+\K\S+(?=\s+\(device)' | head -1
}

# Extract the group ID from a "Group info:"/"Group Info:" block within an
# envelope, if present. Empty output means this envelope is a 1:1 message.
extract_group_id() {
  local block="$1"
  echo "$block" | grep -qP '^\s*Group [Ii]nfo:' || { echo ""; return; }
  # Guard with `|| true`: if the Id: line were ever missing, grep -oP would
  # exit 1 with no match, which (called via a plain GROUP_ID=$(...)
  # assignment) would trip `set -e` — same footgun as extract_body above.
  echo "$block" | grep -oP '^\s*Id:\s*\K\S+' | head -1 || true
}

# Split a raw signal-cli receipt into one chunk per envelope (blank-line separated),
# so multiple messages/senders in one poll cycle never get their bodies mixed up.
# (Pure bash, not awk — mawk's printf doesn't emit real NUL bytes for "\0".)
split_envelopes() {
  local receipt="$1"
  local block=""
  local line
  while IFS= read -r line; do
    if [ -z "$line" ]; then
      [ -n "$block" ] && printf '%s\0' "$block"
      block=""
    else
      block="${block:+$block$'\n'}$line"
    fi
  done <<< "$receipt"
  [ -n "$block" ] && printf '%s\0' "$block"
}

# Send reply via signal-cli. Never lets a failed send kill the bot process.
send_reply() {
  local recipient="$1"
  local message="$2"
  local name rc send_output wire_message
  name=$(display_name "$recipient")

  # Tag self-chat messages so we can recognize and ignore our own echo on the next poll
  if [ "$recipient" = "$ACCOUNT" ]; then
    wire_message="$SELF_ECHO_PREFIX $message"
  else
    wire_message="$message"
  fi

  send_output=$(signal-cli -a "$ACCOUNT" send -m "$wire_message" "$recipient" 2>&1)
  rc=$?

  if [ "$rc" -ne 0 ]; then
    log "SEND FAILED → $name: $send_output"
    return 1
  fi
  log "Sent → $name: $message"
}

# Send a reply into a group via signal-cli (-g instead of a recipient id).
# No self-echo marker: unlike self-chat (Note to Self, which Signal syncs back
# to every linked device including the sender), a normal group send is only
# synced to *other* devices, never back to the one that sent it — confirmed
# empirically, none of the bot's own group replies ever reappear through
# `receive`. So there's no risk of the bot mistaking its own group reply for a
# new message and no need to visually mark it as bot-authored.
send_group_reply() {
  local group_id="$1"
  local message="$2"
  local name rc send_output
  name=$(group_display_name "$group_id")

  send_output=$(signal-cli -a "$ACCOUNT" send -m "$message" -g "$group_id" 2>&1)
  rc=$?

  if [ "$rc" -ne 0 ]; then
    log "SEND FAILED → $name (group): $send_output"
    return 1
  fi
  log "Sent → $name (group): $message"
}

# Get conversation history file for a 1:1 sender
get_history_file() {
  local sender="$1"
  echo "$HISTORY_DIR/history_${sender}.txt"
}

# Get conversation history file for a group. Group IDs are base64 and contain
# characters (/, +, =) that are unsafe in filenames, so sanitize first.
get_group_history_file() {
  local group_id="$1"
  local safe
  safe=$(echo "$group_id" | tr -c 'A-Za-z0-9_-' '_')
  echo "$HISTORY_DIR/history_group_${safe}.txt"
}

# Load conversation history from a history file (last 20 exchanges)
load_history() {
  local history_file="$1"

  if [ -f "$history_file" ]; then
    # Last 20 exchanges (40 lines: user+assistant pairs)
    tail -80 "$history_file"
  else
    echo ""
  fi
}

# Append a conversation exchange to a history file
save_exchange() {
  local history_file="$1"
  local user_msg="$2"
  local assistant_msg="$3"

  echo "USER: $user_msg" >> "$history_file"
  echo "ASSISTANT: $assistant_msg" >> "$history_file"
}

# Append a single incoming message with no reply attached — used for group
# messages the bot decides not to chime in on, so it still has the full
# thread for context whenever it does reply later.
save_incoming() {
  local history_file="$1"
  local user_msg="$2"

  echo "USER: $user_msg" >> "$history_file"
}

# Load the character personality file as the system prompt
load_system_prompt() {
  local character
  character=$(cat "$CHARACTER_FILE")

  cat <<EOF
$character

---
You are chatting with someone over Signal, fully in character as the persona above.
Be natural and stay in character. Keep replies short (1-2 sentences max).
Respond in the same language as the sender.
EOF
}

# Build messages array JSON (as a JSON array) from history + current message
build_messages_json() {
  local system_prompt="$1"
  local history="$2"
  local current_user="$3"

  jq -n --arg system "$system_prompt" '[{"role": "system", "content": $system}]' | \
  {
    local messages
    messages=$(cat)

    if [ -n "$history" ]; then
      while IFS= read -r line; do
        if [[ "$line" == USER:* ]]; then
          local content="${line#USER: }"
          messages=$(echo "$messages" | jq --arg content "$content" '. + [{"role": "user", "content": $content}]')
        elif [[ "$line" == ASSISTANT:* ]]; then
          local content="${line#ASSISTANT: }"
          messages=$(echo "$messages" | jq --arg content "$content" '. + [{"role": "assistant", "content": $content}]')
        fi
      done <<< "$history"
    fi

    messages=$(echo "$messages" | jq --arg content "$current_user" '. + [{"role": "user", "content": $content}]')
    echo "$messages"
  }
}

# Call lmstudio API
call_lmstudio() {
  local messages_json="$1"

  local response
  response=$(jq -n --arg model "$LLM_MODEL" --argjson messages "$messages_json" \
    '{"model": $model, "messages": $messages}' | \
    curl -s --max-time 300 "$LMSTUDIO_URL" \
      -H "Content-Type: application/json" \
      -d @-) || true

  echo "$response"
}

# Extract reply text from lmstudio JSON response
extract_reply() {
  local json="$1"
  echo "$json" | python3 -c "import sys, json; data=json.load(sys.stdin); print(data['choices'][0]['message']['content'])" 2>/dev/null || echo ""
}

# Send an opening message to a sender we've never talked to before
initiate_conversation() {
  local sender="$1"
  local name history_file
  name=$(display_name "$sender")
  history_file=$(get_history_file "$sender")
  log "No history with $name — sending opening message..."

  local system_prompt
  system_prompt=$(load_system_prompt)

  local opener_instruction="You haven't spoken to this person yet. Send a short, natural opening message to start the conversation, in character. Keep it 1-2 sentences."
  local messages_json
  messages_json=$(jq -n --arg system "$system_prompt" --arg user "$opener_instruction" \
    '[{"role": "system", "content": $system}, {"role": "user", "content": $user}]')

  local response
  response=$(call_lmstudio "$messages_json")

  local reply
  reply=$(extract_reply "$response")

  if [ -n "$reply" ]; then
    if send_reply "$sender" "$reply"; then
      save_exchange "$history_file" "$opener_instruction" "$reply"
    fi
  else
    log "Could not generate an opener for $name (empty LLM response)"
  fi
}

# ── main loop ──────────────────────────────────────────────────────────────

log "=== signal-bot starting (polling every 45s) ==="

# On startup, kick off a conversation with any allowed sender we have no history with
if [ "$ENABLE_OPENERS" = true ]; then
  for sender in "${ALLOWED_SENDERS[@]}"; do
    history_file=$(get_history_file "$sender")
    if [ ! -f "$history_file" ]; then
      initiate_conversation "$sender"
    else
      log "History exists for $(display_name "$sender"), skipping opener."
    fi
  done
else
  log "Openers disabled (ENABLE_OPENERS=false), skipping startup greetings."
fi

while true; do
  RECEIPT=$(signal-cli -a "$ACCOUNT" receive 2>&1)

  if ! echo "$RECEIPT" | grep -q "Envelope from:"; then
    log "Polled: no new messages"
  else
    # Always keep the raw receipt on disk, even if we fail to parse it below —
    # once signal-cli hands us a message it's gone from the server, so this is
    # the only remaining copy if our parsing misses something.
    raw_file="$INBOX/raw_$(date +%s).txt"
    echo "$RECEIPT" > "$raw_file" 2>/dev/null || true
    log "Polled: got a receipt → $raw_file"

    # Process each envelope on its own, so simultaneous messages from
    # different people (or self-chat + a real message) never get their
    # sender/body mixed up.
    while IFS= read -r -d '' block; do
      echo "$block" | grep -q "Envelope from:" || continue

      raw=$(extract_sender "$block")
      [ -z "$raw" ] && continue

      sender="$raw"
      NAME=$(display_name "$sender")

      # Group messages carry a "Group info:" block. A message in a whitelisted
      # group is allowed through from ANY member of that group — the 1:1
      # sender whitelist below only gates direct messages, otherwise
      # whitelisting a group would be pointless if every member also had to
      # be individually whitelisted.
      GROUP_ID=$(extract_group_id "$block")
      if [ -n "$GROUP_ID" ]; then
        group_matched=0
        for allowed_group in "${ALLOWED_GROUPS[@]}"; do
          [ "$GROUP_ID" = "$allowed_group" ] && { group_matched=1; break; }
        done

        if [ "$group_matched" -eq 0 ]; then
          log "Ignored group message from $NAME (group not whitelisted: $GROUP_ID)"
          continue
        fi
      else
        matched=0
        for allowed in "${ALLOWED_SENDERS[@]}"; do
          [ "$raw" = "$allowed" ] && { matched=1; break; }
        done

        if [ "$matched" -eq 0 ]; then
          log "Ignored message from non-whitelisted contact: $raw"
          continue
        fi
      fi

      if [ -n "$GROUP_ID" ] && [ "$sender" = "$ACCOUNT" ]; then
        # A message you typed directly into the whitelisted group — treat it
        # like any other group participant's message so the group history is
        # complete, not just what Oona/Ale said.
        BODY=$(extract_group_self_body "$block")
      elif [ "$sender" = "$ACCOUNT" ]; then
        # Self-chat: only a genuine Note-to-Self (sync-sent, addressed to
        # yourself) counts. A sync-sent message you sent to someone else, or a
        # bare read-receipt/typing sync with no note content, is not a message
        # for the bot to act on.
        BODY=$(extract_self_note_body "$block")
      else
        BODY=$(extract_body "$block")
      fi

      [ -z "$BODY" ] && continue

      # If this is our own self-chat echo coming back through receive, skip it —
      # otherwise the bot would see its own reply and reply to itself forever.
      if [ "$sender" = "$ACCOUNT" ] && [[ "$BODY" == "$SELF_ECHO_PREFIX"* ]]; then
        continue
      fi

      msg_file="$INBOX/msg_$(date +%s)_${sender}.txt"
      echo "$block" > "$msg_file" 2>/dev/null || true

      log "Message from $NAME: $BODY"

      SYSTEM_PROMPT=$(load_system_prompt)
      USER_MESSAGE="Message from $NAME: $BODY"

      if [ -n "$GROUP_ID" ]; then
        GROUP_LABEL=$(group_display_name "$GROUP_ID")
        HISTORY_FILE=$(get_group_history_file "$GROUP_ID")

        now_ts=$(date +%s)
        last_ts="${LAST_GROUP_REPLY_TS[$GROUP_ID]:-0}"

        cooldown_ok=0
        if [ "$(( now_ts - last_ts ))" -ge "$GROUP_REPLY_COOLDOWN_SECONDS" ]; then
          cooldown_ok=1
        fi

        should_reply=0
        if [ "$cooldown_ok" -eq 1 ] && [ "$(( RANDOM % 100 ))" -lt "$GROUP_REPLY_CHANCE" ]; then
          should_reply=1
        fi

        if [ "$should_reply" -eq 0 ]; then
          log "Not chiming in to $GROUP_LABEL this time"
          save_incoming "$HISTORY_FILE" "$USER_MESSAGE"
          continue
        fi

        HISTORY=$(load_history "$HISTORY_FILE")
        MESSAGES_JSON=$(build_messages_json "$SYSTEM_PROMPT" "$HISTORY" "$USER_MESSAGE")

        RESPONSE=$(call_lmstudio "$MESSAGES_JSON")
        REPLY=$(extract_reply "$RESPONSE")

        if [ -n "$REPLY" ]; then
          if send_group_reply "$GROUP_ID" "$REPLY"; then
            save_exchange "$HISTORY_FILE" "$USER_MESSAGE" "$REPLY"
            LAST_GROUP_REPLY_TS[$GROUP_ID]=$now_ts
          fi
        else
          log "LLM gave an empty reply for $GROUP_LABEL, not sending anything"
        fi

        continue
      fi

      HISTORY_FILE=$(get_history_file "$sender")
      HISTORY=$(load_history "$HISTORY_FILE")
      MESSAGES_JSON=$(build_messages_json "$SYSTEM_PROMPT" "$HISTORY" "$USER_MESSAGE")

      RESPONSE=$(call_lmstudio "$MESSAGES_JSON")
      REPLY=$(extract_reply "$RESPONSE")

      if [ -n "$REPLY" ]; then
        if send_reply "$sender" "$REPLY"; then
          save_exchange "$HISTORY_FILE" "$USER_MESSAGE" "$REPLY"
        fi
      else
        log "LLM gave an empty reply for $NAME, not sending anything"
      fi
    done < <(split_envelopes "$RECEIPT")
  fi

  sleep 45
done
