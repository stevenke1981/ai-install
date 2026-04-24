#!/bin/bash
n# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ================================================
# 宇宙主腦 - llama.cpp 互動式執行腳本
# 版本：v1.5 (2026-04-22)
# 功能：自動偵測模型 + 多後端選擇 + CLI/Server/Vision 模式
#       + Server 模式自動載入自訂 Web UI
# ================================================

set -e

RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
CYAN='\033[1;36m'
NC='\033[0m'

ok()   { echo -e "  ${GREEN}✅ $*${NC}"; }
warn() { echo -e "  ${YELLOW}⚠️  $*${NC}"; }
err()  { echo -e "${RED}❌ $*${NC}"; exit 1; }
hdr()  { echo -e "\n${CYAN}$*${NC}"; }

echo -e "${CYAN}"
echo "╔══════════════════════════════════════════════════════════╗"
echo "║        宇宙主腦 llama.cpp 互動式執行工具 v1.0         ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"

LLAMA_DIR="$HOME/llama.cpp"
: "${MODEL_DIR:=$HOME/models}"

export LD_LIBRARY_PATH="$LLAMA_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# ─── 1. 偵測可用執行檔 ────────────────────────────────────────────
hdr "🔍 偵測可用後端..."

if ! ls "$LLAMA_DIR"/llama-cli "$LLAMA_DIR"/llama-server &>/dev/null; then
    err "未找到 llama-cli 或 llama-server，請先執行 install-llama-cpp.sh"
fi

# 偵測 GPU
GPU_INFO="CPU only"
NGL_DEFAULT=0
if command -v nvidia-smi &>/dev/null && nvidia-smi &>/dev/null 2>&1; then
    GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
    GPU_VRAM=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1)
    GPU_INFO="$GPU_NAME (${GPU_VRAM}MiB)"
    NGL_DEFAULT=99
    ok "GPU：$GPU_INFO"
elif command -v rocm-smi &>/dev/null && rocm-smi &>/dev/null 2>&1; then
    GPU_INFO="AMD GPU (ROCm)"
    NGL_DEFAULT=99
    ok "GPU：$GPU_INFO"
else
    warn "未偵測到 GPU，使用 CPU 模式（NGL=0）"
fi

# ─── 2. 偵測可用模型 ──────────────────────────────────────────────
hdr "📚 偵測 ~/models 中的模型..."
mkdir -p "$MODEL_DIR"

mapfile -t GGUF_LIST < <(ls "$MODEL_DIR"/*.gguf 2>/dev/null | sort || true)
MMPROJ_LIST=($(ls "$MODEL_DIR"/mmproj-*.gguf 2>/dev/null | sort || true))

# 排除 mmproj 檔案（視覺投影器）
MAIN_MODELS=()
for f in "${GGUF_LIST[@]}"; do
    fname=$(basename "$f")
    [[ "$fname" == mmproj-* ]] && continue
    MAIN_MODELS+=("$f")
done

if [ ${#MAIN_MODELS[@]} -eq 0 ]; then
    err "未找到任何 .gguf 模型檔，請先執行 download-hf-model.sh"
fi

echo ""
for i in "${!MAIN_MODELS[@]}"; do
    fname=$(basename "${MAIN_MODELS[$i]}")
    fsize=$(du -h "${MAIN_MODELS[$i]}" 2>/dev/null | cut -f1 || echo "?")

    # 嘗試配對 mmproj
    VISION_HINT=""
    for mp in "${MMPROJ_LIST[@]}"; do
        mpbase=$(basename "$mp" | sed 's/^mmproj-//')
        mbase=$(basename "${MAIN_MODELS[$i]}")
        # 簡單比對：共用前綴
        if echo "$mpbase" | grep -qi "$(echo "$mbase" | cut -d'-' -f1)"; then
            VISION_HINT=" 🖼️ [Vision 可用]"
            break
        fi
    done

    printf "  %3d) %-55s %s%s\n" $((i+1)) "$fname" "$fsize" "$VISION_HINT"
done
echo ""
read -rp "  請選擇模型 [1-${#MAIN_MODELS[@]}]（Enter = 第一個）: " MODEL_CHOICE
MODEL_CHOICE="${MODEL_CHOICE:-1}"

if ! [[ "$MODEL_CHOICE" =~ ^[0-9]+$ ]] || (( MODEL_CHOICE < 1 || MODEL_CHOICE > ${#MAIN_MODELS[@]} )); then
    err "無效選項"
fi

SELECTED_MODEL="${MAIN_MODELS[$((MODEL_CHOICE-1))]}"
MODEL_NAME=$(basename "$SELECTED_MODEL")
ok "選擇模型：$MODEL_NAME"

# ─── 3. Vision 模式偵測 ───────────────────────────────────────────
MMPROJ_ARG=()
if [ ${#MMPROJ_LIST[@]} -gt 0 ]; then
    hdr "🖼️  偵測到 mmproj（Vision）投影器"
    echo ""
    for i in "${!MMPROJ_LIST[@]}"; do
        printf "  %3d) %s\n" $((i+1)) "$(basename "${MMPROJ_LIST[$i]}")"
    done
    echo "    0) 不使用 Vision（純文字模式）"
    echo ""
    read -rp "  是否使用 Vision 投影器？[0-${#MMPROJ_LIST[@]}]（Enter = 0 不使用）: " VIS_CHOICE
    VIS_CHOICE="${VIS_CHOICE:-0}"

    if [[ "$VIS_CHOICE" =~ ^[1-9][0-9]*$ ]] && (( VIS_CHOICE >= 1 && VIS_CHOICE <= ${#MMPROJ_LIST[@]} )); then
        SELECTED_MMPROJ="${MMPROJ_LIST[$((VIS_CHOICE-1))]}"
        MMPROJ_ARG=(--mmproj "$SELECTED_MMPROJ")
        ok "Vision 投影器：$(basename "$SELECTED_MMPROJ")"
    else
        ok "純文字模式"
    fi
fi

# ─── 4. 進階參數 ──────────────────────────────────────────────────
hdr "⚙️  執行參數設定"

read -rp "  上下文長度 [Enter = 8192]: " CTX
CTX="${CTX:-8192}"

read -rp "  GPU layers (-ngl) [Enter = ${NGL_DEFAULT}]: " NGL
NGL="${NGL:-$NGL_DEFAULT}"

read -rp "  溫度 (temperature) [Enter = 0.7]: " TEMP
TEMP="${TEMP:-0.7}"

# Think 模式切換（適用 Qwen3 / DeepSeek-R1 等推理模型）
# 正確旗標：--reasoning-format nothink（PR #13771，--no-think 無效）
echo ""
echo "  🧠 Think 模式（推理步驟 <think>...</think>）"
echo "     on  = 模型顯示推理過程（預設，適合複雜問題）"
echo "     off = 關閉推理步驟，只輸出結果（速度較快）"
read -rp "  Think 模式 [on/off]（Enter = on）: " THINK_MODE
THINK_MODE="${THINK_MODE:-on}"
THINK_ARGS=()
if [[ "$THINK_MODE" == "off" ]]; then
    # 確認目前版本是否支援 --reasoning-format
    if "$LLAMA_DIR/llama-cli" --help 2>&1 | grep -q "reasoning-format"; then
        THINK_ARGS=(--reasoning-format none)
        ok "Think 模式：❌ 關閉（--reasoning-format none）"
    else
        # 舊版 fallback：透過系統提示詞強制關閉思考
        warn "此版本不支援 --reasoning-format，將透過系統提示詞關閉 Think"
        THINK_ARGS=()
        THINK_FALLBACK="/no_think"
        ok "Think 模式：❌ 關閉（fallback：系統提示詞 /no_think）"
    fi
else
    THINK_FALLBACK=""
    ok "Think 模式：✅ 開啟（顯示推理過程）"
fi

ok "參數：context=$CTX  ngl=$NGL  temp=$TEMP  think=$THINK_MODE"

# ─── 5. 選擇執行模式 ──────────────────────────────────────────────
hdr "🚀 選擇執行模式："
echo "   1) CLI  - 終端機聊天（支援多模態圖片輸入）"
echo "   2) Server - Web 介面 (port 8080)，瀏覽器使用"
echo "   3) 自訂 - 手動輸入額外參數"
echo "   4) Benchmark - 效能測試"
echo ""
read -rp "  請選擇 [1-4]（Enter = 1）: " MODE
MODE="${MODE:-1}"

# ─── 6. 組建通用參數 ──────────────────────────────────────────────
COMMON_ARGS=(
    -m "$SELECTED_MODEL"
    "${MMPROJ_ARG[@]}"
    -c "$CTX"
    --temp "$TEMP"
    -ngl "$NGL"
    "${THINK_ARGS[@]}"
)

# ─── 7. 執行 ──────────────────────────────────────────────────────
echo ""
case "$MODE" in
    1)
        hdr "🗣️  CLI 聊天模式"
        if [ ${#MMPROJ_ARG[@]} -gt 0 ]; then
            echo -e "  ${YELLOW}Vision 模式啟用 🖼️${NC}"
            echo "  傳入圖片方式："
            echo "    --image /path/img.jpg  （啟動時指定初始圖片）"
            echo "    互動中輸入：<img path=\"/path/img.jpg\"> 描述這張圖"
            echo ""
            read -rp "  初始圖片路徑（Enter = 跳過）: " INIT_IMAGE
        fi
        SYSTEM_PROMPT="你是個有幫助、精準且善解人意的 AI 助手。請用繁體中文回應。"
        read -rp "  自訂系統提示詞（Enter = 預設）: " CUSTOM_SYS
        [ -n "$CUSTOM_SYS" ] && SYSTEM_PROMPT="$CUSTOM_SYS"
        # fallback：舊版不支援 --reasoning-format 時，透過提示詞關閉 Think
        [ -n "${THINK_FALLBACK:-}" ] && SYSTEM_PROMPT="${THINK_FALLBACK} ${SYSTEM_PROMPT}"

        # 初始圖片參數
        IMAGE_ARG=()
        if [ -n "${INIT_IMAGE:-}" ] && [ -f "$INIT_IMAGE" ]; then
            IMAGE_ARG=(--image "$INIT_IMAGE")
            ok "初始圖片：$INIT_IMAGE"
        elif [ -n "${INIT_IMAGE:-}" ]; then
            warn "圖片路徑不存在，忽略：$INIT_IMAGE"
        fi

        ok "啟動 CLI 模式（輸入 /exit 或 Ctrl+C 結束）"
        echo ""
        "$LLAMA_DIR/llama-cli" "${COMMON_ARGS[@]}" \
            "${IMAGE_ARG[@]}" \
            --color \
            -p "$SYSTEM_PROMPT" \
            --repeat-penalty 1.1
        ;;
    2)
        hdr "🌐 Server 模式"
        read -rp "  監聽 Port [Enter = 8080]: " PORT
        PORT="${PORT:-8080}"
        LOCAL_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || echo "localhost")
        ok "啟動 Server → http://localhost:$PORT"
        ok "區域網路：http://$LOCAL_IP:$PORT"
        if [ ${#MMPROJ_ARG[@]} -gt 0 ]; then
            ok "Vision 模式：可在 Web 介面上傳圖片"
        fi

        # 自訂 Web UI（--path 僅在 index.html 存在時啟用）
        WEB_PATH_ARG=()
        if [ -f "$LLAMA_DIR/web/index.html" ]; then
            WEB_PATH_ARG=(--path "$LLAMA_DIR/web")
            ok "自訂 Web UI：http://localhost:$PORT"
        fi

        echo ""
        echo "  按 Ctrl+C 停止伺服器"
        echo ""
        "$LLAMA_DIR/llama-server" "${COMMON_ARGS[@]}" \
            --port "$PORT" \
            --host 0.0.0.0 \
            "${WEB_PATH_ARG[@]}"
        ;;
    3)
        hdr "🔧 自訂模式"
        echo "  預設參數："
        echo "    -m $SELECTED_MODEL ${MMPROJ_ARG[*]} -c $CTX --temp $TEMP -ngl $NGL"
        echo ""
        read -rp "  額外參數（直接輸入，或直接 Enter 繼續）: " EXTRA_ARGS
        ok "執行 llama-cli with 自訂參數"
        "$LLAMA_DIR/llama-cli" "${COMMON_ARGS[@]}" $EXTRA_ARGS
        ;;
    4)
        hdr "⚡ Benchmark 效能測試"
        if ! [ -f "$LLAMA_DIR/llama-bench" ]; then
            err "未找到 llama-bench，請重新安裝"
        fi
        ok "開始效能測試（pp=512, tg=128）..."
        "$LLAMA_DIR/llama-bench" \
            -m "$SELECTED_MODEL" \
            -ngl "$NGL" \
            -p 512 -n 128 \
            --output md
        ;;
    *)
        err "無效選項"
        ;;
esac

echo ""
echo -e "  ${GREEN}執行結束。${NC}"

## Changelog
# | 版本 | 日期       | 內容                                                              |
# | v1.0 | 2026-04-22 | 初始建立：自動偵測模型/mmproj、GPU 偵測、CLI/Server/自訂/Bench 模式 |
# | v1.1 | 2026-04-22 | 修正 LD_LIBRARY_PATH（libllama-common.so.0 not found）；新增 Think 模式開關 |
# | v1.2 | 2026-04-22 | 修正 Think 模式：--no-think → --reasoning-format none（有效值：none/deepseek/auto）；版本偵測 + /no_think fallback |
# | v1.4 | 2026-04-22 | 修正 CLI Vision 模式說明（--image flag + 互動格式）；新增初始圖片路徑輸入；移除無效 --cache-ram 0 |
# | v1.5 | 2026-04-22 | Server 模式自動偵測 ~/llama.cpp/web/index.html，存在時加入 --path 啟用自訂 Web UI |
