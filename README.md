# signal-cli-fun
Scripts for letting a local LLM chat with your friends on Signal. 

# Requirements

- Friends
- Signal-cli
- TMUX
- LM Studio with the LLM server enabled
- Linux+bash

# Instructions

1. Install TMUX, signal-cli and link it to your phone account using "signal-cli link"
2. It will then be running in the background.
3. Ensure LLM studio is running a model and copy it's name into the top of the signal-bot.sh script along with a safe list of numbers it can talk to.
4. Run the daemon with ./start.sh
5. If you want to monitor its conversations you can use ./watch.sh
6. ./stop.sh will end

# Disclaimer

This was made for fun and is by no means a final or polished script
