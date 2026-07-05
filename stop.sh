#!/usr/bin/env bash
tmux kill-session -t signal-bot 2>/dev/null && echo "Session 'signal-bot' stopped." || echo "Session 'signal-bot' not found."
