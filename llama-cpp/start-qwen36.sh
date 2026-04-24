#!/usr/bin/env bash
n# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ────────────────────────────────────────────────────────────────────────────
# start-qwen36.sh  v1.0  (2026-04-24)
# Qwen3.6 全模型（27B · 35B-A3B · 官方 + 未審查）— 下載、部署、啟動
# 官方參考：https://unsloth.ai/docs/models/qwen3.6#llama.cpp-guides
# ────────────────────────────────────────────────────────────────────────────
# 架構筆記
#   Qwen3.6-27B      → Dense Transformer（所有層均為標準 attention+FFN）
#   Qwen3.6-35B-A3B  → 混合 DeltaNet線性Attention + 全局Attention + MoE Expert
#                        40 層，比例 3:1（3×DeltaNet-MoE + 1×Attention-MoE）
#                        35B 總參數，~3B 活躍（每次 forward pass 激活 8 expert）
#
# 思考模式控制（Hybrid Thinking）
#   啟用：--reasoning on
#   停用：--reasoning off
#   ⚠️  不能用 --system-prompt /no_think（對 Qwen3.6 無效）
#
# ⚠️  CUDA 13.2 已知輸出亂碼，請用 12.x 版！NVIDIA 修復中
# ⚠️  Qwen3.6 不支援 Ollama（Vision mmproj 獨立，Ollama 無法處理）
# ⚠️  Context 過低可能導致亂碼；思考模式建議至少 32768
# ────────────────────────────────────────────────────────────────────────────

# ─── 0. 設定區 ─────────────────────────────────────────────────────────────
SCRIPT_VERSION="v1.9"
SCRIPT_DATE="2026-04-24"
: "${MODEL_DIR:=$HOME/models}"
MODELS_DIR="$MODEL_DIR"
: "${LLAMA_DIR:=$HOME/llama.cpp}"
LLAMA_SERVER="$LLAMA_DIR/llama-server"
RUN_SCRIPT="$HOME/run-qwen36.sh"
HFENV="$HOME/.hf-venv"                        # uv 虛擬環境路徑（hf_transfer 加速用）
HFCLI=""                                      # 執行時由 fn_check_hf 設定

# ─── 1. 色彩 / 輸出工具 ────────────────────────────────────────────────────
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
ok()   { echo -e "  ${GREEN}✅ $*${NC}"; }
err()  { echo -e "  ${RED}❌ $*${NC}"; }
warn() { echo -e "  ${YELLOW}⚠️  $*${NC}"; }
info() { echo -e "  ${CYAN}ℹ️  $*${NC}"; }
hdr()  { echo -e "\n${BOLD}${CYAN}$*${NC}"; }

# ─── 2. 硬體偵測 ───────────────────────────────────────────────────────────
fn_detect_hw() {
    GPU_VRAM_MB=0; GPU_NAME="（無 GPU）"; GPU_VENDOR="none"; CUDA_VER=""

    if command -v nvidia-smi &>/dev/null; then
        GPU_VENDOR="nvidia"
        GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1 || echo "NVIDIA GPU")
        GPU_VRAM_MB=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1 || echo "0")
        CUDA_VER=$(nvcc --version 2>/dev/null | grep -oP 'V\K[0-9]+\.[0-9]+' | head -1 || echo "")
    elif command -v rocm-smi &>/dev/null; then
        GPU_VENDOR="amd"
        GPU_NAME=$(rocm-smi --showproductname 2>/dev/null | grep -i "gpu" | head -1 | awk '{print $NF}' || echo "AMD GPU")
        GPU_VRAM_MB=8192
    fi

    RAM_MB=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo "16384")
    CPU_THREADS=$(nproc 2>/dev/null || echo "8")

    if [[ "$CUDA_VER" == "13.2"* ]]; then
        warn "CUDA 13.2 偵測！此版本會導致 Qwen3.6 輸出亂碼，強烈建議降級至 12.x"
    fi
}

# ─── 3. NGL 計算（VRAM < 模型大小時自動分層）─────────────────────────────
fn_calc_ngl() {
    local model_path="$1"
    local total_layers="${2:-40}"
    SUGGEST_NGL=99
    MOE_EXTRA_FLAGS=""
    IS_MOE=0

    local bn; bn=$(basename "$model_path")
    [[ "$bn" =~ -A[0-9]+B|-MoE-|[Mm]o[Ee] ]] && IS_MOE=1

    local model_size_mb=0
    [ -f "$model_path" ] && \
        model_size_mb=$(( $(stat -c%s "$model_path" 2>/dev/null || echo 0) / 1024 / 1024 ))

    local usable_mb=$(( GPU_VRAM_MB * 82 / 100 ))

    if [ "$IS_MOE" -eq 1 ]; then
        MOE_EXTRA_FLAGS="-ot ffn_exps=CPU"
        if [ "$model_size_mb" -gt 0 ] && (( model_size_mb > usable_mb )); then
            SUGGEST_NGL=$(( usable_mb * total_layers / model_size_mb ))
            [ "$SUGGEST_NGL" -lt 1 ] && SUGGEST_NGL=1
            warn "VRAM ${usable_mb}MB < 模型 ${model_size_mb}MB → NGL+Expert 分層：-ngl $SUGGEST_NGL -ot ffn_exps=CPU"
        else
            SUGGEST_NGL=99
        fi
    elif [ "${GPU_VRAM_MB:-0}" -gt 0 ] && [ "$model_size_mb" -gt 0 ]; then
        if (( usable_mb >= model_size_mb )); then
            SUGGEST_NGL=99
        else
            SUGGEST_NGL=$(( usable_mb * total_layers / model_size_mb ))
            [ "$SUGGEST_NGL" -lt 1 ] && SUGGEST_NGL=1
            warn "VRAM ${usable_mb}MB < 模型 ${model_size_mb}MB → 建議 -ngl $SUGGEST_NGL（CPU+GPU 分層）"
        fi
    fi
}

# ─── 4. hf CLI 安裝（新版，取代廢棄的 huggingface-cli）────────────────────
fn_ensure_uv() {
    if ! command -v uv &>/dev/null; then
        info "安裝 uv（Python 環境管理工具）..."
        curl -LsSf https://astral.sh/uv/install.sh | sh
        export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
        source "$HOME/.local/bin/env" 2>/dev/null || true
        command -v uv &>/dev/null || {
            err "uv 安裝失敗，請手動：curl -LsSf https://astral.sh/uv/install.sh | sh"
            return 1
        }
        ok "uv 安裝完成：$(uv --version)"
    fi
}

fn_check_hf() {
    # 1) 已在 PATH 中
    if command -v hf &>/dev/null; then
        HFCLI="hf"; return 0
    fi
    # 2) 已安裝在 ~/.local/bin/hf
    if [ -x "$HOME/.local/bin/hf" ]; then
        HFCLI="$HOME/.local/bin/hf"
        export PATH="$HOME/.local/bin:$PATH"
        return 0
    fi
    # 3) 用 uv tool install 安裝（不需要 python3-venv / apt）
    fn_ensure_uv || return 1
    info "安裝 hf CLI（via uv tool install huggingface_hub）..."
    # 嘗試同時安裝 hf_transfer 加速（失敗則退回無加速版）
    uv tool install huggingface_hub --with hf_transfer --quiet 2>/dev/null || \
    uv tool install huggingface_hub --quiet || {
        err "hf 安裝失敗，請手動：uv tool install huggingface_hub"
        return 1
    }
    export PATH="$HOME/.local/bin:$PATH"
    if command -v hf &>/dev/null; then
        HFCLI="hf"
    elif [ -x "$HOME/.local/bin/hf" ]; then
        HFCLI="$HOME/.local/bin/hf"
    else
        err "hf 安裝後仍找不到，請確認 ~/.local/bin 在 PATH 中"
        return 1
    fi
    ok "hf CLI 就緒：$("$HFCLI" --version 2>/dev/null | head -1 || echo 'ok')"
}

fn_hf_download() {
    local repo="$1"; local local_dir="$2"; shift 2
    local patterns=("$@")
    local include_args=()
    for p in "${patterns[@]}"; do
        [ -n "$p" ] && include_args+=(--include "$p")
    done
    info "從 HuggingFace 下載：${repo}"
    HF_HUB_ENABLE_HF_TRANSFER=1 \
    "$HFCLI" download "$repo" \
        --local-dir "$local_dir" \
        "${include_args[@]}" 2>&1 | grep -Ev "^(None|Fetching|Downloading|Resolving)$" || true
}

# ─── 5. llama.cpp 安裝 / 更新 ─────────────────────────────────────────────
fn_install() {
    hdr "A. 📦 安裝 / 更新 llama.cpp"

    if [ -x "$LLAMA_SERVER" ]; then
        local ver; ver=$("$LLAMA_SERVER" --version 2>/dev/null | head -1 || echo "未知")
        ok "已安裝：$LLAMA_SERVER  [$ver]"
        read -rp "  重新編譯？[y/N]：" REINSTALL
        [ "${REINSTALL,,}" != "y" ] && return 0
    fi

    sudo apt-get update -qq
    sudo apt-get install -y pciutils build-essential cmake curl libcurl4-openssl-dev git 2>/dev/null || true

    if [ ! -d "$LLAMA_DIR/.git" ]; then
        git clone https://github.com/ggml-org/llama.cpp "$LLAMA_DIR"
    else
        git -C "$LLAMA_DIR" pull --ff-only
    fi

    local CMAKE_FLAGS="-DBUILD_SHARED_LIBS=OFF"
    if [ "$GPU_VENDOR" = "nvidia" ]; then
        CMAKE_FLAGS="$CMAKE_FLAGS -DGGML_CUDA=ON"
        info "NVIDIA GPU → 啟用 CUDA 後端"
        if [[ "$CUDA_VER" == "13.2"* ]]; then
            warn "CUDA 13.2 已知亂碼，建議降級至 12.x 後再編譯"
        fi
    elif [ "$GPU_VENDOR" = "amd" ]; then
        CMAKE_FLAGS="$CMAKE_FLAGS -DGGML_HIPBLAS=ON"
        info "AMD GPU → 啟用 ROCm/HIP 後端"
    fi

    cmake "$LLAMA_DIR" -B "$LLAMA_DIR/build" $CMAKE_FLAGS
    cmake --build "$LLAMA_DIR/build" --config Release -j"$(nproc)" \
        --target llama-server llama-cli llama-gguf-split --clean-first
    cp "$LLAMA_DIR/build/bin/llama-"* "$LLAMA_DIR/" 2>/dev/null || true

    ok "安裝完成：$LLAMA_SERVER"
}

# ─── 6. 模型目錄（官方 + 未審查）─────────────────────────────────────────
# 格式：ID|顯示名稱|HF_repo|gguf_glob|mmproj_glob|arch|est_gb|layers|sys_prompt
declare -a MODEL_CATALOG=(
    # ── 官方 Unsloth Dynamic 2.0 ─────────────────────────────────────────
    # mmproj 已確認：unsloth 兩個 repo 均有 mmproj-F16.gguf / mmproj-BF16.gguf / mmproj-F32.gguf
    "1 |[官方] Qwen3.6-27B  UD-Q4_K_XL ★推薦 (~18GB)  |unsloth/Qwen3.6-27B-GGUF         |*UD-Q4_K_XL*.gguf|mmproj-F16.gguf|dense|18|36|"
    "2 |[官方] Qwen3.6-27B  UD-Q2_K_XL  輕量  (~10GB)  |unsloth/Qwen3.6-27B-GGUF         |*UD-Q2_K_XL*.gguf|mmproj-F16.gguf|dense|10|36|"
    "3 |[官方] Qwen3.6-27B  Q4_K_M       通用 (~15GB)  |unsloth/Qwen3.6-27B-GGUF         |*Q4_K_M*.gguf    |mmproj-F16.gguf|dense|15|36|"
    "4 |[官方] Qwen3.6-35B-A3B UD-Q4_K_XL ★推薦 (~23GB)|unsloth/Qwen3.6-35B-A3B-GGUF     |*UD-Q4_K_XL*.gguf|mmproj-F16.gguf|moe  |23|40|"
    "5 |[官方] Qwen3.6-35B-A3B UD-Q2_K_XL  輕量  (~16GB)|unsloth/Qwen3.6-35B-A3B-GGUF     |*UD-Q2_K_XL*.gguf|mmproj-F16.gguf|moe  |16|40|"
    "6 |[官方] Qwen3.6-35B-A3B Q4_K_M       通用  (~21GB)|unsloth/Qwen3.6-35B-A3B-GGUF     |*Q4_K_M*.gguf    |mmproj-F16.gguf|moe  |21|40|"
    # ── 未審查 35B-A3B ──────────────────────────────────────────────────
    # 7-A：HauhauCS → mmproj-Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive-f16.gguf（已確認）
    "7 |[未審查★] HauhauCS Aggressive Q4_K_P ★推薦 (~23GB)|HauhauCS/Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive|*Q4_K_P*.gguf|mmproj-Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive-f16.gguf|moe|23|40|"
    "8 |[未審查]  HauhauCS Aggressive Q4_K_M       (~21GB)|HauhauCS/Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive|*Q4_K_M*.gguf|mmproj-Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive-f16.gguf|moe|21|40|"
    "9 |[未審查]  HauhauCS Aggressive IQ4_NL        (~20GB)|HauhauCS/Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive|*IQ4_NL*.gguf|mmproj-Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive-f16.gguf|moe|20|40|"
    "A |[未審查]  HauhauCS Aggressive IQ3_M  輕量  (~15GB)|HauhauCS/Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive|*IQ3_M*.gguf |mmproj-Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive-f16.gguf|moe|15|40|"
    # B-C：LuffyTheFox → mmproj-Qwen3.6-35B-A3B-Uncensored.f16.gguf（已確認，兩個 repo 同名）
    "B |[未審查+] LuffyTheFox Wasserstein Q4_K_P ★修復 (~23GB)|LuffyTheFox/Qwen3.6-35B-A3B-Uncensored-Wasserstein-GGUF|*Q4_K_P*.gguf|mmproj-Qwen3.6-35B-A3B-Uncensored.f16.gguf|moe|23|40|"
    "C |[未審查+] LuffyTheFox Plus Wasserstein Q4_K_P (~23GB)|LuffyTheFox/Qwen3.6-35B-A3B-Plus-Uncensored-Wasserstein-GGUF|*Q4_K_P*.gguf|mmproj-Qwen3.6-35B-A3B-Uncensored.f16.gguf|moe|23|40|"
    # D：llmfan46 heretic → Qwen3.6-35B-A3B-mmproj-BF16.gguf（⚠️ 特殊命名，非 mmproj-* 開頭）
    "D |[未審查]  Heretic (llmfan46) Q4_K_M           (~21GB)|llmfan46/Qwen3.6-35B-A3B-uncensored-heretic-GGUF|*Q4_K_M*.gguf|Qwen3.6-35B-A3B-mmproj-BF16.gguf|moe|21|40|"
    "X |自訂 HuggingFace repo（手動輸入）|||||||||"
)

# ─── 7. 下載模型 ───────────────────────────────────────────────────────────
fn_download_model() {
    hdr "B. ⬇️  下載 Qwen3.6 模型（官方 + 未審查）"
    mkdir -p "$MODELS_DIR"
    fn_check_hf || return 1

    local usable=$(( GPU_VRAM_MB * 82 / 100 ))
    echo ""
    echo -e "  ${BOLD}GPU：${GPU_NAME}  VRAM：${GPU_VRAM_MB}MB  RAM：${RAM_MB}MB${NC}"
    echo ""

    # ── 官方模型 ──────────────────────────────────────────────────────────
    echo -e "  ${BOLD}── 官方 Unsloth Dynamic 2.0 ──────────────────────────────────${NC}"
    for entry in "${MODEL_CATALOG[@]}"; do
        local mid; mid=$(echo "$entry" | cut -d'|' -f1 | tr -d ' ')
        [[ "$mid" =~ ^[1-6]$ ]] || continue
        local mname; mname=$(echo "$entry" | cut -d'|' -f2)
        local est_gb; est_gb=$(echo "$entry" | cut -d'|' -f7)
        local est_mb=$(( est_gb * 1024 ))
        local tag=""
        (( est_mb > usable )) && tag="${YELLOW}[VRAM不足→NGL分層]${NC}"
        echo -e "  ${mid}) ${mname}  ${tag}"
    done
    echo ""

    # ── 未審查模型 ────────────────────────────────────────────────────────
    echo -e "  ${BOLD}── 未審查 35B-A3B（0 refusals）──────────────────────────────${NC}"
    echo "  說明：7-D 均為文字+視覺模型，無需審核即可回答任何問題"
    echo "  架構差異：LuffyTheFox Wasserstein 修復了 3 個 SSM 張量漂移問題"
    echo ""
    for entry in "${MODEL_CATALOG[@]}"; do
        local mid; mid=$(echo "$entry" | cut -d'|' -f1 | tr -d ' ')
        [[ "$mid" =~ ^[7-9ABCD]$ ]] || continue
        local mname; mname=$(echo "$entry" | cut -d'|' -f2)
        local est_gb; est_gb=$(echo "$entry" | cut -d'|' -f7)
        local est_mb=$(( est_gb * 1024 ))
        local tag=""
        (( est_mb > usable )) && tag="${YELLOW}[VRAM不足]${NC}"
        echo -e "  ${mid}) ${mname}  ${tag}"
    done
    echo "  X) 自訂 HuggingFace repo"
    echo ""
    read -rp "  選擇模型 [1-9/A-D/X]（可多選，空格分隔）：" -a CHOICES

    for CHOICE in "${CHOICES[@]}"; do
        [ -z "$CHOICE" ] && continue

        if [ "${CHOICE^^}" = "X" ]; then
            read -rp "  HuggingFace repo（如：user/model-GGUF）：" CUSTOM_REPO
            read -rp "  GGUF glob（如：*Q4_K_M*.gguf）：" CUSTOM_GLOB
            read -rp "  mmproj glob（留空跳過）：" CUSTOM_MMPROJ
            local LOCAL_DIR="$MODELS_DIR/$(basename "$CUSTOM_REPO")"
            mkdir -p "$LOCAL_DIR"
            fn_hf_download "$CUSTOM_REPO" "$LOCAL_DIR" "$CUSTOM_GLOB" "$CUSTOM_MMPROJ"
            ok "下載完成：$LOCAL_DIR"
            continue
        fi

        local SELECTED_ENTRY=""
        for entry in "${MODEL_CATALOG[@]}"; do
            local mid; mid=$(echo "$entry" | cut -d'|' -f1 | tr -d ' ')
            [ "${CHOICE^^}" = "${mid^^}" ] && { SELECTED_ENTRY="$entry"; break; }
        done

        if [ -z "$SELECTED_ENTRY" ]; then
            err "無效選擇：$CHOICE"; continue
        fi

        IFS='|' read -r mid mname repo gguf_glob mmproj_glob arch est_gb layers _ <<< "$SELECTED_ENTRY"
        repo="${repo// /}"; gguf_glob="${gguf_glob// /}"; mmproj_glob="${mmproj_glob// /}"
        local LOCAL_DIR="$MODELS_DIR/$(basename "$repo")"
        mkdir -p "$LOCAL_DIR"

        echo ""
        info "下載：$mname"
        info "目錄：$LOCAL_DIR"
        fn_hf_download "$repo" "$LOCAL_DIR" "$gguf_glob"

        # 自動下載配對 mmproj（視覺投影器）
        if [ -n "$mmproj_glob" ]; then
            info "下載配對 Vision mmproj：${mmproj_glob}"
            fn_hf_download "$repo" "$LOCAL_DIR" "$mmproj_glob"
        else
            warn "此模型無已知 mmproj（純文字模式）"
        fi

        ok "完成：$LOCAL_DIR"
        find "$LOCAL_DIR" -name "*.gguf" 2>/dev/null | sort | while read -r f; do
            echo "  📦 $(basename "$f")  ($(du -sh "$f" 2>/dev/null | cut -f1))"
        done
    done
}

# ─── 8. 啟動伺服器 ─────────────────────────────────────────────────────────
fn_start_server() {
    hdr "C. ▶️  啟動 llama-server（Qwen3.6 智能分層 + 思考模式）"

    if [ ! -x "$LLAMA_SERVER" ]; then
        err "找不到 llama-server：$LLAMA_SERVER（請先執行 A 安裝）"
        return 1
    fi

    # ── 掃描可用模型 ──────────────────────────────────────────────────────
    mkdir -p "$MODELS_DIR"
    mapfile -t FOUND_MODELS < <(find "$MODELS_DIR" -name "*.gguf" ! -name "*mmproj*" | sort)

    if [ ${#FOUND_MODELS[@]} -eq 0 ]; then
        warn "在 $MODELS_DIR 找不到任何 .gguf 模型，請先執行 B 下載"
        return 1
    fi

    echo ""
    echo -e "  ${BOLD}可用模型：${NC}"
    for i in "${!FOUND_MODELS[@]}"; do
        local sz=""; [ -f "${FOUND_MODELS[$i]}" ] && sz=" ($(du -sh "${FOUND_MODELS[$i]}" 2>/dev/null | cut -f1))"
        echo "  $((i+1))) $(basename "${FOUND_MODELS[$i]}")${sz}"
    done
    echo ""
    read -rp "  選擇模型 [1-${#FOUND_MODELS[@]}]（Enter = 1）：" MCHOICE
    local IDX=$(( ${MCHOICE:-1} - 1 ))
    (( IDX < 0 || IDX >= ${#FOUND_MODELS[@]} )) && IDX=0
    local MODEL_PATH="${FOUND_MODELS[$IDX]}"
    local MODEL_NAME; MODEL_NAME=$(basename "$MODEL_PATH" .gguf)
    ok "選定：$MODEL_NAME"

    # ── mmproj 偵測（智慧配對：依模型大小標識過濾，避免 n_embd 不符） ──────
    local MODEL_DIR; MODEL_DIR=$(dirname "$MODEL_PATH")
    local MODEL_BASE; MODEL_BASE=$(basename "$MODEL_PATH" .gguf)
    local MMPROJ_FILE="" MMPROJ_FLAG=""
    # 提取大小標識（9B, 27B, 35B, 35B-A3B 等），用於精確配對
    local SIZE_TOKEN; SIZE_TOKEN=$(echo "$MODEL_BASE" | grep -oE '[0-9]+(\.[0-9]+)?B(-A[0-9]+B)?' | head -1)

    # 第一優先：依大小標識精確配對（避免 flat 目錄下選錯 mmproj）
    if [ -n "$SIZE_TOKEN" ]; then
        MMPROJ_FILE=$(find "$MODEL_DIR" -maxdepth 1 \( -name "mmproj-*.gguf" -o -name "*mmproj*.gguf" \) 2>/dev/null \
            | grep -iE "${SIZE_TOKEN//./\\.}" | sort | head -1)
    fi

    # 第二：精確配對失敗 → 列出所有候選由用戶手動選擇（不盲目 head -1）
    if [ -z "$MMPROJ_FILE" ]; then
        local -a _MM_CANDS
        mapfile -t _MM_CANDS < <(find "$MODEL_DIR" -maxdepth 1 \( -name "mmproj-*.gguf" -o -name "*mmproj*.gguf" \) 2>/dev/null | sort)
        if [ ${#_MM_CANDS[@]} -gt 0 ]; then
            echo ""
            warn "未找到大小匹配的 mmproj（模型：${SIZE_TOKEN:-?}），請手動選擇："
            for i in "${!_MM_CANDS[@]}"; do
                local _msz; _msz=$(du -sh "${_MM_CANDS[$i]}" 2>/dev/null | cut -f1)
                echo "  $((i+1))) $(basename "${_MM_CANDS[$i]}") (${_msz})"
            done
            echo "  0) 跳過（純文字模式）"
            read -rp "  選擇 mmproj [0-${#_MM_CANDS[@]}]（Enter=0）：" _mm_sel
            _mm_sel="${_mm_sel:-0}"
            if [[ "$_mm_sel" =~ ^[0-9]+$ ]] && (( _mm_sel >= 1 && _mm_sel <= ${#_MM_CANDS[@]} )); then
                MMPROJ_FILE="${_MM_CANDS[$((_mm_sel-1))]}"
            fi
        fi
    fi

    if [ -n "$MMPROJ_FILE" ]; then
        local mm_sz; mm_sz=$(du -sh "$MMPROJ_FILE" 2>/dev/null | cut -f1)
        echo ""
        ok "偵測到 Vision mmproj：$(basename "$MMPROJ_FILE") (${mm_sz})"
        read -rp "  啟用 Vision 投影器（圖片/影片支援）？[Y/n]：" USE_MM
        [ "${USE_MM,,}" = "n" ] && MMPROJ_FILE=""
    else
        info "未偵測到 mmproj（純文字模式）"
    fi

    # ── 偵測架構 & NGL 計算 ───────────────────────────────────────────────
    local TOTAL_LAYERS=40
    IS_MOE=0
    [[ "$MODEL_NAME" =~ -A[0-9]+B|-MoE-|[Mm]o[Ee] ]] && IS_MOE=1
    # 27B Dense 估計 36 層
    [[ "$MODEL_NAME" =~ -27B ]] && (( IS_MOE == 0 )) && TOTAL_LAYERS=36

    fn_calc_ngl "$MODEL_PATH" "$TOTAL_LAYERS"

    # ── 思考模式 & 採樣參數 ───────────────────────────────────────────────
    echo ""
    echo -e "  ${BOLD}════ 思考模式 & 採樣參數（Qwen3.6 官方推薦）════════════════${NC}"
    echo ""
    echo "  1) 🧠 思考·通用      temp=1.0  top_p=0.95  top_k=20  presence=1.5  [預設]"
    echo "  2) 💻 思考·精確程式  temp=0.6  top_p=0.95  top_k=20  presence=0.0"
    echo "  3) 💬 無思考·通用    temp=0.7  top_p=0.8   top_k=20  presence=1.5  ← 速度快"
    echo "  4) 🔍 無思考·推理    temp=1.0  top_p=1.0   top_k=40  presence=2.0"
    echo ""
    read -rp "  選擇 [1-4]（Enter = 1）：" THINKING_CHOICE

    local ENABLE_THINKING=true
    local TEMP TOP_P TOP_K MIN_P PRESENCE_PENALTY
    MIN_P=0.0

    case "${THINKING_CHOICE:-1}" in
        1) ENABLE_THINKING=true;  TEMP=1.0; TOP_P=0.95; TOP_K=20; PRESENCE_PENALTY=1.5 ;;
        2) ENABLE_THINKING=true;  TEMP=0.6; TOP_P=0.95; TOP_K=20; PRESENCE_PENALTY=0.0 ;;
        3) ENABLE_THINKING=false; TEMP=0.7; TOP_P=0.8;  TOP_K=20; PRESENCE_PENALTY=1.5 ;;
        4) ENABLE_THINKING=false; TEMP=1.0; TOP_P=1.0;  TOP_K=40; PRESENCE_PENALTY=2.0 ;;
    esac

    # ── CPU/GPU NGL 分層選單 ──────────────────────────────────────────────
    echo ""
    echo -e "  ${BOLD}════ CPU/GPU 分層方案 ══════════════════════════════════════${NC}"
    echo -e "  GPU：${GPU_NAME}  VRAM：${GPU_VRAM_MB}MB  RAM：${RAM_MB}MB  CPU：${CPU_THREADS}T"
    echo ""

    local USER_NGL="$SUGGEST_NGL"

    if [ "$IS_MOE" -eq 1 ]; then
        local model_sz_mb; model_sz_mb=$(( $(stat -c%s "$MODEL_PATH" 2>/dev/null || echo 0) / 1024 / 1024 ))
        local vram_usable=$(( GPU_VRAM_MB * 82 / 100 ))
        local ngl_calc=$SUGGEST_NGL
        local ngl_lo=$(( ngl_calc / 2 )); (( ngl_lo < 1 )) && ngl_lo=1

        echo -e "  ${YELLOW}🔀 MoE/DeltaNet 混合模型 → Expert 層 offload 至 CPU/RAM${NC}"
        echo ""

        if (( model_sz_mb > vram_usable )); then
            echo -e "  ${RED}⚠️  模型 ${model_sz_mb}MB > 可用 VRAM ${vram_usable}MB → 必須 NGL 分層${NC}"
            echo -e "  ${YELLOW}   DeltaNet/SSM 混合架構：-ot ffn_exps=CPU 僅省 ~20%，需 NGL 控制層數${NC}"
            echo ""
            echo "  1) 🧠 NGL+Expert ★  -ngl ${ngl_calc}  -ot ffn_exps=CPU  ← 不 OOM [預設]"
            echo "  2) ⚖️  NGL 均衡       -ngl ${ngl_calc}  （無 Expert offload）"
            echo "  3) 💾 保守           -ngl ${ngl_lo}  -ot ffn_exps=CPU"
            echo "  4) ✏️  自訂 NGL 值"
            echo ""
            read -rp "  選擇分層方案 [1-4]（Enter = 1）：" PRESET
            case "${PRESET:-1}" in
                1) USER_NGL=$ngl_calc; MOE_EXTRA_FLAGS="-ot ffn_exps=CPU" ;;
                2) USER_NGL=$ngl_calc; MOE_EXTRA_FLAGS="" ;;
                3) USER_NGL=$ngl_lo;   MOE_EXTRA_FLAGS="-ot ffn_exps=CPU" ;;
                4) read -rp "  NGL 值（0-99）：" USER_NGL; USER_NGL="${USER_NGL:-$ngl_calc}"
                   read -rp "  Expert offload CPU？[Y/n]：" ECO
                   [ "${ECO,,}" = "n" ] && MOE_EXTRA_FLAGS="" ;;
            esac
        else
            echo "  1) 🚀 標準  -ngl 99  -ot ffn_exps=CPU  ← VRAM 足夠全載 [預設]"
            echo "  2) ⚖️  退讓  -ngl 60  -ot ffn_exps=CPU"
            echo "  3) 💾 保守  -ngl 20  -ot ffn_exps=CPU"
            echo "  4) ✏️  自訂 NGL"
            echo ""
            read -rp "  選擇分層方案 [1-4]（Enter = 1）：" PRESET
            case "${PRESET:-1}" in
                1) USER_NGL=99; MOE_EXTRA_FLAGS="-ot ffn_exps=CPU" ;;
                2) USER_NGL=60; MOE_EXTRA_FLAGS="-ot ffn_exps=CPU" ;;
                3) USER_NGL=20; MOE_EXTRA_FLAGS="-ot ffn_exps=CPU" ;;
                4) read -rp "  NGL 值：" USER_NGL; USER_NGL="${USER_NGL:-99}" ;;
            esac
        fi
    else
        # ── Dense 27B ────────────────────────────────────────────────────
        local model_sz_mb_d; model_sz_mb_d=$(( $(stat -c%s "$MODEL_PATH" 2>/dev/null || echo 0) / 1024 / 1024 ))
        local vram_usable_d=$(( GPU_VRAM_MB * 82 / 100 ))
        local ngl_hi=$SUGGEST_NGL
        local ngl_mid=$(( ngl_hi * 3 / 4 ))
        local ngl_lo=$(( ngl_hi / 2 )); (( ngl_lo < 1 )) && ngl_lo=1

        echo -e "  ${CYAN}🔷 Dense Transformer（Qwen3.6-27B）${NC}"
        echo ""

        if (( model_sz_mb_d > vram_usable_d )); then
            echo -e "  ${RED}⚠️  模型 ${model_sz_mb_d}MB > 可用 VRAM ${vram_usable_d}MB → CPU+GPU 分層${NC}"
            echo ""
            echo "  1) ⚡ 最大 GPU  -ngl ${ngl_hi}   ← 智能計算 [預設]"
            echo "  2) ⚖️  均衡      -ngl ${ngl_mid}"
            echo "  3) 💾 保守      -ngl ${ngl_lo}"
            echo "  4) 🐌 全 CPU    -ngl 0"
            echo "  5) ✏️  自訂 NGL"
            echo ""
            read -rp "  選擇分層方案 [1-5]（Enter = 1）：" PRESET
            case "${PRESET:-1}" in
                1) USER_NGL=$ngl_hi  ;;
                2) USER_NGL=$ngl_mid ;;
                3) USER_NGL=$ngl_lo  ;;
                4) USER_NGL=0 ;;
                5) read -rp "  NGL 值：" USER_NGL; USER_NGL="${USER_NGL:-$ngl_hi}" ;;
            esac
        else
            echo "  1) 🚀 全 GPU  -ngl 99  ← 模型完全在 GPU [預設]"
            echo "  2) ⚖️  退讓    -ngl 60"
            echo "  3) 💾 保守    -ngl 20"
            echo "  4) ✏️  自訂 NGL"
            echo ""
            read -rp "  選擇分層方案 [1-4]（Enter = 1）：" PRESET
            case "${PRESET:-1}" in
                1) USER_NGL=99 ;;
                2) USER_NGL=60 ;;
                3) USER_NGL=20 ;;
                4) read -rp "  NGL 值：" USER_NGL; USER_NGL="${USER_NGL:-99}" ;;
            esac
        fi
    fi

    ok "選定：-ngl ${USER_NGL}${MOE_EXTRA_FLAGS:+  ${MOE_EXTRA_FLAGS}}"

    # ── 速度預估警告 ──────────────────────────────────────────────────────
    local NGL_CLAMPED=$(( USER_NGL > TOTAL_LAYERS ? TOTAL_LAYERS : USER_NGL ))
    local CPU_LAYERS=$(( TOTAL_LAYERS - NGL_CLAMPED ))
    if (( CPU_LAYERS > 0 )); then
        echo ""
        if (( CPU_LAYERS >= 20 )); then
            err "${CPU_LAYERS}/${TOTAL_LAYERS} 層在 CPU → 預估 < 2 tok/s（非常慢）"
            echo -e "  ${YELLOW}   建議：下載 UD-Q2_K_XL 輕量版（~10GB，可能完全在 GPU）${NC}"
        else
            warn "${CPU_LAYERS}/${TOTAL_LAYERS} 層在 CPU → 預估 2-5 tok/s（偏慢）"
        fi
    fi

    # ── Parallel 槽 ───────────────────────────────────────────────────────
    echo ""
    local DEFAULT_PARALLEL=4
    (( USER_NGL < 99 )) && DEFAULT_PARALLEL=1
    read -rp "  並行槽 --parallel [Enter = ${DEFAULT_PARALLEL}]（CPU offload 建議 1）：" USER_PAR
    local PARALLEL_N="${USER_PAR:-$DEFAULT_PARALLEL}"

    # ── Context & Port ────────────────────────────────────────────────────
    read -rp "  Context 長度 [Enter = 32768]（思考模式建議至少 32768）：" USER_CTX
    local CTX_SIZE="${USER_CTX:-32768}"

    read -rp "  服務埠號 [Enter = 8080]：" USER_PORT
    local PORT="${USER_PORT:-8080}"

    # ── 組合 CMD 陣列 ─────────────────────────────────────────────────────
    # --reasoning on/off 取代已廢棄的 --chat-template-kwargs enable_thinking
    local REASONING_FLAG; [ "$ENABLE_THINKING" = "true" ] && REASONING_FLAG="on" || REASONING_FLAG="off"
    local MODEL_ALIAS; MODEL_ALIAS="$(basename "$(dirname "$MODEL_PATH")")/$(basename "$MODEL_PATH" .gguf)"

    local -a CMD=(
        "$LLAMA_SERVER"
        -m "$MODEL_PATH"
        --host 0.0.0.0
        --port "$PORT"
        -c "$CTX_SIZE"
        -ngl "$USER_NGL"
        --jinja
        --flash-attn on
        --parallel "$PARALLEL_N"
        -t "$CPU_THREADS"
        --cache-type-k q8_0
        --cache-type-v q8_0
        --alias "$MODEL_ALIAS"
        --temp "$TEMP"
        --top-p "$TOP_P"
        --top-k "$TOP_K"
        --min-p "$MIN_P"
        --presence-penalty "$PRESENCE_PENALTY"
        --reasoning "$REASONING_FLAG"
    )
    [ -n "$MOE_EXTRA_FLAGS" ] && CMD+=($MOE_EXTRA_FLAGS)
    [ -n "$MMPROJ_FILE" ] && CMD+=(--mmproj "$MMPROJ_FILE")
    # llama-server 內建 Web UI，無需 --path 旗標

    echo ""
    echo -e "  ${CYAN}啟動指令：${NC}"
    echo "  ${CMD[*]}" | fold -s -w 80
    echo ""
    read -rp "  確認啟動？[Y/n]：" CONFIRM
    [ "${CONFIRM,,}" = "n" ] && { warn "取消啟動"; return 0; }

    # ── 生成 run-qwen36.sh（使用本地路徑 -m，避免 -hf 重新連線 HF 失敗）────────
    # 注意：模型已下載至本機，直接用 -m LOCAL_PATH 最可靠
    local -a RCMD=("${CMD[@]}")

    {
        echo '#!/usr/bin/env bash'
        echo "# run-qwen36.sh — 自動生成 by start-qwen36.sh ${SCRIPT_VERSION}"
        echo "# 模型：$MODEL_NAME"
        echo "# 生成：$(date '+%Y-%m-%d %H:%M:%S')"
        echo "# NGL：$USER_NGL  分層：${MOE_EXTRA_FLAGS:-無}  Context：$CTX_SIZE"
        echo "# Parallel：$PARALLEL_N  Port：$PORT  Thinking：$ENABLE_THINKING"
        echo "# 採樣：temp=$TEMP  top_p=$TOP_P  top_k=$TOP_K  presence=$PRESENCE_PENALTY"
        echo ""
        echo "export LLAMA_CACHE=\"$MODELS_DIR\""
        [ "$GPU_VENDOR" = "nvidia" ] && \
            echo "export LD_LIBRARY_PATH=\"$LLAMA_DIR:\${LD_LIBRARY_PATH:-}\""
        echo ""
        printf 'exec %q' "${RCMD[0]}"
        local _i=1
        while [ "$_i" -lt "${#RCMD[@]}" ]; do
            local _a="${RCMD[$_i]}"
            local _nx="${RCMD[$(( _i + 1 ))]:-}"
            if [[ "$_a" == -* ]] && [ -n "$_nx" ] && [[ "$_nx" != -* ]]; then
                printf ' \\\n    %q %q' "$_a" "$_nx"; _i=$(( _i + 2 ))
            else
                printf ' \\\n    %q' "$_a"; _i=$(( _i + 1 ))
            fi
        done
        printf '\n'
    } > "$RUN_SCRIPT"
    chmod +x "$RUN_SCRIPT"
    ok "快速啟動腳本：$RUN_SCRIPT"
    echo -e "  ${CYAN}下次直接執行：bash $RUN_SCRIPT${NC}"
    echo ""

    # ── 啟動 & OOM 偵測 ───────────────────────────────────────────────────
    hdr "🚀 啟動 llama-server（${MODEL_NAME}）"
    echo -e "  ${GREEN}Web UI：  http://localhost:$PORT${NC}"
    echo -e "  ${GREEN}API：     http://localhost:$PORT/v1${NC}"
    echo -e "  ${CYAN}OpenAI：  base_url=http://localhost:$PORT/v1  api_key=''${NC}"
    if [ "$ENABLE_THINKING" = "true" ]; then
        echo -e "  ${YELLOW}思考模式：ON  （回答前會生成 <think>...</think> 推理）${NC}"
    else
        echo -e "  ${CYAN}思考模式：OFF （直接回答，速度更快）${NC}"
    fi
    echo -e "  ${YELLOW}按 Ctrl+C 停止服務${NC}"
    echo ""

    [ "$GPU_VENDOR" = "nvidia" ] && \
        export LD_LIBRARY_PATH="$LLAMA_DIR:${LD_LIBRARY_PATH:-}"

    "${CMD[@]}"
    local EXIT_CODE=$?

    if [ "$EXIT_CODE" -ne 0 ] && [ "$EXIT_CODE" -ne 130 ]; then
        echo ""
        err "llama-server 異常退出（exit: $EXIT_CODE）"
        local msz; msz=$(( $(stat -c%s "$MODEL_PATH" 2>/dev/null || echo 0) / 1024 / 1024 ))
        if (( msz > GPU_VRAM_MB )); then
            local ngl_safe=$(( GPU_VRAM_MB * 82 / 100 * TOTAL_LAYERS / (msz > 0 ? msz : 1) ))
            echo ""
            warn "💡 推測 OOM（模型 ${msz}MB > VRAM ${GPU_VRAM_MB}MB）"
            echo "   解法 1：重啟選「NGL+Expert 方案」（建議 -ngl ${ngl_safe} -ot ffn_exps=CPU）"
            echo "   解法 2：下載 UD-Q2_K_XL 輕量版（~10-16GB）"
            echo "   解法 3：減少 Context（-c 8192）或 Parallel（--parallel 1）"
        fi
    fi
}

# ─── 9. 版本更新查詢 ───────────────────────────────────────────────────────
fn_check_updates() {
    hdr "D. 🔍 版本更新查詢"
    echo ""

    info "llama.cpp 最新版本..."
    local LATEST_LLAMA
    LATEST_LLAMA=$(curl -s "https://api.github.com/repos/ggml-org/llama.cpp/releases/latest" \
        | grep '"tag_name"' | cut -d'"' -f4 2>/dev/null || echo "查詢失敗")
    local CURRENT_LLAMA="未安裝"
    [ -x "$LLAMA_SERVER" ] && CURRENT_LLAMA=$("$LLAMA_SERVER" --version 2>/dev/null | head -1 || echo "未知")
    echo -e "  llama.cpp  當前：${GREEN}${CURRENT_LLAMA}${NC}  最新：${CYAN}${LATEST_LLAMA}${NC}"

    echo ""
    info "Qwen3.6 Unsloth 模型更新時間..."
    for repo in "unsloth/Qwen3.6-27B-GGUF" "unsloth/Qwen3.6-35B-A3B-GGUF"; do
        local ts
        ts=$(curl -s "https://huggingface.co/api/models/$repo" \
            | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('lastModified','?')[:10])" 2>/dev/null || echo "查詢失敗")
        echo -e "  ${repo}  最後更新：${CYAN}${ts}${NC}"
    done

    echo ""
    info "未審查模型更新（HauhauCS / LuffyTheFox）..."
    for repo in "HauhauCS/Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive" "LuffyTheFox/Qwen3.6-35B-A3B-Uncensored-Wasserstein-GGUF"; do
        local ts
        ts=$(curl -s "https://huggingface.co/api/models/$repo" \
            | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('lastModified','?')[:10])" 2>/dev/null || echo "查詢失敗")
        echo -e "  $(basename "$repo")  更新：${CYAN}${ts}${NC}"
    done
}

# ─── 10. 硬體摘要 & 模型推薦 ──────────────────────────────────────────────
fn_hwinfo() {
    hdr "F. 🖥️  硬體摘要與 Qwen3.6 模型推薦"
    echo ""
    echo -e "  GPU：${BOLD}${GPU_NAME}${NC}  VRAM：${GPU_VRAM_MB}MB"
    echo -e "  RAM：${RAM_MB}MB  CPU：${CPU_THREADS}T"
    [ -n "$CUDA_VER" ] && {
        local cv_warn=""
        [[ "$CUDA_VER" == "13.2"* ]] && cv_warn="${RED} ⚠️ 亂碼風險！建議降級${NC}"
        echo -e "  CUDA：${CUDA_VER}${cv_warn}"
    }

    local usable=$(( GPU_VRAM_MB * 82 / 100 ))
    echo ""
    echo -e "  ${BOLD}── 模型推薦（VRAM ${GPU_VRAM_MB}MB = 可用 ~${usable}MB）──────────────────${NC}"

    for entry in "${MODEL_CATALOG[@]}"; do
        local mid; mid=$(echo "$entry" | cut -d'|' -f1 | tr -d ' ')
        [ "$mid" = "X" ] && continue
        local mname; mname=$(echo "$entry" | cut -d'|' -f2)
        local est_gb; est_gb=$(echo "$entry" | cut -d'|' -f7)
        local arch; arch=$(echo "$entry" | cut -d'|' -f6 | tr -d ' ')
        local layers; layers=$(echo "$entry" | cut -d'|' -f8 | tr -d ' ')
        local est_mb=$(( est_gb * 1024 ))

        if (( est_mb <= usable )); then
            echo -e "  ✅ ${mid}) ${mname}  → 完全在 GPU（NGL=99）"
        elif (( est_mb <= GPU_VRAM_MB + RAM_MB / 2 )); then
            local ngl=$(( usable * layers / est_mb ))
            echo -e "  ⚠️  ${mid}) ${mname}  → CPU+GPU（NGL≈${ngl}）"
        else
            echo -e "  ❌ ${mid}) ${mname}  → 記憶體不足（需 ${est_gb}GB+）"
        fi
    done

    echo ""
    echo -e "  ${BOLD}Qwen3.6 使用注意：${NC}"
    echo "  1. Context 過低可能導致亂碼（建議至少 32768）"
    echo "  2. CUDA 13.2 已知輸出亂碼，用 12.x"
    echo "  3. Ollama 不支援（Vision mmproj 獨立，需 llama-server）"
    echo "  4. 思考模式使用 --reasoning on/off 控制（取代已廢棄的 --chat-template-kwargs）"
    echo "  5. System Prompt 建議首行：You are Qwen, created by Alibaba Cloud."
    echo "  6. --jinja 旗標是 Thinking + Tool Calling 的必要條件"
}

# ─── 11.5 MCP 工具代理 / Open WebUI ───────────────────────────────────────
fn_mcp_setup() {
    hdr "🌐 ─── G. MCP 工具代理 / Open WebUI ─────────────────────"

    local LLAMA_PORT=8080
    if pgrep -x "llama-server" &>/dev/null; then
        local DP
        DP=$(ss -tlnp 2>/dev/null | grep "llama-server" | grep -oP ':\K[0-9]+' | head -1 || echo "")
        [ -n "$DP" ] && LLAMA_PORT="$DP" && ok "偵測到 llama-server：port $LLAMA_PORT"
    else
        warn "llama-server 未在執行，建議先啟動（選項 C）再設定 MCP"
    fi

    echo ""
    echo -e "  ${BOLD}選擇 Web UI / MCP 方案：${NC}"
    echo "   1) 🌐 Open WebUI  ← 推薦（ChatGPT UI，內建 DuckDuckGo 搜尋，免 API 金鑰）"
    echo "   2) 🔀 MCP Proxy   ← 輕量（OpenAI 相容客戶端使用 MCP 工具呼叫）"
    echo "   3) 📖 架構說明 / 使用指引"
    echo "   0) 返回"
    echo ""
    read -rp "  選擇 [0-3]: " MCP_CHOICE
    case "$MCP_CHOICE" in
        1) fn_install_openwebui "$LLAMA_PORT" ;;
        2) fn_install_mcp_proxy "$LLAMA_PORT" ;;
        3) fn_mcp_help "$LLAMA_PORT" ;;
        *) return 0 ;;
    esac
}

fn_install_openwebui() {
    local LLAMA_PORT="${1:-8080}"
    local OWUI_PORT=3000
    hdr "🌐 安裝 Open WebUI（本地 AI 介面 + 網路搜尋）"

    echo ""
    echo -e "  ${CYAN}Open WebUI 功能：${NC}"
    echo "  ✓ 現代化聊天介面（類 ChatGPT / Unsloth Studio）"
    echo "  ✓ 內建 DuckDuckGo 網路搜尋（無需 API 金鑰）"
    echo "  ✓ MCP 工具伺服器支援（Settings → Tools）"
    echo "  ✓ 多模型管理、RAG 文件上傳、語音輸入"
    echo "  ✓ 連接 llama.cpp OpenAI 相容 API"
    echo ""
    local LOCAL_IP; LOCAL_IP=$(hostname -I | awk '{print $1}' 2>/dev/null || echo "localhost")

    if command -v docker &>/dev/null; then
        ok "偵測到 Docker，推薦容器安裝（最穩定）"
        read -rp "  Docker 安裝 Open WebUI（port ${OWUI_PORT}）？[Y/n]: " DOCK
        if [ "${DOCK,,}" != "n" ]; then
            docker rm -f open-webui 2>/dev/null || true
            if docker run -d \
                --name open-webui \
                -p "${OWUI_PORT}:8080" \
                --add-host=host.docker.internal:host-gateway \
                -v open-webui:/app/backend/data \
                -e WEBUI_AUTH=False \
                -e OPENAI_API_BASE_URL="http://host.docker.internal:${LLAMA_PORT}/v1" \
                -e OPENAI_API_KEY="" \
                --restart unless-stopped \
                ghcr.io/open-webui/open-webui:main; then
                ok "Open WebUI 容器已啟動"
                _owui_postinstall "$LLAMA_PORT" "$OWUI_PORT" "docker" "$LOCAL_IP"
            else
                err "Docker 啟動失敗，嘗試 pip 安裝..."
            fi
            return
        fi
    fi

    local START_CMD
    if command -v uv &>/dev/null || \
       { fn_ensure_uv && command -v uv &>/dev/null; }; then
        info "使用 uv tool install 安裝 open-webui..."
        uv tool install open-webui --quiet 2>&1 | tail -1
        ok "open-webui 安裝完成"
        START_CMD="uvx open-webui serve"
    elif command -v pip3 &>/dev/null || command -v pip &>/dev/null; then
        local PIP; PIP=$(command -v pip3 || command -v pip)
        info "使用 pip 安裝 open-webui..."
        "$PIP" install open-webui --quiet
        ok "open-webui 安裝完成"
        START_CMD="open-webui serve"
    else
        err "未找到 docker / pip / uv，無法安裝 Open WebUI"
        info "請先安裝 Docker：https://docs.docker.com/engine/install/"
        return 1
    fi

    cat > "$HOME/start-open-webui.sh" << OWUIEOF
#!/usr/bin/env bash
# Open WebUI 啟動腳本（自動生成）
export OPENAI_API_BASE_URL="http://localhost:${LLAMA_PORT}/v1"
export OPENAI_API_KEY=""
export HOST=0.0.0.0
export PORT=${OWUI_PORT}
exec ${START_CMD}
OWUIEOF
    chmod +x "$HOME/start-open-webui.sh"
    _owui_postinstall "$LLAMA_PORT" "$OWUI_PORT" "pip" "$LOCAL_IP"
}

_owui_postinstall() {
    local LLAMA_PORT="$1" OWUI_PORT="$2" METHOD="$3" LOCAL_IP="$4"
    echo ""
    ok "─── Open WebUI 設定完成 ────────────────────────────────────────"
    echo ""
    echo -e "  ${CYAN}本機存取：${NC}  http://localhost:${OWUI_PORT}"
    echo -e "  ${CYAN}區網存取：${NC}  http://${LOCAL_IP}:${OWUI_PORT}"
    echo -e "  ${CYAN}後端 API：${NC}  http://localhost:${LLAMA_PORT}/v1  (llama-server)"
    echo ""
    echo -e "  ${BOLD}啟用 DuckDuckGo 網路搜尋（無需 API 金鑰）：${NC}"
    echo "  Settings → Web Search → Enable Web Search → DuckDuckGo → Save"
    echo ""
    echo -e "  ${BOLD}新增 MCP 工具伺服器：${NC}"
    echo "  Settings → Tools → 填入 MCP server URL"
    echo ""
    if [ "$METHOD" = "docker" ]; then
        echo -e "  ${CYAN}管理指令：${NC}"
        echo "  啟動：  docker start open-webui"
        echo "  停止：  docker stop open-webui"
        echo "  日誌：  docker logs -f open-webui"
    else
        echo -e "  ${CYAN}啟動：${NC}  bash ~/start-open-webui.sh"
    fi
    echo ""
}

fn_install_mcp_proxy() {
    local LLAMA_PORT="${1:-8080}"
    local PROXY_PORT=$(( LLAMA_PORT + 1 ))
    local PROXY_DIR="$HOME/mcp-proxy"
    local MCP_CFG="$HOME/.config/mcp/mcp_config.json"
    hdr "🔀 安裝 MCP Proxy（llama.cpp 工具呼叫代理）"

    fn_ensure_uv || return 1
    command -v git &>/dev/null || { err "需要 git：sudo apt install git"; return 1; }

    if ! command -v node &>/dev/null; then
        warn "未找到 Node.js（Brave Search MCP 需要）"
        read -rp "  用 nvm 安裝 Node.js LTS？[Y/n]: " INST_NODE
        if [ "${INST_NODE,,}" != "n" ]; then
            curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.7/install.sh | bash
            export NVM_DIR="$HOME/.nvm"
            # shellcheck disable=SC1090
            [ -s "$NVM_DIR/nvm.sh" ] && source "$NVM_DIR/nvm.sh"
            nvm install --lts && ok "Node.js 安裝完成" || warn "Node.js 安裝失敗，Brave Search 將不可用"
        fi
    fi

    info "複製 mcp-proxy-for-llama.cpp..."
    if [ -d "$PROXY_DIR/.git" ]; then
        git -C "$PROXY_DIR" pull --quiet && ok "mcp-proxy 已更新"
    else
        git clone --quiet https://github.com/DaveBben/mcp-proxy-for-llama.cpp \
            "$PROXY_DIR" && ok "mcp-proxy 克隆完成" \
            || { err "克隆失敗，請確認網路連線"; return 1; }
    fi

    info "安裝 Python 依賴（uv sync）..."
    ( cd "$PROXY_DIR" && uv sync --quiet ) \
        && ok "依賴安裝完成" || { err "uv sync 失敗"; return 1; }

    mkdir -p "$(dirname "$MCP_CFG")"
    echo ""
    echo -e "  ${CYAN}網路搜尋工具設定：${NC}"
    echo "  Brave Search 免費：2000 次/月（https://api.search.brave.com/app/keys）"
    echo "  mcp-server-fetch  ：抓取任意 URL（免費，無需 API 金鑰）"
    read -rp "  輸入 Brave API Key（留空跳過，使用 fetch 代替）: " BRAVE_KEY

    if [ -n "$BRAVE_KEY" ]; then
        cat > "$MCP_CFG" << MCPEOF
{
  "mcpServers": {
    "brave-search": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-brave-search"],
      "env": { "BRAVE_API_KEY": "${BRAVE_KEY}" }
    },
    "fetch": {
      "command": "uvx",
      "args": ["mcp-server-fetch"]
    },
    "filesystem": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-filesystem", "${HOME}"]
    }
  }
}
MCPEOF
    else
        cat > "$MCP_CFG" << 'MCPEOF'
{
  "mcpServers": {
    "fetch": {
      "command": "uvx",
      "args": ["mcp-server-fetch"]
    },
    "filesystem": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-filesystem"]
    }
  }
}
MCPEOF
    fi
    ok "MCP 設定寫入：$MCP_CFG"

    cat > "$HOME/start-mcp-proxy.sh" << PXEOF
#!/usr/bin/env bash
# MCP Proxy 啟動腳本（自動生成）
# 代理：localhost:${PROXY_PORT} → llama-server:${LLAMA_PORT}
cd "${PROXY_DIR}"
exec uv run python src/llama_mcp_proxy/main.py \\
    --enable_mcp=true \\
    --openai_api_base_url="http://localhost:${LLAMA_PORT}" \\
    --port=${PROXY_PORT} \\
    --mcp_config_path="${MCP_CFG}"
PXEOF
    chmod +x "$HOME/start-mcp-proxy.sh"

    echo ""
    ok "─── MCP Proxy 設定完成 ────────────────────────────────────────"
    echo ""
    echo -e "  ${CYAN}使用步驟：${NC}"
    echo "  1. 啟動 llama-server（選項 C，port ${LLAMA_PORT}）"
    echo "  2. 啟動 MCP Proxy：   bash ~/start-mcp-proxy.sh"
    echo "  3. 客戶端連接 Proxy：  http://localhost:${PROXY_PORT}/v1"
    echo ""
    echo -e "  ${BOLD}工具呼叫測試（curl）：${NC}"
    printf '  curl http://localhost:%d/v1/chat/completions \\\n' "$PROXY_PORT"
    printf "    -H 'Content-Type: application/json' \\\n"
    printf '    -d '"'"'{"model":"local","messages":[{"role":"user","content":"搜尋今天台灣頭條新聞"}]}'"'"'\n'
    echo ""
    echo -e "  ${CYAN}設定檔：${NC}  $MCP_CFG"
    echo -e "  ${CYAN}啟動腳本：${NC}  ~/start-mcp-proxy.sh"
    echo ""
}

fn_mcp_help() {
    local LLAMA_PORT="${1:-8080}"
    hdr "📖 MCP / Open WebUI 架構說明"
    echo ""
    echo -e "  ${BOLD}三種使用模式：${NC}"
    echo "  ┌─ 直接連接（本腳本預設）─────────────────────────────────────"
    echo "  │  瀏覽器 → http://localhost:${LLAMA_PORT}"
    echo "  │  llama-server 內建 Web UI（無需 --path 旗標）"
    echo "  │  功能：基本聊天、API 測試（無工具呼叫）"
    echo "  ├─ MCP Proxy ─────────────────────────────────────────────────"
    echo "  │  客戶端 → http://localhost:$(( LLAMA_PORT + 1 ))/v1 → llama-server:${LLAMA_PORT}"
    echo "  │  工具：mcp-server-fetch（抓網頁）、brave-search（搜尋）"
    echo "  │  適合：API 整合、Hermes Agent、程式呼叫"
    echo "  └─ Open WebUI（推薦） ────────────────────────────────────────"
    echo "     瀏覽器 → http://localhost:3000 → llama-server:${LLAMA_PORT}"
    echo "     內建：DuckDuckGo 搜尋（免費）、MCP 工具、RAG、多模型"
    echo "     類似 Unsloth Studio 的完整 Web 體驗"
    echo ""
    echo -e "  ${BOLD}Brave Search API（免費）：${NC}"
    echo "  · 申請：https://api.search.brave.com/app/keys"
    echo "  · 免費：2000 次/月"
    echo ""
    echo -e "  ${BOLD}mcp-server-fetch（免費，無 API）：${NC}"
    echo "  · 功能：fetch 任意 URL，讓 LLM 讀取網頁內容"
    echo "  · 自動安裝：uvx mcp-server-fetch"
    echo ""
}

# ─── 11. 主選單 ────────────────────────────────────────────────────────────
fn_main_menu() {
    fn_detect_hw

    echo ""
    echo -e "  ${BOLD}GPU：${GPU_NAME}  VRAM：${GPU_VRAM_MB}MB  RAM：${RAM_MB}MB  CPU：${CPU_THREADS}T${NC}"
    [[ "$CUDA_VER" == "13.2"* ]] 2>/dev/null && \
        err "CUDA 13.2 偵測！建議降級至 12.x 避免亂碼輸出"
    echo ""
    echo -e "  ${BOLD}📋 主選單：${NC}"
    echo "   A) 📦 安裝 / 更新 llama.cpp（CUDA 後端）"
    echo "   B) ⬇️  下載 Qwen3.6 模型（官方 Unsloth + 未審查變體）"
    echo "   C) ▶️  啟動 llama-server（思考模式 + 智能 CPU+GPU 分層）"
    echo "   D) 🔍 版本更新查詢"
    echo "   F) 🖥️  硬體摘要與模型推薦"
    echo "   G) 🌐 MCP 工具代理 / Open WebUI（網路搜尋 + 工具呼叫）"
    echo "   Z) 🚀 一鍵全流程（安裝 → 下載 → 啟動）"
    echo ""
    read -rp "  請選擇 [A-G / Z]：" CHOICE

    case "${CHOICE^^}" in
        A) fn_install ;;
        B) fn_download_model ;;
        C) fn_start_server ;;
        D) fn_check_updates ;;
        F) fn_hwinfo ;;
        G) fn_mcp_setup ;;
        Z) fn_install && fn_download_model && fn_start_server ;;
        *) warn "無效選項：$CHOICE" ;;
    esac
}

# ─── 入口 ───────────────────────────────────────────────────────────────────
clear
echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║  Qwen3.6 部署助手 · start-qwen36.sh ${SCRIPT_VERSION} (${SCRIPT_DATE})   ║"
echo "║  27B (Dense) · 35B-A3B (MoE+DeltaNet) · 官方 + 未審查      ║"
echo "║  官方文件：unsloth.ai/docs/models/qwen3.6                   ║"
echo "╚══════════════════════════════════════════════════════════════╝"

fn_main_menu

# ────────────────────────────────────────────────────────────────────────────
# Changelog
# | 版本  | 日期       | 內容                                                       |
# |-------|------------|-------------------------------------------------------------|
# | v1.1  | 2026-04-24 | 改用 uv 虛擬環境安裝 huggingface_hub（移除 pip 依賴）    |
# | v1.2  | 2026-04-24 | 改用 hf CLI（huggingface-cli 已廢棄）；fn_check_hf 自動   |
# |       |            | 安裝 standalone hf binary；保留 uv venv 選裝 hf_transfer  |
# | v1.3  | 2026-04-24 | 改用 uv tool install huggingface_hub 安裝 hf CLI；          |
# |       |            | 不再依賴 python3-venv / curl installer；                   |
# |       |            | --with hf_transfer 同步安裝加速套件                        |
# | v1.4  | 2026-04-24 | MoE VRAM 不足選單移除 -ngl 99 陷阱選項；DeltaNet/SSM 混合  |
# |       |            | 架構（35B-A3B）需 NGL 分層，僅 ffn_exps=CPU 無法防 OOM     |
# | v1.5  | 2026-04-24 | run-qwen36.sh 改為多行 \ 格式；export LLAMA_CACHE；        |
# |       |            | catalog 反查 HF repo → -hf repo:file（official/uncensored） |
# | v1.9  | 2026-04-24 | mmproj 智慧配對：依大小標識（9B/27B/35B-A3B）過濾，           |
# |       |            | 避免 flat 目錄下錯配 mmproj 導致 n_embd 不符（mismatch crash） |
# |       |            | 精確配對失敗時列出所有候選讓用戶手動選或跳過（不盲目 head -1）  |
# | v1.8  | 2026-04-24 | MODEL_CATALOG 加入精確 mmproj 配對檔名（HF API 確認）：     |
# |       |            |   unsloth 27B/35B-A3B → mmproj-F16.gguf                    |
# |       |            |   HauhauCS → mmproj-Qwen3.6-35B-A3B-Uncensored-            |
# |       |            |              HauhauCS-Aggressive-f16.gguf                  |
# |       |            |   LuffyTheFox B/C → mmproj-Qwen3.6-35B-A3B-Uncensored.f16.gguf |
# |       |            |   llmfan46 D → Qwen3.6-35B-A3B-mmproj-BF16.gguf（特殊）   |
# |       |            | fn_download_model 自動下載 mmproj（不再需要手動確認）      |
# |       |            | fn_start_server mmproj 偵測改為精確掃描 + 顯示大小         |
# | v1.7  | 2026-04-24 | 修正 run-qwen36.sh 使用 -m LOCAL_PATH（棄用 -hf REPO:FILE）  |
# |       |            | 避免每次啟動都重新連線 HuggingFace 導致 404 失敗            |
# |       |            | --chat-template-kwargs → --reasoning on/off（廢棄警告修正）  |
# | v1.6  | 2026-04-25 | 移除 --path 旗標，改用 llama-server 內建 Web UI              |
# |       |            | 新增 G) MCP 工具代理：Open WebUI（DuckDuckGo）+ MCP Proxy    |
# | v1.0  | 2026-04-24 | 初始版：Qwen3.6 27B + 35B-A3B 全模型下載、部署、啟動       |
# |       |            | 官方 Unsloth Dynamic 2.0（UD-Q4/Q2_K_XL）+ 4 種未審查模型 |
# |       |            | 思考模式：--chat-template-kwargs enable_thinking 正確控制   |
# |       |            | 4 種採樣參數 preset（官方建議），NGL 分層選單               |
# |       |            | 自動生成 run-qwen36.sh，OOM 偵測修復建議                   |
# |       |            | CUDA 13.2 警告，huggingface-cli 自動安裝，多選下載         |
# ────────────────────────────────────────────────────────────────────────────
