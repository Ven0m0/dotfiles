#!/usr/bin/env bash

export VSCODE_PORTABLE="$HOME/.local/vscodium" && mkdir -p "$VSCODE_PORTABLE"
export VSCODE_CLI_DATA_DIR="$HOME/.local/vscodium/cli" && mkdir -p "$VSCODE_CLI_DATA_DIR"

exec /usr/bin/codium "$@"
