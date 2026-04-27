#!/usr/bin/env bash
# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ────────────────────────────────────────────────────────────────────────────
# start-llama.cpp-tq.sh  v2.0  (2026-04-27)
# TurboQuant (TQ) — KV Cache 壓縮部署助手
# Fork：TheTom/llama-cpp-turboquant  branch: feature/turboquant-kv-cache
# ────────────────────────────────────────────────────────────────────────────
# TurboQuant 是 KV Cache 專用壓縮技術（非模型權重量化）：
#   turbo4 / tq4_0  ≈ 4.25 bit  4x 壓縮  品質優先 ★推薦起步
#   turbo3 / tq3_0  ≈ 3.5  bit  5x 壓縮  最強壓縮（大模型幾乎無損）
#
# 效益（RTX 3060 12GB + 32GB RAM）：
#   35B-A3B @ q8_0   +  32K ctx → KV ~5.4GB，64K 不可能
#   35B-A3B @ turbo4 +  64K ctx → KV ~1.3GB，釋出 ~4GB 給模型層
#   35B-A3B @ turbo4 + 128K ctx → KV ~2.6GB，首次可跑 128K 長文
#   35B-A3B @ turbo3 + 256K ctx → KV ~2.7GB，極致長上下文
#
# ⚠️  注意事項：
#   - Flash Attention 必須開啟（否則效能大幅下降）
#   - 此 fork 尚未合併主線，與標準 llama.cpp 二進位不相容
#   - CUDA 13.2 已知輸出亂碼，建議 CUDA 12.x
#   - 思考模式使用 --reasoning on/off（取代廢棄的 --chat-template-kwargs）
# ────────────────────────────────────────────────────────────────────────────

# ─── 0. 設定區 ─────────────────────────────────────────────────────────────
SCRIPT_VERSION="v2.0"
SCRIPT_DATE="2026-04-27"

TQ_REPO="https://github.com/TheTom/llama-cpp-turboquant.git"
TQ_BRANCH="feature/turboquant-kv-cache"
TQ_DIR="${TQ_DIR:-$HOME/llama-cpp-tq}"
TQ_SERVER="$TQ_DIR/build/bin/llama-server"
TQ_CLI="$TQ_DIR/build/bin/llama-cli"
VERSION_FILE="$TQ_DIR/.tq-version"

: "${MODEL_DIR:=$HOME/models}"
MODELS_DIR="$MODEL_DIR"
RUN_SCRIPT="$HOME/run-llama-tq.sh"
HFCLI=""

# ─── 1. 色彩 / 輸出工具 ────────────────────────────────────────────────────
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
ok()   { echo -e "  ${GREEN}✅ $*${NC}"; }
err()  { echo -e "  ${RED}❌ $*${NC}"; }
warn() { echo -e "  ${YELLOW}⚠️  $*${NC}"; }
info() { echo -e "  ${CYAN}ℹ️  $*${NC}"; }
hdr()  { echo -e "\n${BOLD}${CYAN}$*${NC}"; }
die()  { err "$*"; exit 1; }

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

    [[ "${CUDA_VER:-}" == "13.2"* ]] && \
        warn "CUDA 13.2 偵測！已知輸出亂碼，強烈建議降級至 CUDA 12.x"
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
        else
            SUGGEST_NGL=99
        fi
    elif [ "${GPU_VRAM_MB:-0}" -gt 0 ] && [ "$model_size_mb" -gt 0 ]; then
        if (( usable_mb >= model_size_mb )); then
            SUGGEST_NGL=99
        else
            SUGGEST_NGL=$(( usable_mb * total_layers / model_size_mb ))
            [ "$SUGGEST_NGL" -lt 1 ] && SUGGEST_NGL=1
        fi
    fi
}

# ─── 4. uv + hf CLI ────────────────────────────────────────────────────────
fn_ensure_uv() {
    command -v uv &>/dev/null && return 0
    info "安裝 uv..."
    curl -LsSf https://astral.sh/uv/install.sh | sh
    export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
    source "$HOME/.local/bin/env" 2>/dev/null || true
    command -v uv &>/dev/null || die "uv 安裝失敗，請手動：curl -LsSf https://astral.sh/uv/install.sh | sh"
    ok "uv $(uv --version)"
}

fn_check_hf() {
    command -v hf &>/dev/null && { HFCLI="hf"; return 0; }
    [ -x "$HOME/.local/bin/hf" ] && { HFCLI="$HOME/.local/bin/hf"; export PATH="$HOME/.local/bin:$PATH"; return 0; }
    fn_ensure_uv || return 1
    info "安裝 hf CLI..."
    uv tool install huggingface_hub --with hf_transfer --quiet 2>/dev/null || \
    uv tool install huggingface_hub --quiet || { err "hf 安裝失敗"; return 1; }
    export PATH="$HOME/.local/bin:$PATH"
    command -v hf &>/dev/null && HFCLI="hf" || HFCLI="$HOME/.local/bin/hf"
    ok "hf CLI 就緒"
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
    "$HFCLI" download "$repo" --local-dir "$local_dir" \
        "${include_args[@]}" 2>&1 | grep -Ev "^(None|Fetching|Downloading|Resolving)$" || true
}

# ─── 5. 安裝 TurboQuant Fork ───────────────────────────────────────────────
fn_install_tq() {
    hdr "A. 📦 安裝 / 更新 TurboQuant Fork"

    # 顯示現狀
    if [ -x "$TQ_SERVER" ]; then
        local ver; ver=$("$TQ_SERVER" --version 2>/dev/null | head -1 || echo "未知")
        local git_hash; git_hash=$(git -C "$TQ_DIR" rev-parse --short HEAD 2>/dev/null || echo "未知")
        ok "已安裝：$TQ_SERVER  [$ver]  git:${git_hash}"
        read -rp "  重新編譯？[y/N]：" REINSTALL
        [ "${REINSTALL,,}" != "y" ] && return 0
    fi

    # 相依套件
    info "安裝編譯相依套件..."
    sudo apt-get update -qq 2>/dev/null || true
    sudo apt-get install -y pciutils build-essential cmake curl libcurl4-openssl-dev git 2>/dev/null || true

    # Clone / Update
    if [ ! -d "$TQ_DIR/.git" ]; then
        info "Clone TurboQuant fork → $TQ_DIR"
        git clone "$TQ_REPO" "$TQ_DIR" || die "clone 失敗，請確認 git 可存取 GitHub"
    else
        info "更新 TurboQuant fork..."
        git -C "$TQ_DIR" fetch origin
    fi

    # 切換分支
    git -C "$TQ_DIR" checkout "$TQ_BRANCH" 2>/dev/null || {
        warn "找不到分支 $TQ_BRANCH，嘗試使用 main..."
        git -C "$TQ_DIR" checkout main 2>/dev/null || \
        git -C "$TQ_DIR" checkout master 2>/dev/null || \
        die "無法切換至 $TQ_BRANCH，請確認 fork 分支名稱"
    }
    git -C "$TQ_DIR" pull --ff-only 2>/dev/null || true
    ok "分支：$(git -C "$TQ_DIR" branch --show-current 2>/dev/null)  hash:$(git -C "$TQ_DIR" rev-parse --short HEAD 2>/dev/null)"

    # CMAKE 建置
    local CMAKE_FLAGS="-DBUILD_SHARED_LIBS=OFF -DCMAKE_BUILD_TYPE=Release"
    if [ "$GPU_VENDOR" = "nvidia" ]; then
        CMAKE_FLAGS="$CMAKE_FLAGS -DGGML_CUDA=ON"
        info "NVIDIA GPU → CUDA 後端"
        [[ "${CUDA_VER:-}" == "13.2"* ]] && warn "CUDA 13.2 已知亂碼，建議降至 12.x 後再編譯"
    elif [ "$GPU_VENDOR" = "amd" ]; then
        CMAKE_FLAGS="$CMAKE_FLAGS -DGGML_HIPBLAS=ON"
        info "AMD GPU → ROCm/HIP 後端"
    else
        info "CPU-only 模式"
    fi

    cmake "$TQ_DIR" -B "$TQ_DIR/build" $CMAKE_FLAGS || die "cmake 配置失敗"
    cmake --build "$TQ_DIR/build" --config Release -j"$(nproc)" \
        --target llama-server llama-cli 2>&1 | tail -5
    
    [ -x "$TQ_SERVER" ] || die "編譯失敗：未找到 $TQ_SERVER"

    git -C "$TQ_DIR" rev-parse --short HEAD > "$VERSION_FILE" 2>/dev/null || true
    ok "TurboQuant 安裝完成：$TQ_SERVER"
    echo ""
    info "支援的 KV Cache 類型（turbo 系列）："
    "$TQ_SERVER" --help 2>&1 | grep -i "turbo\|tq3\|tq4" || \
        info "（執行 '$TQ_SERVER --help | grep -i turbo' 確認可用類型）"
}

# ─── 6. 模型目錄（同 start-qwen36.sh 共用下載的模型）────────────────────
# 格式：ID|顯示名稱|HF_repo|gguf_glob|mmproj_glob|arch|est_gb|layers|
declare -a MODEL_CATALOG=(
    "1 |[官方] Qwen3.6-27B  UD-Q4_K_XL ★推薦 (~18GB)  |unsloth/Qwen3.6-27B-GGUF         |*UD-Q4_K_XL*.gguf|mmproj-F16.gguf|dense|18|36|"
    "2 |[官方] Qwen3.6-27B  UD-Q2_K_XL  輕量  (~10GB)  |unsloth/Qwen3.6-27B-GGUF         |*UD-Q2_K_XL*.gguf|mmproj-F16.gguf|dense|10|36|"
    "3 |[官方] Qwen3.6-27B  Q4_K_M       通用  (~15GB)  |unsloth/Qwen3.6-27B-GGUF         |*Q4_K_M*.gguf    |mmproj-F16.gguf|dense|15|36|"
    "4 |[官方] Qwen3.6-35B-A3B UD-Q4_K_XL ★推薦 (~23GB)|unsloth/Qwen3.6-35B-A3B-GGUF     |*UD-Q4_K_XL*.gguf|mmproj-F16.gguf|moe  |23|40|"
    "5 |[官方] Qwen3.6-35B-A3B UD-Q2_K_XL  輕量 (~16GB) |unsloth/Qwen3.6-35B-A3B-GGUF     |*UD-Q2_K_XL*.gguf|mmproj-F16.gguf|moe  |16|40|"
    "6 |[官方] Qwen3.6-35B-A3B Q4_K_M       通用 (~21GB) |unsloth/Qwen3.6-35B-A3B-GGUF     |*Q4_K_M*.gguf    |mmproj-F16.gguf|moe  |21|40|"
    "7 |[未審查★] HauhauCS Aggressive Q4_K_P ★推薦 (~23GB)|HauhauCS/Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive|*Q4_K_P*.gguf|mmproj-Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive-f16.gguf|moe|23|40|"
    "8 |[未審查]  HauhauCS Aggressive Q4_K_M       (~21GB)|HauhauCS/Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive|*Q4_K_M*.gguf|mmproj-Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive-f16.gguf|moe|21|40|"
    "9 |[未審查]  HauhauCS Aggressive IQ3_M  輕量  (~15GB)|HauhauCS/Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive|*IQ3_M*.gguf |mmproj-Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive-f16.gguf|moe|15|40|"
    "A |[未審查+] LuffyTheFox Wasserstein Q4_K_P  (~23GB)|LuffyTheFox/Qwen3.6-35B-A3B-Uncensored-Wasserstein-GGUF|*Q4_K_P*.gguf|mmproj-Qwen3.6-35B-A3B-Uncensored.f16.gguf|moe|23|40|"
    "B |[未審查]  Heretic (llmfan46)  Q4_K_M      (~21GB)|llmfan46/Qwen3.6-35B-A3B-uncensored-heretic-GGUF|*Q4_K_M*.gguf|Qwen3.6-35B-A3B-mmproj-BF16.gguf|moe|21|40|"
    # ── Gemma-4 26B-A4B（Google MoE，Vision，TQ 長上下文效益顯著）────────────
    "C |[官方] Gemma-4-26B-A4B UD-Q4_K_XL ★推薦 (~17GB)|unsloth/gemma-4-26B-A4B-it-GGUF|*UD-Q4_K_XL*.gguf|mmproj-BF16.gguf|moe|17|46|"
    "D |[官方] Gemma-4-26B-A4B Q4_K_M      通用  (~16GB)|unsloth/gemma-4-26B-A4B-it-GGUF|*Q4_K_M*.gguf    |mmproj-BF16.gguf|moe|16|46|"
    "E |[官方] Gemma-4-26B-A4B UD-Q2_K_XL  輕量  (~10GB)|unsloth/gemma-4-26B-A4B-it-GGUF|*UD-Q2_K_XL*.gguf|mmproj-BF16.gguf|moe|10|46|"
    "F |[未審查★] Gemma-4-26B-A4B uncensored Q4_K_M (~16GB)|TrevorJS/gemma-4-26B-A4B-it-uncensored-GGUF|*Q4_K_M*.gguf||moe|16|46|"
    # ── Gemma-4 E4B（4B 高效，Vision）──────────────────────────────────────
    "G |[官方] Gemma-4-E4B UD-Q4_K_XL  ★推薦  (~4GB)|unsloth/gemma-4-E4B-it-GGUF|*UD-Q4_K_XL*.gguf|mmproj-BF16.gguf|dense|4|18|"
    "H |[官方] Gemma-4-E4B Q4_K_M       通用   (~4GB)|unsloth/gemma-4-E4B-it-GGUF|*Q4_K_M*.gguf    |mmproj-BF16.gguf|dense|4|18|"
    "I |[官方] Gemma-4-E4B IQ4_NL       極輕   (~3GB)|unsloth/gemma-4-E4B-it-GGUF|*IQ4_NL*.gguf    |mmproj-BF16.gguf|dense|3|18|"
    "J |[未審查★] Gemma-4-E4B OBLITERATED Q4_K_M (~4GB)|Abiray/gemma-4-E4B-it-OBLITERATED-GGUF|*Q4_K_M*.gguf||dense|4|18|"
    # ── Gemma-4 31B（31B Dense，≈17-19GB）──────────────────────────────────
    "K |[備選] bartowski Gemma-4-31B Q4_K_M   (~19GB)|bartowski/google_gemma-4-31B-it-GGUF|*Q4_K_M*.gguf|mmproj-google_gemma-4-31B*.gguf|dense|19|46|"
    "L |[未審查★] TrevorJS Gemma-4-E4B uncensored Q4_K_M (~4GB)|TrevorJS/gemma-4-E4B-it-uncensored-GGUF|*Q4_K_M*.gguf||dense|4|18|"
    "X |自訂 HuggingFace repo（手動輸入）||||||||"
)

# ─── 7. 下載模型 ───────────────────────────────────────────────────────────
fn_download_model() {
    hdr "B. ⬇️  下載模型（可與 start-qwen36.sh 共用 ~/models）"
    mkdir -p "$MODELS_DIR"
    fn_check_hf || return 1

    echo ""
    echo -e "  ${BOLD}可用模型（可下載 / 已有請直接選 C 啟動）：${NC}"
    for entry in "${MODEL_CATALOG[@]}"; do
        local mid mname
        mid=$(echo "$entry" | cut -d'|' -f1 | tr -d ' ')
        mname=$(echo "$entry" | cut -d'|' -f2)
        printf "  %3s) %s\n" "$mid" "$mname"
    done
    echo ""
    read -rp "  選擇模型 [1-B/X]（可多選，空格分隔，Enter 跳過）：" CHOICES

    [ -z "$CHOICES" ] && return 0

    for CHOICE in $CHOICES; do
        [ "${CHOICE^^}" = "X" ] && {
            read -rp "  HuggingFace repo：" CUSTOM_REPO
            read -rp "  GGUF glob（如 *Q4_K_M*.gguf）：" CUSTOM_GLOB
            read -rp "  mmproj glob（留空跳過）：" CUSTOM_MMPROJ
            local LOCAL_DIR="$MODELS_DIR/$(basename "$CUSTOM_REPO")"
            mkdir -p "$LOCAL_DIR"
            fn_hf_download "$CUSTOM_REPO" "$LOCAL_DIR" "$CUSTOM_GLOB" "$CUSTOM_MMPROJ"
            ok "完成：$LOCAL_DIR"
            continue
        }

        local SELECTED_ENTRY=""
        for entry in "${MODEL_CATALOG[@]}"; do
            local mid; mid=$(echo "$entry" | cut -d'|' -f1 | tr -d ' ')
            [ "${CHOICE^^}" = "${mid^^}" ] && { SELECTED_ENTRY="$entry"; break; }
        done

        [ -z "$SELECTED_ENTRY" ] && { err "無效：$CHOICE"; continue; }

        IFS='|' read -r mid mname repo gguf_glob mmproj_glob arch est_gb layers _ <<< "$SELECTED_ENTRY"
        repo="${repo// /}"; gguf_glob="${gguf_glob// /}"; mmproj_glob="${mmproj_glob// /}"
        local LOCAL_DIR="$MODELS_DIR/$(basename "$repo")"
        mkdir -p "$LOCAL_DIR"

        info "下載：$mname"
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

# ─── 8. TurboQuant KV Cache 模式選單 ──────────────────────────────────────
fn_select_tq_mode() {
    echo ""
    echo -e "  ${BOLD}════ TurboQuant KV Cache 壓縮模式 ══════════════════════════${NC}"
    echo ""
    echo "  1) turbo4 / turbo4  ★ 推薦   ~4.25bit / ~4.25bit  4x 壓縮，品質優先"
    echo "  2) turbo4 / turbo3             ~4.25bit / ~3.5bit   非對稱，K 穩定 V 壓縮"
    echo "  3) turbo3 / turbo3             ~3.5bit  / ~3.5bit   5x 壓縮，極致長上下文"
    echo "  4) q8_0   / turbo4   驗證用    8bit     / ~4.25bit  標準 K，TQ V（對比測試）"
    echo "  5) 自訂（手動輸入 K/V 類型）"
    echo ""

    local vram_usable=$(( GPU_VRAM_MB * 82 / 100 ))
    echo -e "  ${CYAN}💡 VRAM：${GPU_VRAM_MB}MB（可用 ~${vram_usable}MB）  RAM：${RAM_MB}MB${NC}"
    echo ""

    read -rp "  TQ 模式 [1-5]（Enter = 1）：" TQ_CHOICE
    case "${TQ_CHOICE:-1}" in
        1) TQ_CACHE_K="turbo4"; TQ_CACHE_V="turbo4" ;;
        2) TQ_CACHE_K="turbo4"; TQ_CACHE_V="turbo3" ;;
        3) TQ_CACHE_K="turbo3"; TQ_CACHE_V="turbo3" ;;
        4) TQ_CACHE_K="q8_0";   TQ_CACHE_V="turbo4" ;;
        5)
            read -rp "  K Cache 類型（turbo3/turbo4/tq3_0/tq4_0/q8_0）[Enter=turbo4]：" TQ_CACHE_K
            read -rp "  V Cache 類型（turbo3/turbo4/tq3_0/tq4_0/q8_0）[Enter=turbo4]：" TQ_CACHE_V
            TQ_CACHE_K="${TQ_CACHE_K:-turbo4}"
            TQ_CACHE_V="${TQ_CACHE_V:-turbo4}"
            ;;
        *) TQ_CACHE_K="turbo4"; TQ_CACHE_V="turbo4" ;;
    esac
    ok "KV Cache：--cache-type-k ${TQ_CACHE_K}  --cache-type-v ${TQ_CACHE_V}"
}

# ─── 9. Context 大小選單（TQ 強項：長上下文）──────────────────────────────
fn_select_context() {
    local tq_k="${TQ_CACHE_K:-turbo4}"
    local bit_rate; [[ "$tq_k" == *3* ]] && bit_rate=3.5 || bit_rate=4.25
    # KV Cache VRAM 估算（每個 token 約 = 2 * layers * head_dim * 2 bytes / 壓縮比）
    # 35B-A3B: 40 layers, head_dim=128, heads=64 → 每 token 每層約 16KB（q8_0）
    # turbo4 ≈ q8_0 × (4.25/8) = 0.53x；turbo3 ≈ 0.44x
    local compress_ratio; [[ "$tq_k" == *3* ]] && compress_ratio=44 || compress_ratio=53
    # 估算（MB）= ctx_tokens * 40 * 2 * 16384 / 1024 / 1024 * compress_ratio / 100
    local ctx32k_mb=$(( 32768 * 40 * 2 * 16 / 1024 * compress_ratio / 100 ))
    local ctx64k_mb=$(( 65536 * 40 * 2 * 16 / 1024 * compress_ratio / 100 ))
    local ctx128k_mb=$(( 131072 * 40 * 2 * 16 / 1024 * compress_ratio / 100 ))
    local ctx256k_mb=$(( 262144 * 40 * 2 * 16 / 1024 * compress_ratio / 100 ))

    echo ""
    echo -e "  ${BOLD}════ Context 大小（TQ ${tq_k} KV Cache 估算）══════════════════${NC}"
    printf "  1)  32K  ( 32768)  KV ≈ %4dMB\n" "$ctx32k_mb"
    printf "  2) ★64K  ( 65536)  KV ≈ %4dMB  ← TQ 推薦起點\n" "$ctx64k_mb"
    printf "  3)  128K (131072)  KV ≈ %4dMB\n" "$ctx128k_mb"
    printf "  4)  256K (262144)  KV ≈ %4dMB  （需充足 RAM）\n" "$ctx256k_mb"
    echo "  5)  自訂"
    echo ""
    echo -e "  ${CYAN}💡 思考模式建議至少 32768；長文/分析建議 64K+${NC}"
    echo ""

    read -rp "  Context 大小 [1-5]（Enter = 2 = 64K）：" CTX_CHOICE
    case "${CTX_CHOICE:-2}" in
        1) CTX_SIZE=32768  ;;
        2) CTX_SIZE=65536  ;;
        3) CTX_SIZE=131072 ;;
        4) CTX_SIZE=262144 ;;
        5)
            read -rp "  Context tokens（建議 2 的冪次方）[Enter=65536]：" CTX_SIZE
            CTX_SIZE="${CTX_SIZE:-65536}"
            ;;
        *) CTX_SIZE=65536 ;;
    esac
    ok "Context：$CTX_SIZE tokens"
}

# ─── 10. 啟動伺服器 ─────────────────────────────────────────────────────────
fn_start_server() {
    hdr "C. ▶️  啟動 TurboQuant llama-server"

    if [ ! -x "$TQ_SERVER" ]; then
        err "找不到 $TQ_SERVER"
        info "請先執行 A) 安裝 TurboQuant Fork"
        return 1
    fi

    # 驗證 turbo 支援
    if ! "$TQ_SERVER" --help 2>&1 | grep -qi "turbo\|tq3\|tq4"; then
        warn "此版本可能不支援 turbo KV cache 類型"
        warn "請確認 branch: $TQ_BRANCH 已正確建置"
        read -rp "  繼續？[y/N]：" CONT
        [ "${CONT,,}" != "y" ] && return 0
    fi

    # 掃描本機模型
    mkdir -p "$MODELS_DIR"
    mapfile -t FOUND_MODELS < <(find "$MODELS_DIR" -name "*.gguf" ! -name "*mmproj*" | sort)

    if [ ${#FOUND_MODELS[@]} -eq 0 ]; then
        warn "在 $MODELS_DIR 找不到任何 .gguf 模型，請先執行 B) 下載"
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

    # mmproj 偵測（智慧配對：依模型大小標識過濾，避免 n_embd 不符）
    local MODEL_DIR; MODEL_DIR=$(dirname "$MODEL_PATH")
    local MODEL_BASE; MODEL_BASE=$(basename "$MODEL_PATH" .gguf)
    local MMPROJ_FILE=""
    # 提取大小標識（9B, 27B, 35B, 35B-A3B 等）
    local SIZE_TOKEN; SIZE_TOKEN=$(echo "$MODEL_BASE" | grep -oE '[0-9]+(\.[0-9]+)?B(-A[0-9]+B)?' | head -1)

    # 第一優先：依大小標識精確配對
    if [ -n "$SIZE_TOKEN" ]; then
        MMPROJ_FILE=$(find "$MODEL_DIR" -maxdepth 1 \( -name "mmproj-*.gguf" -o -name "*mmproj*.gguf" \) 2>/dev/null \
            | grep -iE "${SIZE_TOKEN//./\\.}" | sort | head -1)
    fi

    # 第二：精確配對失敗 → 列出所有候選由用戶選擇（不盲目 head -1）
    if [ -z "$MMPROJ_FILE" ]; then
        local -a _MM_CANDS
        mapfile -t _MM_CANDS < <(find "$MODEL_DIR" -maxdepth 1 \( -name "mmproj-*.gguf" -o -name "*mmproj*.gguf" \) 2>/dev/null | sort)
        if [ ${#_MM_CANDS[@]} -gt 0 ]; then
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
        info "偵測到 Vision mmproj：$(basename "$MMPROJ_FILE") (${mm_sz})"
        read -rp "  啟用 Vision 投影器？[Y/n]：" USE_MM
        [ "${USE_MM,,}" = "n" ] && MMPROJ_FILE=""
    fi

    # 架構 & NGL
    local TOTAL_LAYERS=40
    [[ "$MODEL_NAME" =~ -27B ]] && TOTAL_LAYERS=36
    fn_calc_ngl "$MODEL_PATH" "$TOTAL_LAYERS"

    # NGL 選單
    echo ""
    echo -e "  ${BOLD}════ CPU/GPU 分層方案 ══════════════════════════════════════${NC}"
    echo -e "  GPU：${GPU_NAME}  VRAM：${GPU_VRAM_MB}MB  RAM：${RAM_MB}MB  CPU：${CPU_THREADS}T"
    local USER_NGL="$SUGGEST_NGL"

    if [ "$IS_MOE" -eq 1 ]; then
        local ngl_calc=$SUGGEST_NGL
        local ngl_lo=$(( ngl_calc / 2 )); (( ngl_lo < 1 )) && ngl_lo=1
        echo -e "  ${YELLOW}🔀 MoE 架構 → Expert 層 offload 至 CPU${NC}"
        echo ""
        echo "  1) 🧠 NGL+Expert ★  -ngl ${ngl_calc} -ot ffn_exps=CPU  [預設]"
        echo "  2) ⚖️  NGL 均衡       -ngl ${ngl_calc}  （無 Expert offload）"
        echo "  3) 💾 保守           -ngl ${ngl_lo} -ot ffn_exps=CPU"
        echo "  4) ✏️  自訂"
        echo ""
        read -rp "  分層方案 [1-4]（Enter = 1）：" PRESET
        case "${PRESET:-1}" in
            1) USER_NGL=$ngl_calc; MOE_EXTRA_FLAGS="-ot ffn_exps=CPU" ;;
            2) USER_NGL=$ngl_calc; MOE_EXTRA_FLAGS="" ;;
            3) USER_NGL=$ngl_lo;   MOE_EXTRA_FLAGS="-ot ffn_exps=CPU" ;;
            4) read -rp "  NGL 值：" USER_NGL; USER_NGL="${USER_NGL:-$ngl_calc}"
               read -rp "  Expert offload CPU？[Y/n]：" ECO
               [ "${ECO,,}" = "n" ] && MOE_EXTRA_FLAGS="" ;;
        esac
    else
        local ngl_hi=$SUGGEST_NGL
        local ngl_mid=$(( ngl_hi * 3 / 4 ))
        local ngl_lo=$(( ngl_hi / 2 )); (( ngl_lo < 1 )) && ngl_lo=1
        echo ""
        echo "  1) 🚀 最大 GPU  -ngl ${ngl_hi}  [預設]"
        echo "  2) ⚖️  均衡      -ngl ${ngl_mid}"
        echo "  3) 💾 保守      -ngl ${ngl_lo}"
        echo "  4) 🐌 全 CPU    -ngl 0"
        echo "  5) ✏️  自訂"
        echo ""
        read -rp "  分層方案 [1-5]（Enter = 1）：" PRESET
        case "${PRESET:-1}" in
            1) USER_NGL=$ngl_hi  ;;
            2) USER_NGL=$ngl_mid ;;
            3) USER_NGL=$ngl_lo  ;;
            4) USER_NGL=0 ;;
            5) read -rp "  NGL 值：" USER_NGL; USER_NGL="${USER_NGL:-$ngl_hi}" ;;
        esac
    fi
    ok "NGL：${USER_NGL}${MOE_EXTRA_FLAGS:+  ${MOE_EXTRA_FLAGS}}"

    # TQ KV Cache 模式選單
    fn_select_tq_mode

    # Context 大小選單
    fn_select_context

    # 思考模式 & 採樣
    echo ""
    echo -e "  ${BOLD}════ 思考模式 & 採樣（Qwen3.6 官方建議）══════════════════${NC}"
    echo ""
    echo "  1) 🧠 思考·通用      temp=1.0  top_p=0.95  top_k=20  presence=1.5  [預設]"
    echo "  2) 💻 思考·精確程式  temp=0.6  top_p=0.95  top_k=20  presence=0.0"
    echo "  3) 💬 無思考·通用    temp=0.7  top_p=0.8   top_k=20  presence=1.5"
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

    local REASONING_FLAG; [ "$ENABLE_THINKING" = "true" ] && REASONING_FLAG="on" || REASONING_FLAG="off"

    # Parallel & Port
    echo ""
    local DEFAULT_PARALLEL=4
    (( USER_NGL < 99 )) && DEFAULT_PARALLEL=1
    read -rp "  並行槽 --parallel [Enter = ${DEFAULT_PARALLEL}]：" USER_PAR
    local PARALLEL_N="${USER_PAR:-$DEFAULT_PARALLEL}"
    read -rp "  服務埠號 [Enter = 8080]：" USER_PORT
    local PORT="${USER_PORT:-8080}"

    # 組合 CMD（--cache-type-k/v TQ 旗標，--flash-attn 強制開啟）
    local MODEL_ALIAS; MODEL_ALIAS="$(basename "$(dirname "$MODEL_PATH")")/$(basename "$MODEL_PATH" .gguf)"

    local -a CMD=(
        "$TQ_SERVER"
        -m "$MODEL_PATH"
        --host 0.0.0.0
        --port "$PORT"
        -c "$CTX_SIZE"
        -ngl "$USER_NGL"
        --jinja
        --flash-attn on
        --cache-type-k "$TQ_CACHE_K"
        --cache-type-v "$TQ_CACHE_V"
        --parallel "$PARALLEL_N"
        -t "$CPU_THREADS"
        --alias "$MODEL_ALIAS"
        --temp "$TEMP"
        --top-p "$TOP_P"
        --top-k "$TOP_K"
        --min-p "$MIN_P"
        --presence-penalty "$PRESENCE_PENALTY"
        --reasoning "$REASONING_FLAG"
    )
    [ -n "$MOE_EXTRA_FLAGS" ] && CMD+=($MOE_EXTRA_FLAGS)
    [ -n "$MMPROJ_FILE" ]     && CMD+=(--mmproj "$MMPROJ_FILE")

    # 確認
    echo ""
    echo -e "  ${CYAN}啟動指令：${NC}"
    echo "  ${CMD[*]}" | fold -s -w 90
    echo ""
    read -rp "  確認啟動？[Y/n]：" CONFIRM
    [ "${CONFIRM,,}" = "n" ] && { warn "取消"; return 0; }

    # 生成 run-llama-tq.sh（直接用 -m LOCAL_PATH，不需聯網）
    {
        echo '#!/usr/bin/env bash'
        echo "# run-llama-tq.sh — 自動生成 by start-llama.cpp-tq.sh ${SCRIPT_VERSION}"
        echo "# 模型：$MODEL_NAME"
        echo "# 生成：$(date '+%Y-%m-%d %H:%M:%S')"
        echo "# TQ：--cache-type-k ${TQ_CACHE_K}  --cache-type-v ${TQ_CACHE_V}"
        echo "# NGL：$USER_NGL  分層：${MOE_EXTRA_FLAGS:-無}  Context：$CTX_SIZE"
        echo "# Parallel：$PARALLEL_N  Port：$PORT  Thinking：$ENABLE_THINKING"
        echo ""
        echo "export LLAMA_CACHE=\"$MODELS_DIR\""
        [ "$GPU_VENDOR" = "nvidia" ] && \
            echo "export LD_LIBRARY_PATH=\"$TQ_DIR:\${LD_LIBRARY_PATH:-}\""
        echo ""
        printf 'exec %q' "${CMD[0]}"
        local _i=1
        while [ "$_i" -lt "${#CMD[@]}" ]; do
            local _a="${CMD[$_i]}"
            local _nx="${CMD[$(( _i + 1 ))]:-}"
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

    # 啟動
    hdr "🚀 啟動 TurboQuant llama-server（${MODEL_NAME}）"
    echo -e "  ${GREEN}Web UI： http://localhost:$PORT${NC}"
    echo -e "  ${GREEN}API：    http://localhost:$PORT/v1${NC}"
    echo -e "  ${CYAN}OpenAI： base_url=http://localhost:$PORT/v1  api_key=''${NC}"
    echo -e "  ${BOLD}KV Cache：${TQ_CACHE_K}/${TQ_CACHE_V}  Context：${CTX_SIZE}  Flash Attn：ON${NC}"
    [ "$ENABLE_THINKING" = "true" ] && \
        echo -e "  ${YELLOW}思考模式：ON${NC}" || \
        echo -e "  ${CYAN}思考模式：OFF${NC}"
    echo -e "  ${YELLOW}按 Ctrl+C 停止服務${NC}"
    echo ""

    [ "$GPU_VENDOR" = "nvidia" ] && \
        export LD_LIBRARY_PATH="$TQ_DIR:${LD_LIBRARY_PATH:-}"

    "${CMD[@]}"
    local EXIT_CODE=$?

    if [ "$EXIT_CODE" -ne 0 ] && [ "$EXIT_CODE" -ne 130 ]; then
        echo ""
        err "llama-server 異常退出（exit: $EXIT_CODE）"
        warn "💡 TurboQuant 疑難排解："
        echo "   - OOM：先用 turbo4（壓縮率低但更穩定），再嘗試 turbo3"
        echo "   - 品質問題：改用 turbo4/turbo4（非對稱 K/V）"
        echo "   - 不支援 turbo 類型：確認已切換至 $TQ_BRANCH 分支並重新編譯"
        echo "   - CUDA 問題：確認 CUDA 12.x（13.2 有亂碼 bug）"
    fi
}

# ─── 11. 版本更新查詢 ─────────────────────────────────────────────────────
fn_check_updates() {
    hdr "D. 🔍 TurboQuant Fork 版本資訊"

    # 本機版本
    if [ -d "$TQ_DIR/.git" ]; then
        local local_hash; local_hash=$(git -C "$TQ_DIR" rev-parse --short HEAD 2>/dev/null || echo "未知")
        local local_branch; local_branch=$(git -C "$TQ_DIR" branch --show-current 2>/dev/null || echo "未知")
        ok "本機：branch=${local_branch}  hash=${local_hash}  路徑=${TQ_DIR}"
    else
        warn "TurboQuant 尚未安裝（$TQ_DIR 不存在）"
    fi

    if [ -x "$TQ_SERVER" ]; then
        ok "llama-server：$("$TQ_SERVER" --version 2>/dev/null | head -1 || echo "未知")"
        # 確認 turbo 類型是否支援
        if "$TQ_SERVER" --help 2>&1 | grep -qi "turbo"; then
            ok "TurboQuant KV Cache 支援：✅"
            "$TQ_SERVER" --help 2>&1 | grep -i "turbo\|tq3\|tq4" | sed 's/^/    /'
        else
            warn "此版本可能不支援 turbo KV cache 類型"
        fi
    fi

    # 遠端最新 commit
    echo ""
    info "查詢遠端最新 commit..."
    if command -v git &>/dev/null && command -v curl &>/dev/null; then
        local remote_info
        remote_info=$(curl -sL --max-time 8 \
            "https://api.github.com/repos/TheTom/llama-cpp-turboquant/branches/$TQ_BRANCH" \
            2>/dev/null | grep -oP '"sha":\s*"\K[0-9a-f]{7}' | head -1 || echo "")
        if [ -n "$remote_info" ]; then
            ok "遠端最新：${remote_info}  (branch: $TQ_BRANCH)"
        else
            warn "無法查詢遠端（網路問題或 fork 名稱已變更）"
            info "請手動確認：https://github.com/TheTom/llama-cpp-turboquant"
        fi
    fi

    echo ""
    info "標準 llama.cpp 主線（不含 TurboQuant）最新版："
    curl -sL --max-time 8 "https://api.github.com/repos/ggml-org/llama.cpp/releases/latest" \
        2>/dev/null | grep -oP '"tag_name":\s*"\K[^"]+' | head -1 | \
        sed 's/^/  /' || warn "無法查詢 llama.cpp 版本"
}

# ─── 12. 硬體摘要 ──────────────────────────────────────────────────────────
fn_hardware_info() {
    hdr "F. 🖥️  硬體摘要與 TurboQuant 建議"

    echo ""
    echo -e "  ${BOLD}硬體環境：${NC}"
    echo "  GPU ：$GPU_NAME"
    echo "  VRAM：${GPU_VRAM_MB}MB  可用 VRAM：$(( GPU_VRAM_MB * 82 / 100 ))MB（82% 估算）"
    echo "  RAM ：${RAM_MB}MB  CPU：${CPU_THREADS} threads"
    [ -n "${CUDA_VER:-}" ] && echo "  CUDA：$CUDA_VER"
    echo ""

    echo -e "  ${BOLD}TurboQuant 壓縮比較（35B-A3B 模型，40 層）：${NC}"
    printf "  %-12s  %-8s  %-10s  %-10s  %-10s  %-10s\n" "KV 類型" "bit" "32K ctx" "64K ctx" "128K ctx" "256K ctx"
    printf "  %-12s  %-8s  %-10s  %-10s  %-10s  %-10s\n" "------------" "----" "--------" "--------" "---------" "---------"
    for kv_type in "q8_0:8:100" "turbo4:4.25:53" "turbo3:3.5:44"; do
        IFS=: read -r kv_name kv_bit kv_ratio <<< "$kv_type"
        local k32=$(( 32768 * 40 * 2 * 16 / 1024 * kv_ratio / 100 ))
        local k64=$(( 65536 * 40 * 2 * 16 / 1024 * kv_ratio / 100 ))
        local k128=$(( 131072 * 40 * 2 * 16 / 1024 * kv_ratio / 100 ))
        local k256=$(( 262144 * 40 * 2 * 16 / 1024 * kv_ratio / 100 ))
        printf "  %-12s  %-8s  %6dMB    %6dMB    %6dMB    %6dMB\n" \
            "$kv_name" "${kv_bit}bit" "$k32" "$k64" "$k128" "$k256"
    done

    echo ""
    echo -e "  ${CYAN}💡 RTX 3060 12GB 實用建議：${NC}"
    echo "  - Qwen3.6 35B-A3B Q4_K_P (~23GB)：-ngl 19 -ot ffn_exps=CPU"
    echo "    → q8_0:   64K ctx 不可行（KV 超 VRAM）"
    echo "    → turbo4: 64K ctx KV ≈ 1.4GB ✅，128K ctx KV ≈ 2.8GB ✅"
    echo "    → turbo3: 256K ctx KV ≈ 2.7GB ✅（極致長上下文）"
    echo ""
    echo "  - Qwen3.6 27B Q4_K_M (~16GB)：NGL 可更高（Dense 36 層）"
    echo "    → turbo4: 128K ctx KV ≈ 1.8GB ✅"
    echo ""
    echo "  - Gemma-4-26B-A4B Q4_K_M (~16GB)：MoE 46 層，Vision 模型"
    echo "    → turbo4: 64K ctx KV ≈ 2.5GB ✅，128K ctx KV ≈ 5.0GB ⚠️"
    echo "    → turbo3: 64K ctx KV ≈ 2.1GB ✅（建議配置）"
    echo ""
    echo "  - Gemma-4-E4B Q4_K_M (~4GB)：Dense 18 層，Vision 模型，VRAM 幾乎全空"
    echo "    → turbo4/turbo3: 256K ctx KV < 1GB ✅（長文最佳選擇）"
    echo ""
    echo -e "  ${YELLOW}⚠️  KV Cache 佔用 VRAM；模型層同樣佔 VRAM → 需加總計算${NC}"
    echo "     建議：先選 turbo4 @ 64K 測試穩定性，再逐步加大 context"
}

# ─── 13. MCP 工具代理（與 start-qwen36.sh 相同）──────────────────────────
fn_mcp_setup() {
    hdr "G. 🌐 MCP 工具代理 / Open WebUI"
    local LOCAL_IP; LOCAL_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || echo "localhost")
    echo ""
    echo "  1) 🐳 Open WebUI（推薦）— Docker / pip，內建 DuckDuckGo，無需 API key"
    echo "  2) 🔌 MCP Proxy（輕量）— uv 安裝，Brave Search + mcp-server-fetch"
    echo "  3) 📖 架構說明"
    echo ""
    read -rp "  選擇 [1-3]（Enter = 跳過）：" MCP_CHOICE

    case "${MCP_CHOICE:-}" in
        1) fn_install_openwebui "${LLAMA_PORT:-8080}" ;;
        2) fn_install_mcp_proxy "${LLAMA_PORT:-8080}" ;;
        3) fn_mcp_help "${LLAMA_PORT:-8080}" ;;
    esac
}

fn_install_openwebui() {
    local base_port="${1:-8080}"
    local OWUI_PORT=$(( base_port + 920 ))
    hdr "Open WebUI 安裝"
    info "llama-server API：http://localhost:${base_port}/v1"
    info "Open WebUI 目標：http://localhost:${OWUI_PORT}"

    if command -v docker &>/dev/null && docker info &>/dev/null 2>&1; then
        info "使用 Docker 安裝..."
        docker run -d \
            --name open-webui-tq \
            --add-host=host.docker.internal:host-gateway \
            -p "${OWUI_PORT}:8080" \
            -e WEBUI_AUTH=False \
            -e OPENAI_API_BASE_URL="http://host.docker.internal:${base_port}/v1" \
            -e OPENAI_API_KEY=sk-nokey \
            -v open-webui:/app/backend/data \
            --restart always \
            ghcr.io/open-webui/open-webui:main && \
        ok "Open WebUI 啟動中，稍後訪問：http://localhost:${OWUI_PORT}" || \
        warn "Docker 啟動失敗，嘗試 pip 安裝..."
    else
        fn_ensure_uv
        info "使用 uv 安裝 open-webui..."
        WEBUI_AUTH=False DATA_DIR="$HOME/.open-webui" \
        OPENAI_API_BASE_URL="http://localhost:${base_port}/v1" \
        uvx open-webui serve --port "$OWUI_PORT" &
        ok "Open WebUI 啟動：http://localhost:${OWUI_PORT}"
    fi
    echo ""
    echo -e "  ${CYAN}設定 DuckDuckGo 搜尋：Settings → Web Search → Enable → DuckDuckGo → Save${NC}"
}

fn_install_mcp_proxy() {
    local base_port="${1:-8080}"
    local proxy_port=$(( base_port + 1 ))
    hdr "MCP Proxy 安裝（DaveBben/mcp-proxy-for-llama.cpp）"

    fn_ensure_uv || return 1
    local PROXY_DIR="$HOME/mcp-proxy-llama"

    if [ ! -d "$PROXY_DIR/.git" ]; then
        git clone https://github.com/DaveBben/mcp-proxy-for-llama.cpp.git "$PROXY_DIR" || \
            { err "clone 失敗"; return 1; }
    fi

    ( cd "$PROXY_DIR" && uv sync ) || { err "uv sync 失敗"; return 1; }

    mkdir -p "$HOME/.config/mcp"
    cat > "$HOME/.config/mcp/mcp_config.json" << 'MCPEOF'
{
  "mcpServers": {
    "fetch": {
      "command": "uvx",
      "args": ["mcp-server-fetch"]
    }
  }
}
MCPEOF

    cat > "$HOME/start-mcp-proxy.sh" << EOF
#!/usr/bin/env bash
# MCP Proxy for TurboQuant llama-server
export PATH="\$HOME/.local/bin:\$PATH"
cd "$PROXY_DIR"
uv run python src/llama_mcp_proxy/main.py \\
    --enable_mcp=true \\
    --openai_api_base_url=http://localhost:${base_port}/v1 \\
    --port=${proxy_port} \\
    --mcp_config_path="\$HOME/.config/mcp/mcp_config.json"
EOF
    chmod +x "$HOME/start-mcp-proxy.sh"
    ok "MCP Proxy 已設定"
    info "啟動：bash ~/start-mcp-proxy.sh"
    info "用戶端連線：http://localhost:${proxy_port}/v1"
}

fn_mcp_help() {
    local port="${1:-8080}"
    echo ""
    echo -e "  ${BOLD}TurboQuant + MCP 架構圖${NC}"
    echo "  ┌─ 直連（無工具）──────────────────────────────────────────┐"
    echo "  │  瀏覽器 → http://localhost:${port}  （llama-server 內建 UI）   │"
    echo "  └──────────────────────────────────────────────────────────┘"
    echo "  ┌─ MCP Proxy（輕量工具）────────────────────────────────────┐"
    echo "  │  用戶端 → localhost:$(( port+1 ))/v1 → MCP Proxy → llama-server     │"
    echo "  │  工具：mcp-server-fetch（抓網頁），Brave Search（搜尋）   │"
    echo "  └──────────────────────────────────────────────────────────┘"
    echo "  ┌─ Open WebUI（完整 UI）─────────────────────────────────────┐"
    echo "  │  瀏覽器 → localhost:$(( port+920 )) → Open WebUI → llama-server    │"
    echo "  │  功能：DuckDuckGo 搜尋、檔案上傳、對話歷史、多模型        │"
    echo "  └──────────────────────────────────────────────────────────┘"
}

# ─── 14. 一鍵全流程 ───────────────────────────────────────────────────────
fn_fullflow() {
    hdr "Z. 🚀 一鍵全流程（安裝 → 下載 → 啟動）"
    fn_install_tq
    fn_download_model
    fn_start_server
}

# ─── 15. 主選單 ────────────────────────────────────────────────────────────
fn_main_menu() {
    local LOCAL_IP; LOCAL_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || echo "localhost")

    while true; do
        echo ""
        echo -e "${CYAN}"
        echo "╔══════════════════════════════════════════════════════════════╗"
        echo "║  TurboQuant 部署助手 · start-llama.cpp-tq.sh ${SCRIPT_VERSION}             ║"
        echo "║  KV Cache 壓縮：turbo3(3.5bit/5x) / turbo4(4.25bit/4x)      ║"
        echo "║  Gemma-4 / Qwen3.6 / 35B-A3B · 長上下文 64K-256K            ║"
        echo "╚══════════════════════════════════════════════════════════════╝"
        echo -e "${NC}"
        echo -e "  GPU：${GPU_NAME}  VRAM：${GPU_VRAM_MB}MB  RAM：${RAM_MB}MB  CPU：${CPU_THREADS}T"
        if [ -x "$TQ_SERVER" ]; then
            local tq_hash; tq_hash=$(git -C "$TQ_DIR" rev-parse --short HEAD 2>/dev/null || echo "?")
            echo -e "  TQ：${GREEN}已安裝${NC}  hash:${tq_hash}  branch:$(git -C "$TQ_DIR" branch --show-current 2>/dev/null)"
        else
            echo -e "  TQ：${RED}尚未安裝${NC}  → 請先執行 A"
        fi
        echo ""
        echo "  📋 主選單："
        echo "   A) 📦 安裝 / 更新 TurboQuant Fork（TheTom/llama-cpp-turboquant）"
        echo "   B) ⬇️  下載模型（Gemma-4 / Qwen3.6 官方 + 未審查，1-L 共 14 款）"
        echo "   C) ▶️  啟動 TurboQuant llama-server（64K~256K 長上下文）"
        echo "   D) 🔍 版本更新查詢"
        echo "   F) 🖥️  硬體摘要與 TurboQuant 壓縮效益試算"
        echo "   G) 🌐 MCP 工具代理 / Open WebUI"
        echo "   Z) 🚀 一鍵全流程（安裝 → 下載 → 啟動）"
        echo ""
        read -rp "  請選擇 [A-F/Z/Q]：" MENU_CHOICE

        case "${MENU_CHOICE^^}" in
            A) fn_install_tq  ;;
            B) fn_download_model ;;
            C) fn_start_server   ;;
            D) fn_check_updates  ;;
            F) fn_hardware_info  ;;
            G) fn_mcp_setup      ;;
            Z) fn_fullflow       ;;
            Q) echo ""; ok "再見！"; exit 0 ;;
            *) warn "無效選項：$MENU_CHOICE" ;;
        esac
    done
}

# ─── 16. 入口 ─────────────────────────────────────────────────────────────
fn_detect_hw
fn_main_menu

# ─── Changelog ────────────────────────────────────────────────────────────
# | 版本  | 日期       | 內容                                                       |
# |-------|------------|-------------------------------------------------------------|
# | v1.2  | 2026-04-24 | mmproj 智慧配對：依大小標識過濾，精確配對失敗時列出候選供選擇   |
# |       |            | 避免 flat 目錄下錯配 mmproj（n_embd 不符 crash）               |
# | v1.1  | 2026-04-24 | MODEL_CATALOG 加入精確 mmproj 配對（HF API 確認）：         |
# |       |            |   unsloth 27B/35B-A3B → mmproj-F16.gguf                    |
# |       |            |   HauhauCS 7-9 → mmproj-...-Aggressive-f16.gguf            |
# |       |            |   LuffyTheFox A → mmproj-Qwen3.6-35B-A3B-Uncensored.f16.gguf|
# |       |            |   llmfan46 B → Qwen3.6-35B-A3B-mmproj-BF16.gguf（特殊）   |
# |       |            | fn_download_model 自動下載 mmproj；fn_start_server 偵測改善|
# | v1.0  | 2026-04-24 | 初始建立：TurboQuant fork 安裝、KV Cache 模式選單（turbo3/4） |
# |       |            | Context 選單（32K/64K/128K/256K）+ VRAM 估算               |
# |       |            | NGL 分層（MoE/Dense）、--reasoning on/off                   |
# |       |            | 生成 run-llama-tq.sh（-m LOCAL_PATH，不需聯網）                  |
# |       |            | 硬體摘要含 KV VRAM 對照表、MCP/Open WebUI 整合              |
# ────────────────────────────────────────────────────────────────────────────
