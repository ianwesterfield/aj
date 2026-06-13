#!/bin/bash
# =============================================================================
# start-llama-server.sh
# Launch llama.cpp llama-server in a persistent tmux session ("llm").
#
# Defaults target AJ-DeepSeek-R1-Qwen-32B Q4_K_M (18.5 GB, fits 24GB VRAM with
# an 8K context and room for KV cache). Override via env vars.
#
#   MODEL_PATH  - GGUF path (default: Q4_K_M)
#   MODEL_ALIAS - model name surfaced in /v1/models (default: ajr1-32b)
#   PORT        - bind port (default: 8081)
#   CTX         - context window (default: 8192)
#   NGL         - GPU layers (default: 99 = all)
#   HOST_BIND   - bind host (default: 0.0.0.0 so docker containers can reach it)
#
# Usage:
#   bash scripts/start-llama-server.sh             # start in tmux
#   bash scripts/start-llama-server.sh foreground  # run in current shell
# =============================================================================

set -euo pipefail

LLAMACPP_BIN="${LLAMACPP_BIN:-/usr/local/bin/llama-server}"
MODEL_PATH="${MODEL_PATH:-/mnt/c/Models/AJ-DeepSeekR1Qwen32B-v2.1.0/AJ-DeepSeekR1Qwen32B-v2.1.0-Q4_K_M.gguf}"
MODEL_ALIAS="${MODEL_ALIAS:-ajr1-32b}"
PORT="${PORT:-8081}"
CTX="${CTX:-8192}"
NGL="${NGL:-99}"
HOST_BIND="${HOST_BIND:-0.0.0.0}"

LOG="/mnt/c/Code/aj/training/logs/llama_server.log"
mkdir -p "$(dirname "$LOG")"

if [ ! -x "$LLAMACPP_BIN" ]; then
    echo "ERROR: $LLAMACPP_BIN not found. Build first: sudo bash scripts/build_llamacpp.sh" >&2
    exit 1
fi

if [ ! -f "$MODEL_PATH" ]; then
    echo "ERROR: Model not found at $MODEL_PATH" >&2
    exit 1
fi

# WSL2 exposes the GPU through /usr/lib/wsl/lib — must be on LD_LIBRARY_PATH
export LD_LIBRARY_PATH="/usr/lib/wsl/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

CMD=(
    "$LLAMACPP_BIN"
    --model "$MODEL_PATH"
    --alias "$MODEL_ALIAS"
    --host "$HOST_BIND"
    --port "$PORT"
    --ctx-size "$CTX"
    --n-gpu-layers "$NGL"
    --flash-attn on
    --parallel 1
    --metrics
    --log-colors on
    --reasoning-format none
)

if [ "${1:-}" = "foreground" ]; then
    exec "${CMD[@]}"
fi

# Default: launch in tmux session "llm"
if ! command -v tmux >/dev/null 2>&1; then
    echo "ERROR: tmux not installed. Install with: sudo apt-get install -y tmux" >&2
    exit 1
fi

tmux kill-session -t llm 2>/dev/null || true

# Build the quoted command string for tmux. tmux expects a shell string.
# LD_LIBRARY_PATH is embedded directly so the child shell sees the WSL CUDA libs.
printf -v CMD_STR ' %q' "${CMD[@]}"
Wsl_LDPATH="/usr/lib/wsl/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
tmux new-session -d -s llm "bash -c 'export LD_LIBRARY_PATH=${Wsl_LDPATH@Q}; ${CMD_STR# } 2>&1 | tee -a \"$LOG\"'"

sleep 1
tmux ls
echo ""
echo "llama-server starting in tmux session 'llm'"
echo "  Model: $MODEL_PATH"
echo "  Alias: $MODEL_ALIAS"
echo "  URL:   http://localhost:${PORT}/v1/models"
echo "  Log:   $LOG"
echo ""
echo "Attach:   tmux attach -t llm"
echo "Detach:   Ctrl-b d"
echo "Stop:     tmux kill-session -t llm"
