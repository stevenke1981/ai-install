#!/bin/bash
n# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ================================================
# 宇宙主腦 - ComfyUI 模型安裝工具
# 版本：v1.1 (2026-04-25)
# 功能：ERNIE Image / FLUX / Qwen VL 模型 + Workflow 下載
# 支援：safetensors / GGUF 量化 / ComfyUI-GGUF 節點
#        extra_model_paths.yaml 共用模型路徑設定
# ================================================

set -e

RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
CYAN='\033[1;36m'
BOLD='\033[1m'
NC='\033[0m'

ok()   { echo -e "  ${GREEN}✅ $*${NC}"; }
warn() { echo -e "  ${YELLOW}⚠️  $*${NC}"; }
err()  { echo -e "${RED}❌ $*${NC}"; exit 1; }
hdr()  { echo -e "\n${CYAN}$*${NC}"; }
info() { echo -e "  ${BOLD}ℹ️  $*${NC}"; }

echo -e "${CYAN}"
echo "╔══════════════════════════════════════════════════════════╗"
echo "║    宇宙主腦 ComfyUI 模型安裝工具 v1.1                   ║"
echo "║    ERNIE Image / FLUX / Qwen Image / GGUF 量化版         ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"

# ─── 1. 必要工具 ──────────────────────────────────────────────────
for cmd in curl wget git; do
    command -v "$cmd" &>/dev/null \
        || err "缺少工具：$cmd（sudo apt install -y $cmd）"
done

# ─── 2. 路徑設定 ──────────────────────────────────────────────────
HF="https://huggingface.co"
GH_RAW="https://raw.githubusercontent.com"

# 偵測 ComfyUI 路徑
: "${COMFY_DIR:=$HOME/ComfyUI}"
if [ ! -d "$COMFY_DIR" ]; then
    warn "未找到 ~/ComfyUI，請輸入 ComfyUI 安裝路徑"
    read -rp "  ComfyUI 路徑 [Enter = $COMFY_DIR]: " CUSTOM_DIR
    COMFY_DIR="${CUSTOM_DIR:-$COMFY_DIR}"
fi
[ -d "$COMFY_DIR" ] || err "ComfyUI 目錄不存在：$COMFY_DIR（請先執行 install-comfyui.sh）"
ok "ComfyUI：$COMFY_DIR"

# 模型子目錄
MODELS_DIR="$COMFY_DIR/models"
DIFFUSION_DIR="$MODELS_DIR/diffusion_models"
VAE_DIR="$MODELS_DIR/vae"
TEXT_ENC_DIR="$MODELS_DIR/text_encoders"
CLIP_DIR="$MODELS_DIR/clip"
WORKFLOW_DIR="$COMFY_DIR/workflows"
CUSTOM_NODES_DIR="$COMFY_DIR/custom_nodes"
LLAMA_MODELS_DIR="$HOME/models"

mkdir -p "$DIFFUSION_DIR" "$VAE_DIR" "$TEXT_ENC_DIR" "$CLIP_DIR" \
         "$WORKFLOW_DIR" "$CUSTOM_NODES_DIR" "$LLAMA_MODELS_DIR"

# 偵測 ComfyUI venv（由 install-comfyui.sh 建立於 $COMFY_DIR/venv）
VENV_DIR=""
for candidate in "$COMFY_DIR/venv" "$HOME/comfyui-env" "$HOME/.venv-comfyui"; do
    [ -f "$candidate/bin/python" ] && VENV_DIR="$candidate" && break
done
[ -n "$VENV_DIR" ] && ok "虛擬環境：$VENV_DIR" \
                   || warn "未找到 ComfyUI venv（節點依賴安裝可能需要手動執行）"

# ─── 3. 下載輔助函數 ──────────────────────────────────────────────
dl_if_missing() {
    local URL="$1"
    local TARGET="$2"
    local LABEL="${3:-$(basename "$TARGET")}"

    if [ -f "$TARGET" ] && [ -s "$TARGET" ]; then
        ok "已存在：$LABEL（跳過）"
        return 0
    fi

    echo "  ⬇️  下載 ${BOLD}$LABEL${NC}..."
    mkdir -p "$(dirname "$TARGET")"
    if ! wget --progress=bar:force -O "$TARGET.part" "$URL"; then
        warn "下載失敗：$LABEL（跳過，可稍後重試）"
        rm -f "$TARGET.part"
        return 1
    fi
    mv "$TARGET.part" "$TARGET"
    ok "完成：$LABEL"
}

# 判斷選項是否在清單中
has_choice() {
    for x in $CHOICES; do
        [ "$x" = "$1" ] && return 0
    done
    return 1
}

# ─── 4. 主選單 ────────────────────────────────────────────────────
hdr "📋 功能選單（可多選，空格分隔，如 1 3 5）"
echo ""
echo "   1) ERNIE Image 完整套件"
echo "      → Turbo/Base 擴散模型 + ministral-3b 文字編碼器 + flux2 VAE"
echo "   2) ERNIE Image GGUF 量化版（ComfyUI-GGUF 用）"
echo "      → Q4_K_M / Q5_K_M / Q8_0 量化 GGUF 模型"
echo "   3) FLUX 模型"
echo "      → FLUX.1-dev / FLUX.1-schnell + T5/CLIP 文字編碼器 + VAE"
echo "   4) Qwen2.5-VL 視覺語言模型（llama.cpp 用）"
echo "      → 圖像理解/問答，搭配 run-llama.sh 使用"
echo "   5) ComfyUI Workflow JSON 範本下載"
echo "      → ERNIE Image / FLUX.1 workflow"
echo "   6) 安裝 ComfyUI-GGUF 自訂節點"
echo "      → 必裝才能在 ComfyUI 載入 .gguf 模型"
echo "   7) 一鍵完整安裝（1 + 2 + 5 + 6 + 8）"
echo "   8) 建立/更新 extra_model_paths.yaml"
echo "      → 讓 ComfyUI 識別 ~/models/ 共用目錄（sd-cpp / llama.cpp 共用）"
echo "   0) 退出"
echo ""
read -rp "請選擇: " CHOICES
CHOICES="${CHOICES:-0}"

[ "$CHOICES" = "0" ] && { warn "退出安裝"; exit 0; }
[ "$CHOICES" = "7" ] && CHOICES="1 2 5 6 8"

# ──────────────────────────────────────────────────────────────────
# 選項 1：ERNIE Image safetensors
# ──────────────────────────────────────────────────────────────────
if has_choice 1; then
    hdr "🎨 [1] ERNIE Image 完整套件"
    info "來源：Comfy-Org/ERNIE-Image（HuggingFace 官方）"

    # 選擇擴散模型版本
    echo ""
    echo "   選擇擴散模型版本："
    echo "   1) ERNIE-Image-Turbo  推薦，8 步驟快速生成"
    echo "   2) ERNIE-Image 標準版  50 步驟，品質較高"
    echo "   3) 兩者都下載"
    read -rp "  請選擇 [1-3]（Enter = 1）: " ERNIE_VARIANT
    ERNIE_VARIANT="${ERNIE_VARIANT:-1}"

    if [[ "$ERNIE_VARIANT" =~ ^[13]$ ]]; then
        dl_if_missing \
            "$HF/Comfy-Org/ERNIE-Image/resolve/main/diffusion_models/ernie-image-turbo.safetensors" \
            "$DIFFUSION_DIR/ernie-image-turbo.safetensors" \
            "ernie-image-turbo.safetensors"
    fi
    if [[ "$ERNIE_VARIANT" =~ ^[23]$ ]]; then
        dl_if_missing \
            "$HF/Comfy-Org/ERNIE-Image/resolve/main/diffusion_models/ernie-image.safetensors" \
            "$DIFFUSION_DIR/ernie-image.safetensors" \
            "ernie-image.safetensors"
    fi

    # 文字編碼器
    hdr "  📝 文字編碼器"
    echo "   選擇文字編碼器："
    echo "   1) ministral-3-3b.safetensors（必要，~6.5 GB）"
    echo "   2) 上述 + ernie-image-prompt-enhancer（可選提示增強）"
    read -rp "  請選擇 [1-2]（Enter = 1）: " TE_CHOICE
    TE_CHOICE="${TE_CHOICE:-1}"

    dl_if_missing \
        "$HF/Comfy-Org/ERNIE-Image/resolve/main/text_encoders/ministral-3-3b.safetensors" \
        "$TEXT_ENC_DIR/ministral-3-3b.safetensors" \
        "ministral-3-3b.safetensors (~6.5 GB)"

    if [ "$TE_CHOICE" = "2" ]; then
        dl_if_missing \
            "$HF/Comfy-Org/ERNIE-Image/resolve/main/text_encoders/ernie-image-prompt-enhancer.safetensors" \
            "$TEXT_ENC_DIR/ernie-image-prompt-enhancer.safetensors" \
            "ernie-image-prompt-enhancer.safetensors"
    fi

    # VAE
    hdr "  🖼️  VAE"
    dl_if_missing \
        "$HF/Comfy-Org/ERNIE-Image/resolve/main/vae/flux2-vae.safetensors" \
        "$VAE_DIR/flux2-vae.safetensors" \
        "flux2-vae.safetensors (~330 MB)"

    ok "ERNIE Image 套件下載完成"
fi

# ──────────────────────────────────────────────────────────────────
# 選項 2：ERNIE Image GGUF 量化版
# ──────────────────────────────────────────────────────────────────
if has_choice 2; then
    hdr "⚡ [2] ERNIE Image GGUF 量化版"
    info "需安裝 ComfyUI-GGUF 自訂節點（選項 6）才可使用"

    # 選擇型號
    echo ""
    echo "   選擇 GGUF 型號："
    echo "   1) ERNIE-Image-Turbo GGUF  推薦"
    echo "   2) ERNIE-Image 標準版 GGUF"
    read -rp "  請選擇 [1-2]（Enter = 1）: " GGUF_MODEL
    GGUF_MODEL="${GGUF_MODEL:-1}"

    case "$GGUF_MODEL" in
        2) GGUF_REPO="unsloth/ERNIE-Image-GGUF";       GGUF_PFX="ernie-image" ;;
        *) GGUF_REPO="unsloth/ERNIE-Image-Turbo-GGUF"; GGUF_PFX="ernie-image-turbo" ;;
    esac

    # 選擇量化精度
    echo ""
    echo "   選擇量化精度："
    echo "   1) Q4_K_M  ~4.7 GB  ★★★☆  推薦平衡"
    echo "   2) Q5_K_M  ~5.5 GB  ★★★★  較高品質"
    echo "   3) Q8_0    ~8.1 GB  ★★★★★ 最高品質"
    echo "   4) Q3_K_M  ~3.6 GB  ★★☆☆  低記憶體"
    read -rp "  請選擇 [1-4]（Enter = 1）: " GGUF_Q
    GGUF_Q="${GGUF_Q:-1}"

    case "$GGUF_Q" in
        2) QUANT="Q5_K_M" ;;
        3) QUANT="Q8_0"   ;;
        4) QUANT="Q3_K_M" ;;
        *) QUANT="Q4_K_M" ;;
    esac

    GGUF_FILE="${GGUF_PFX}-${QUANT}.gguf"
    dl_if_missing \
        "$HF/$GGUF_REPO/resolve/main/$GGUF_FILE" \
        "$DIFFUSION_DIR/$GGUF_FILE" \
        "$GGUF_FILE"

    # VAE（GGUF 也需要）
    dl_if_missing \
        "$HF/Comfy-Org/ERNIE-Image/resolve/main/vae/flux2-vae.safetensors" \
        "$VAE_DIR/flux2-vae.safetensors" \
        "flux2-vae.safetensors (VAE)"

    # Ministral-3B GGUF 文字編碼器
    echo ""
    read -rp "  下載 Ministral-3B GGUF 文字編碼器？(Y/n): " DL_MINI
    if [[ "${DL_MINI:-Y}" =~ ^[Yy] ]]; then
        echo "   選擇 Ministral-3B 量化精度："
        echo "   1) Q4_K_M  推薦  2) Q5_K_M  3) Q8_0"
        read -rp "  請選擇 [1-3]（Enter = 1）: " LLM_Q
        case "${LLM_Q:-1}" in
            2) LLM_QUANT="Q5_K_M" ;;
            3) LLM_QUANT="Q8_0"   ;;
            *) LLM_QUANT="Q4_K_M" ;;
        esac
        LLM_FILE="Ministral-3-3B-Instruct-2512-${LLM_QUANT}.gguf"
        dl_if_missing \
            "$HF/unsloth/Ministral-3-3B-Instruct-2512-GGUF/resolve/main/$LLM_FILE" \
            "$TEXT_ENC_DIR/$LLM_FILE" \
            "$LLM_FILE"
    fi

    ok "ERNIE Image GGUF 下載完成"
fi

# ──────────────────────────────────────────────────────────────────
# 選項 3：FLUX 模型
# ──────────────────────────────────────────────────────────────────
if has_choice 3; then
    hdr "🌊 [3] FLUX 模型"

    echo ""
    echo "   選擇 FLUX 型號："
    echo "   1) FLUX.1-schnell  快速版（Apache 2.0，免授權）"
    echo "   2) FLUX.1-dev      高品質版（需 HuggingFace 授權）"
    echo "   3) 只下載 VAE + 文字編碼器（不含主模型）"
    read -rp "  請選擇 [1-3]（Enter = 1）: " FLUX_CHOICE
    FLUX_CHOICE="${FLUX_CHOICE:-1}"

    case "$FLUX_CHOICE" in
        1)
            dl_if_missing \
                "$HF/black-forest-labs/FLUX.1-schnell/resolve/main/flux1-schnell.safetensors" \
                "$DIFFUSION_DIR/flux1-schnell.safetensors" \
                "flux1-schnell.safetensors (~23 GB)"
            ;;
        2)
            warn "FLUX.1-dev 為授權模型，需先在 HuggingFace 同意使用條款"
            warn "請前往：https://huggingface.co/black-forest-labs/FLUX.1-dev"
            warn "並執行：pip install huggingface_hub && huggingface-cli login"
            read -rp "  已完成授權，繼續下載？(y/N): " FLUX_AUTH
            if [[ "${FLUX_AUTH:-N}" =~ ^[Yy] ]]; then
                dl_if_missing \
                    "$HF/black-forest-labs/FLUX.1-dev/resolve/main/flux1-dev.safetensors" \
                    "$DIFFUSION_DIR/flux1-dev.safetensors" \
                    "flux1-dev.safetensors (~23 GB)"
            fi
            ;;
    esac

    # VAE
    hdr "  🖼️  FLUX VAE"
    dl_if_missing \
        "$HF/Comfy-Org/ERNIE-Image/resolve/main/vae/flux2-vae.safetensors" \
        "$VAE_DIR/flux2-vae.safetensors" \
        "flux2-vae.safetensors (FLUX2 VAE，~330 MB)"

    # T5/CLIP 文字編碼器
    echo ""
    read -rp "  下載 FLUX 文字編碼器 (clip_l + t5xxl)？(Y/n): " DL_CLIP
    if [[ "${DL_CLIP:-Y}" =~ ^[Yy] ]]; then
        dl_if_missing \
            "$HF/comfyanonymous/flux_text_encoders/resolve/main/clip_l.safetensors" \
            "$CLIP_DIR/clip_l.safetensors" \
            "clip_l.safetensors (~246 MB)"

        echo "   選擇 T5XXL 精度："
        echo "   1) t5xxl_fp8_e4m3fn  推薦（~5 GB）"
        echo "   2) t5xxl_fp16         完整精度（~10 GB）"
        read -rp "  請選擇 [1-2]（Enter = 1）: " T5_CHOICE
        if [ "${T5_CHOICE:-1}" = "2" ]; then
            dl_if_missing \
                "$HF/comfyanonymous/flux_text_encoders/resolve/main/t5xxl_fp16.safetensors" \
                "$TEXT_ENC_DIR/t5xxl_fp16.safetensors" \
                "t5xxl_fp16.safetensors (~10 GB)"
        else
            dl_if_missing \
                "$HF/comfyanonymous/flux_text_encoders/resolve/main/t5xxl_fp8_e4m3fn.safetensors" \
                "$TEXT_ENC_DIR/t5xxl_fp8_e4m3fn.safetensors" \
                "t5xxl_fp8_e4m3fn.safetensors (~5 GB)"
        fi
    fi

    ok "FLUX 模型下載完成"
fi

# ──────────────────────────────────────────────────────────────────
# 選項 4：Qwen2.5-VL 視覺語言模型（llama.cpp 用）
# ──────────────────────────────────────────────────────────────────
if has_choice 4; then
    hdr "👁️  [4] Qwen2.5-VL 視覺語言模型"
    info "Qwen2.5-VL 可理解圖像內容（圖像問答、圖像描述）"
    info "搭配 run-llama.sh 使用，存放於 ~/models/"

    echo ""
    echo "   選擇型號："
    echo "   1) Qwen2.5-VL-7B  推薦（7B 參數）"
    echo "   2) Qwen2.5-VL-3B  輕量版（3B 參數，VRAM 較少）"
    read -rp "  請選擇 [1-2]（Enter = 1）: " QWEN_MODEL
    QWEN_MODEL="${QWEN_MODEL:-1}"

    if [ "$QWEN_MODEL" = "2" ]; then
        QWEN_REPO="Qwen/Qwen2.5-VL-3B-Instruct-GGUF"
        QWEN_PFX="qwen2.5-vl-3b-instruct"
        QWEN_MMPROJ="mmproj-Qwen2.5-VL-3B-Instruct-f16.gguf"
        QWEN_SIZE="3B"
    else
        QWEN_REPO="Qwen/Qwen2.5-VL-7B-Instruct-GGUF"
        QWEN_PFX="qwen2.5-vl-7b-instruct"
        QWEN_MMPROJ="mmproj-Qwen2.5-VL-7B-Instruct-f16.gguf"
        QWEN_SIZE="7B"
    fi

    echo "   選擇量化精度："
    echo "   1) Q4_K_M  推薦平衡  2) Q5_K_M  較高品質  3) Q8_0  最高品質"
    read -rp "  請選擇 [1-3]（Enter = 1）: " QWEN_Q
    case "${QWEN_Q:-1}" in
        2) QQ="Q5_K_M" ;;
        3) QQ="Q8_0"   ;;
        *) QQ="Q4_K_M" ;;
    esac

    QWEN_FILE="${QWEN_PFX}-${QQ}.gguf"
    dl_if_missing \
        "$HF/$QWEN_REPO/resolve/main/$QWEN_FILE" \
        "$LLAMA_MODELS_DIR/$QWEN_FILE" \
        "$QWEN_FILE (Qwen2.5-VL ${QWEN_SIZE})"

    dl_if_missing \
        "$HF/$QWEN_REPO/resolve/main/$QWEN_MMPROJ" \
        "$LLAMA_MODELS_DIR/$QWEN_MMPROJ" \
        "$QWEN_MMPROJ (視覺投影層)"

    ok "Qwen2.5-VL 下載完成"
    info "使用方式：在 run-llama.sh 選擇模型時輸入 ~/models/$QWEN_FILE"
    info "          mmproj 會自動偵測為 ~/models/$QWEN_MMPROJ"
fi

# ──────────────────────────────────────────────────────────────────
# 選項 5：ComfyUI Workflow JSON
# ──────────────────────────────────────────────────────────────────
if has_choice 5; then
    hdr "📑 [5] ComfyUI Workflow JSON 下載"
    info "下載至：$WORKFLOW_DIR"

    WF_BASE="$GH_RAW/Comfy-Org/workflow_templates/main/templates"

    echo ""
    echo "   選擇 Workflow："
    echo "   1) ERNIE Image Workflow（官方 Comfy-Org 範本）"
    echo "   2) FLUX.1-dev Workflow"
    echo "   3) 全部下載"
    read -rp "  請選擇 [1-3]（Enter = 3）: " WF_CHOICE
    WF_CHOICE="${WF_CHOICE:-3}"

    if [[ "$WF_CHOICE" =~ ^[13]$ ]]; then
        dl_if_missing \
            "$WF_BASE/image_ernie_image.json" \
            "$WORKFLOW_DIR/image_ernie_image.json" \
            "ERNIE Image Workflow (image_ernie_image.json)"
    fi

    if [[ "$WF_CHOICE" =~ ^[23]$ ]]; then
        dl_if_missing \
            "https://comfyanonymous.github.io/ComfyUI_examples/flux/flux1-dev.json" \
            "$WORKFLOW_DIR/flux1-dev.json" \
            "FLUX.1-dev Workflow (flux1-dev.json)"
    fi

    ok "Workflow 下載完成 → $WORKFLOW_DIR"
    info "使用方式：在 ComfyUI 介面中拖曳 JSON 檔案，或透過 Load 按鈕載入"
fi

# ──────────────────────────────────────────────────────────────────
# 選項 6：安裝 ComfyUI-GGUF 自訂節點
# ──────────────────────────────────────────────────────────────────
if has_choice 6; then
    hdr "🔌 [6] 安裝 ComfyUI-GGUF 自訂節點"
    info "節點作者：city96 | 支援在 ComfyUI 中載入 .gguf 模型"

    GGUF_NODE_DIR="$CUSTOM_NODES_DIR/ComfyUI-GGUF"

    if [ -d "$GGUF_NODE_DIR/.git" ]; then
        ok "ComfyUI-GGUF 已安裝，更新至最新版..."
        git -C "$GGUF_NODE_DIR" pull --quiet
    else
        echo "  📥 Clone ComfyUI-GGUF..."
        git clone https://github.com/city96/ComfyUI-GGUF.git "$GGUF_NODE_DIR" --depth 1 --quiet
    fi

    if [ -f "$GGUF_NODE_DIR/requirements.txt" ]; then
        if [ -n "$VENV_DIR" ]; then
            ok "安裝 ComfyUI-GGUF 依賴..."
            if command -v uv &>/dev/null; then
                PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH" \
                uv pip install -r "$GGUF_NODE_DIR/requirements.txt" \
                    --python "$VENV_DIR/bin/python" --quiet
            else
                "$VENV_DIR/bin/pip" install -r "$GGUF_NODE_DIR/requirements.txt" --quiet
            fi
        else
            warn "未找到 ComfyUI venv，請手動執行："
            warn "  pip install -r $GGUF_NODE_DIR/requirements.txt"
        fi
    fi

    ok "ComfyUI-GGUF 安裝完成"
    info "重啟 ComfyUI 後節點生效，選擇 UNETLoaderGGUF 載入 .gguf 模型"
fi

# ──────────────────────────────────────────────────────────────────
# 選項 8：建立/更新 extra_model_paths.yaml（v1.1 新增）
# ──────────────────────────────────────────────────────────────────
if has_choice 8; then
    hdr "🗺️  [8] 建立/更新 extra_model_paths.yaml"
    EXTRA_YAML="$COMFY_DIR/extra_model_paths.yaml"
    SHARED_DIR="$HOME/models"

    info "目標：$EXTRA_YAML"
    info "共用路徑：$SHARED_DIR"

    # 檢查共用目錄是否存在
    if [ ! -d "$SHARED_DIR" ]; then
        warn "~/models/ 目錄不存在，將在寫入後自動建立子目錄"
        mkdir -p \
            "$SHARED_DIR/diffusion_models" \
            "$SHARED_DIR/vae" \
            "$SHARED_DIR/text_encoders" \
            "$SHARED_DIR/checkpoints" \
            "$SHARED_DIR/clip" \
            "$SHARED_DIR/loras"
    fi

    # 若已存在，詢問是否更新
    if [ -f "$EXTRA_YAML" ]; then
        echo ""
        echo "   ⚠️  $EXTRA_YAML 已存在"
        echo "   1) 覆蓋重寫（保留備份）"
        echo "   2) 跳過（不修改）"
        read -rp "  請選擇 [1-2]（Enter = 1）: " YAML_ACTION
        YAML_ACTION="${YAML_ACTION:-1}"
        if [ "$YAML_ACTION" = "2" ]; then
            warn "跳過 extra_model_paths.yaml 更新"
        else
            cp "$EXTRA_YAML" "${EXTRA_YAML}.bak"
            ok "已備份至 ${EXTRA_YAML}.bak"
        fi
    else
        YAML_ACTION="1"
    fi

    if [ "$YAML_ACTION" != "2" ]; then
        cat > "$EXTRA_YAML" <<YAML
# extra_model_paths.yaml
# 由 install-ernie-image.sh v1.1 自動生成
# 讓 ComfyUI 識別 ~/models/ 共用模型目錄
# 此目錄與 stable-diffusion.cpp (install-sd-ernie.sh) 和
# llama.cpp (download-hf-model.sh) 共同使用
#
# 格式說明：
#   每個頂層 key 為「應用別名」（任意命名）
#   base_path：模型根目錄（支援 ~ 展開）
#   其他 key：相對於 base_path 的子目錄（對應 ComfyUI 模型類型）

# ── ComfyUI 預設目錄（確保預設路徑也被識別） ──
comfyui:
    base_path: $COMFY_DIR
    checkpoints: models/checkpoints
    vae: models/vae
    loras: models/loras
    diffusion_models: models/diffusion_models
    text_encoders: models/text_encoders
    clip: models/clip
    unet: models/diffusion_models
    embeddings: models/embeddings
    hypernetworks: models/hypernetworks

# ── 共用模型目錄（stable-diffusion.cpp / llama.cpp 共用） ──
shared_models:
    base_path: $SHARED_DIR
    diffusion_models: diffusion_models
    vae: vae
    text_encoders: text_encoders
    checkpoints: checkpoints
    clip: clip
    loras: loras
    unet: diffusion_models
YAML
        ok "extra_model_paths.yaml 已寫入 → $EXTRA_YAML"
        info "ComfyUI 重啟後將自動掃描 $SHARED_DIR 下的模型"
        info "sd-cpp 模型（~/models/）現在可直接在 ComfyUI 載入"
    fi
fi

# ─── 完成摘要 ──────────────────────────────────────────────────────
echo ""
echo -e "${CYAN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}║                    🎉 安裝完成！                         ║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "${CYAN}📁 模型路徑：${NC}"
echo "   擴散模型：$DIFFUSION_DIR"
echo "   VAE：     $VAE_DIR"
echo "   文字編碼器：$TEXT_ENC_DIR"
echo "   Workflow：  $WORKFLOW_DIR"
echo "   llama.cpp：$LLAMA_MODELS_DIR"
echo "   共用目錄（sd-cpp）：$HOME/models"
echo ""
echo -e "${CYAN}🚀 下一步：${NC}"
echo "   1) 執行 ~/run-comfyui.sh 啟動 ComfyUI"
echo "   2) 開啟瀏覽器：http://localhost:8188"
echo "   3) 載入 Workflow（Templates 選單 或 拖入 JSON 檔案）"
echo "   4) 開始生成圖像！"
echo ""
echo -e "${CYAN}💡 常用下載指令：${NC}"
echo "   再次執行本腳本可下載其他模型或更新現有模型"
echo "   已下載的模型會自動跳過，不重複下載"
echo "   extra_model_paths.yaml → $COMFY_DIR/extra_model_paths.yaml"
echo ""
echo -e "${GREEN}🌌 宇宙主腦 ComfyUI 模型安裝完成。${NC}"
echo ""

## Changelog
# | 版本 | 日期       | 內容                                                                     |
# | v1.1 | 2026-04-25 | 新增選項 8：建立/更新 extra_model_paths.yaml；選項 7 一鍵包含選項 8       |
# | v1.0 | 2026-04-24 | 初始建立：ERNIE Image / FLUX / Qwen VL / GGUF / Workflow 安裝             |
