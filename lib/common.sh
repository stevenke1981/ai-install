#!/usr/bin/env bash
# ================================================================
# lib/common.sh — 宇宙主腦 共用函數庫
# 所有腳本以 source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh" 載入
# ================================================================

# ── 顏色 ────────────────────────────────────────────────────────
RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
CYAN='\033[1;36m'
BLUE='\033[1;34m'
BOLD='\033[1m'
NC='\033[0m'

# ── 日誌函數 ─────────────────────────────────────────────────────
ok()   { echo -e "  ${GREEN}✅ $*${NC}"; }
warn() { echo -e "  ${YELLOW}⚠️  $*${NC}"; }
err()  { echo -e "${RED}❌ $*${NC}"; exit 1; }
hdr()  { echo -e "\n${CYAN}$*${NC}"; }
info() { echo -e "  ${BLUE}ℹ️  $*${NC}"; }
new()  { echo -e "  ${RED}🆕 $*${NC}"; }
bold() { echo -e "  ${BOLD}$*${NC}"; }

# ── 必要工具檢查 ─────────────────────────────────────────────────
require_cmds() {
    for cmd in "$@"; do
        command -v "$cmd" &>/dev/null || err "缺少工具：$cmd（sudo apt install -y $cmd）"
    done
}

# ── 目錄路徑（可由環境變數覆蓋）────────────────────────────────
: "${AI_BASE:=$HOME}"
: "${MODEL_DIR:=$AI_BASE/models}"       # 所有工具共用模型目錄
: "${LLAMA_DIR:=$AI_BASE/llama.cpp}"
: "${SD_DIR:=$AI_BASE/sd-cpp}"
: "${COMFY_DIR:=$AI_BASE/ComfyUI}"
: "${TQ_DIR:=$AI_BASE/llama-cpp-tq}"
: "${HFENV:=$AI_BASE/.hf-venv}"

# ── 共用子目錄（依類型分類，節省磁碟空間）──────────────────────
MODEL_LLAMA_DIR="$MODEL_DIR/llama"      # GGUF 語言模型
MODEL_SD_DIR="$MODEL_DIR/sd"           # Stable Diffusion 模型
MODEL_COMFY_DIR="$MODEL_DIR/comfyui"   # ComfyUI 模型（symlink 指向上方）

# ── GPU 偵測 ─────────────────────────────────────────────────────
detect_gpu() {
    if command -v nvidia-smi &>/dev/null && nvidia-smi &>/dev/null; then
        GPU_TYPE="nvidia"
        GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1 || echo "Unknown")
        GPU_VRAM=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1 || echo "0")
        ok "偵測到 NVIDIA GPU: $GPU_NAME (${GPU_VRAM}MiB)"
    elif command -v rocminfo &>/dev/null && rocminfo &>/dev/null 2>&1; then
        GPU_TYPE="amd"
        GPU_NAME="AMD ROCm GPU"
        GPU_VRAM=0
        ok "偵測到 AMD ROCm GPU"
    else
        GPU_TYPE="cpu"
        GPU_NAME="CPU only"
        GPU_VRAM=0
        warn "未偵測到 GPU，使用 CPU 模式"
    fi
    export GPU_TYPE GPU_NAME GPU_VRAM
}

# ── 互動式選擇（自動 / 手動）────────────────────────────────────
# 用法：choose_mode "問題" "auto說明" "manual說明" → $INSTALL_MODE
choose_mode() {
    local question="${1:-選擇安裝模式}"
    local auto_desc="${2:-自動（預設推薦設定）}"
    local manual_desc="${3:-手動（逐步選擇每個選項）}"
    echo -e "\n${CYAN}${question}${NC}"
    echo "  1) ${auto_desc}"
    echo "  2) ${manual_desc}"
    read -r -p "選擇 [1/2，預設 1]：" _mode
    case "${_mode:-1}" in
        2) INSTALL_MODE="manual" ;;
        *) INSTALL_MODE="auto"   ;;
    esac
    export INSTALL_MODE
}

# ── 模型目錄初始化 ───────────────────────────────────────────────
init_model_dirs() {
    mkdir -p "$MODEL_DIR" "$MODEL_LLAMA_DIR" "$MODEL_SD_DIR" "$MODEL_COMFY_DIR"
    ok "模型目錄：$MODEL_DIR"
}

# ── 版本比較 ─────────────────────────────────────────────────────
version_gt() { test "$(printf '%s\n' "$@" | sort -V | head -n 1)" != "$1"; }
