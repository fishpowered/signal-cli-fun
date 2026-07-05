#!/usr/bin/env bash
tmux has-session -t signal-bot 2>/dev/null && echo "Session 'signal-bot' is running." || echo "Session 'signal-bot' is not running."
