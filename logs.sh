#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
tail -f "$SCRIPT_DIR/signal-bot.log"
