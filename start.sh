#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
echo "Starting signal-bot..."
tmux new -d -s signal-bot "$SCRIPT_DIR/signal-bot.sh"
echo "Session 'signal-bot' started."
echo "  Watch: tmux attach -t signal-bot"
echo "  Stop:  $SCRIPT_DIR/stop.sh"
