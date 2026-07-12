# signal-bot personal configuration — EXAMPLE FILE.
# Copy this to config.sh (gitignored, never committed) and fill in your own
# real values. signal-bot.sh refuses to start without a config.sh present.

# Your Signal account's phone number, in international format (this is the
# number signal-cli is registered/linked under).
ACCOUNT="+15555550100"

# LM Studio model identifier to request — must match a model you have loaded
# there (check LM Studio's "model" field in its API/server tab).
LLM_MODEL="qwen/qwen3.6-35b-a3b"

# Only reply to these sender identifiers (whitelist), mapped to friendly names
# used in logs and conversation history. Keys are either a phone number
# (+countrycode...) or a Signal UUID — signal-cli reports one or the other
# depending on the contact, you'll see which in inbox/raw_*.txt once a message
# comes in. The "$ACCOUNT" entry is required for self-chat (Note to Self)
# support — it lets the bot recognize and reply to your own messages to
# yourself.
declare -A ALLOWED_CONTACTS=(
  ["+15555550101"]="Alice"
  ["11111111-2222-3333-4444-555555555555"]="Bob"
  ["$ACCOUNT"]="You"
)

# Groups the bot is allowed to participate in (whitelist), mapped to friendly
# names for logging. A group's ID only appears once someone has posted in it —
# create the group, send a message, then grab the ID from the "Group info:"
# block in the newest inbox/raw_*.txt file and add it here.
declare -A ALLOWED_GROUPS=(
  ["ExampleBase64GroupId1234567890abcdefghijkl="]="Example Group"
)
