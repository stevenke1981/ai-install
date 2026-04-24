#!/bin/bash
n# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ================================================
# 宇宙主腦 - Qwen-Image 模型安裝工具
# 版本：v1.3 (2026-04-24)
# 功能：Qwen-Image GGUF 量化版 / safetensors / VAE /
#        Text Encoder / ComfyUI Workflow / Lightning LoRA 加速 下載
#        LoRA Workflow 變體（lora01/lora02/lora03）+ 漫畫 Workflow 自動部署
# 來源：city96/Qwen-Image-gguf + Comfy-Org/Qwen-Image_ComfyUI + lightx2v/Qwen-Image-Lightning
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
echo "║    宇宙主腦 Qwen-Image 模型安裝工具 v1.3                ║"
echo "║    GGUF / safetensors / VAE / Workflow / Lightning LoRA  ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"

# ─── 1. 必要工具 ──────────────────────────────────────────────────
for cmd in curl wget git; do
    command -v "$cmd" &>/dev/null \
        || err "缺少工具：$cmd（sudo apt install -y $cmd）"
done

# ─── 2. 路徑設定 ──────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HF="https://huggingface.co"

# 偵測 ComfyUI 路徑
: "${COMFY_DIR:=$HOME/ComfyUI}"
if [ ! -d "$COMFY_DIR" ]; then
    warn "未找到 ~/ComfyUI，請輸入 ComfyUI 安裝路徑"
    read -rp "  ComfyUI 路徑 [Enter = $COMFY_DIR]: " CUSTOM_DIR
    COMFY_DIR="${CUSTOM_DIR:-$COMFY_DIR}"
fi
[ -d "$COMFY_DIR" ] || err "ComfyUI 目錄不存在：$COMFY_DIR（請先執行 install-comfyui.sh）"
ok "ComfyUI：$COMFY_DIR"

MODELS_DIR="$COMFY_DIR/models"
DIFFUSION_DIR="$MODELS_DIR/diffusion_models"
VAE_DIR="$MODELS_DIR/vae"
TEXT_ENC_DIR="$MODELS_DIR/text_encoders"
LORA_DIR="$MODELS_DIR/loras"
WORKFLOW_DIR="$COMFY_DIR/workflows"
CUSTOM_NODES_DIR="$COMFY_DIR/custom_nodes"

mkdir -p "$DIFFUSION_DIR" "$VAE_DIR" "$TEXT_ENC_DIR" "$LORA_DIR" \
         "$WORKFLOW_DIR" "$CUSTOM_NODES_DIR"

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
hdr "📋 功能選單（可多選，空格分隔，如 1 3 4）"
echo ""
echo "   1) Qwen-Image GGUF 量化版（ComfyUI-GGUF 用）"
echo "      → Q2_K(6.6G) / Q4_K_M(12.2G)★ / Q5_K_M(13.9G)★ / Q8_0(20.3G)"
echo "   2) Qwen-Image safetensors（官方 Comfy-Org）"
echo "      → fp8mixed(19.1G)★ / fp8_hq(21.2G) / bf16(38.1G)"
echo "   3) Text Encoder（Qwen2.5-VL-7B 文字編碼器）"
echo "      → fp8_scaled(8.7G)★ / bf16(15.4G)"
echo "   4) VAE"
echo "      → qwen_image_vae.safetensors (~242 MB)"
echo "   5) ComfyUI Workflow JSON"
echo "      → 官方 Qwen-Image workflow 範本（city96）"
echo "   6) 安裝 ComfyUI-GGUF 自訂節點"
echo "      → 必裝才能在 ComfyUI 載入 .gguf 模型"
echo "   7) Lightning LoRA 加速套件（4-step / 8-step）"
echo "      → 速度提升 5~10x；4-step ≈ 5~15s，8-step ≈ 10~25s（RTX 3060 Q4_K_M）"
echo "   8) 一鍵完整安裝（1 + 3 + 4 + 5 + 6 + 7）"
echo "   0) 退出"
echo ""
read -rp "請選擇: " CHOICES
CHOICES="${CHOICES:-0}"

[ "$CHOICES" = "0" ] && { warn "退出安裝"; exit 0; }
[ "$CHOICES" = "8" ] && CHOICES="1 3 4 5 6 7"

# HuggingFace repos
GGUF_REPO="city96/Qwen-Image-gguf"
COMFY_REPO="Comfy-Org/Qwen-Image_ComfyUI"

# ──────────────────────────────────────────────────────────────────
# 選項 1：Qwen-Image GGUF 量化版
# ──────────────────────────────────────────────────────────────────
if has_choice 1; then
    hdr "🤖 [1] Qwen-Image GGUF 量化版"
    info "來源：$GGUF_REPO（HuggingFace）"
    info "目標：$DIFFUSION_DIR"
    echo ""
    echo "   量化版本（★ = 推薦，RTX 3060 12GB 建議 Q4_K_M 或 Q5_K_M）："
    echo "   1) Q2_K   -  6.6 GB（最小，低精度，仍可用）"
    echo "   2) Q3_K_S -  8.3 GB（小型 Q3）"
    echo "   3) Q3_K_M -  9.0 GB（中型 Q3）"
    echo "   4) Q4_K_S - 11.3 GB（小型 Q4）"
    echo "   5) Q4_K_M - 12.2 GB（推薦★ 品質/體積平衡）"
    echo "   6) Q5_K_S - 13.1 GB（小型 Q5）"
    echo "   7) Q5_K_M - 13.9 GB（推薦★ 高品質）"
    echo "   8) Q8_0   - 20.3 GB（最高精度量化）"
    echo "   9) BF16   - 38.1 GB（原始精度，需大 VRAM）"
    read -rp "  請選擇 [1-9]（Enter = 5）: " GGUF_VER
    GGUF_VER="${GGUF_VER:-5}"

    case "$GGUF_VER" in
        1) GGUF_FILE="qwen-image-Q2_K.gguf" ;;
        2) GGUF_FILE="qwen-image-Q3_K_S.gguf" ;;
        3) GGUF_FILE="qwen-image-Q3_K_M.gguf" ;;
        4) GGUF_FILE="qwen-image-Q4_K_S.gguf" ;;
        5) GGUF_FILE="qwen-image-Q4_K_M.gguf" ;;
        6) GGUF_FILE="qwen-image-Q5_K_S.gguf" ;;
        7) GGUF_FILE="qwen-image-Q5_K_M.gguf" ;;
        8) GGUF_FILE="qwen-image-Q8_0.gguf" ;;
        9) GGUF_FILE="qwen-image-BF16.gguf" ;;
        *) GGUF_FILE="qwen-image-Q4_K_M.gguf" ;;
    esac

    dl_if_missing \
        "$HF/$GGUF_REPO/resolve/main/$GGUF_FILE" \
        "$DIFFUSION_DIR/$GGUF_FILE" \
        "$GGUF_FILE (Qwen-Image GGUF)"

    ok "GGUF 下載完成"
    info "在 ComfyUI 中使用 UNETLoaderGGUF 節點載入 $GGUF_FILE"
fi

# ──────────────────────────────────────────────────────────────────
# 選項 2：Qwen-Image safetensors（官方 Comfy-Org）
# ──────────────────────────────────────────────────────────────────
if has_choice 2; then
    hdr "🎨 [2] Qwen-Image safetensors（官方 Comfy-Org）"
    info "來源：$COMFY_REPO（HuggingFace）"
    info "目標：$DIFFUSION_DIR"
    echo ""
    echo "   safetensors 版本："
    echo "   1) fp8mixed  - ~19.1 GB（推薦★ 混合精度 FP8，最佳 FP8 品質）"
    echo "   2) fp8_hq    - ~21.2 GB（FP8 高精度）"
    echo "   3) fp8       - ~19.0 GB（標準 FP8）"
    echo "   4) bf16      - ~38.1 GB（原始精度，需大 VRAM）"
    read -rp "  請選擇 [1-4]（Enter = 1）: " ST_VER
    ST_VER="${ST_VER:-1}"

    case "$ST_VER" in
        1) ST_FILE="qwen_image_fp8mixed.safetensors" ;;
        2) ST_FILE="qwen_image_fp8_hq.safetensors" ;;
        3) ST_FILE="qwen_image_fp8_e4m3fn.safetensors" ;;
        4) ST_FILE="qwen_image_bf16.safetensors" ;;
        *) ST_FILE="qwen_image_fp8mixed.safetensors" ;;
    esac

    dl_if_missing \
        "$HF/$COMFY_REPO/resolve/main/split_files/diffusion_models/$ST_FILE" \
        "$DIFFUSION_DIR/$ST_FILE" \
        "$ST_FILE (Qwen-Image safetensors)"

    ok "safetensors 下載完成"
    info "在 ComfyUI 中使用標準 UNETLoader 節點載入 $ST_FILE"
fi

# ──────────────────────────────────────────────────────────────────
# 選項 3：Text Encoder（Qwen2.5-VL-7B）
# ──────────────────────────────────────────────────────────────────
if has_choice 3; then
    hdr "📝 [3] Text Encoder（Qwen2.5-VL-7B）"
    info "來源：$COMFY_REPO"
    info "目標：$TEXT_ENC_DIR"
    echo ""
    echo "   文字編碼器版本："
    echo "   1) fp8_scaled - ~8.7 GB（推薦★ FP8 量化，節省 VRAM）"
    echo "   2) bf16       - ~15.4 GB（原始精度）"
    read -rp "  請選擇 [1-2]（Enter = 1）: " TE_VER
    TE_VER="${TE_VER:-1}"

    case "$TE_VER" in
        1) TE_FILE="qwen_2.5_vl_7b_fp8_scaled.safetensors" ;;
        2) TE_FILE="qwen_2.5_vl_7b.safetensors" ;;
        *) TE_FILE="qwen_2.5_vl_7b_fp8_scaled.safetensors" ;;
    esac

    dl_if_missing \
        "$HF/$COMFY_REPO/resolve/main/split_files/text_encoders/$TE_FILE" \
        "$TEXT_ENC_DIR/$TE_FILE" \
        "$TE_FILE (Text Encoder)"

    ok "Text Encoder 下載完成"
fi

# ──────────────────────────────────────────────────────────────────
# 選項 4：VAE
# ──────────────────────────────────────────────────────────────────
if has_choice 4; then
    hdr "🔧 [4] VAE（Qwen-Image VAE）"
    info "來源：$COMFY_REPO"
    info "目標：$VAE_DIR"

    VAE_FILE="qwen_image_vae.safetensors"
    dl_if_missing \
        "$HF/$COMFY_REPO/resolve/main/split_files/vae/$VAE_FILE" \
        "$VAE_DIR/$VAE_FILE" \
        "$VAE_FILE (~242 MB)"

    ok "VAE 下載完成"
fi

# ──────────────────────────────────────────────────────────────────
# 選項 5：ComfyUI Workflow JSON
# ──────────────────────────────────────────────────────────────────
if has_choice 5; then
    hdr "📑 [5] ComfyUI Workflow JSON"
    info "來源：$GGUF_REPO 官方範本"
    info "目標：$WORKFLOW_DIR"

    WF_FILE="qwen-image_workflow.json"
    dl_if_missing \
        "$HF/$GGUF_REPO/resolve/main/media/$WF_FILE" \
        "$WORKFLOW_DIR/$WF_FILE" \
        "$WF_FILE (Qwen-Image 官方 Workflow)"

    ok "官方 Workflow 下載完成 → $WORKFLOW_DIR/$WF_FILE"

    # 複製本機 Lightning LoRA workflow 變體（與安裝腳本放在同目錄）
    for lora_wf in qwen-image-lora01.json qwen-image-lora02.json qwen-image-lora03.json qwen-image-manga.json; do
        if [ -f "$SCRIPT_DIR/$lora_wf" ]; then
            cp "$SCRIPT_DIR/$lora_wf" "$WORKFLOW_DIR/$lora_wf"
            ok "LoRA Workflow 複製完成 → $lora_wf"
        else
            warn "未找到本機 LoRA Workflow：$lora_wf（可單獨下載後放至腳本目錄）"
        fi
    done

    echo ""
    info "Workflow 說明："
    info "  qwen-image_workflow.json  ← 官方基礎版（steps=20, cfg=4.5）"
    info "  qwen-image-lora01.json    ← ⚡ 4-step Lightning（最快預覽）"
    info "  qwen-image-lora02.json    ← ⚡ 8-step Lightning（速度/品質平衡）"
    info "  qwen-image-lora03.json    ← ⚡ 8-step + SaveImage + Batch=4（生產版）"
    info "  qwen-image-manga.json     ← 📖 多格漫畫專用（768×1024，4-step）"
    info "使用方式：在 ComfyUI 介面拖曳 JSON 或透過 Load 按鈕載入"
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
# 選項 7：Lightning LoRA 加速套件（v1.1 新增）
# ──────────────────────────────────────────────────────────────────
if has_choice 7; then
    hdr "⚡ [7] Lightning LoRA 加速套件（lightx2v/Qwen-Image-Lightning）"
    info "目標：$LORA_DIR"
    info "效果：將生成步驟從 20~50 降至 4~8 步，速度提升 5~10 倍"
    echo ""
    echo "   選擇 LoRA 版本："
    echo "   1) 4-step  ≈ 5~15s  / 生成（推薦★ 快速預覽與迭代）"
    echo "   2) 8-step  ≈ 10~25s / 生成（品質更穩定，適合最終輸出）"
    echo "   3) 兩者都下載"
    read -rp "  請選擇 [1-3]（Enter = 1）: " LORA_VER
    LORA_VER="${LORA_VER:-1}"

    LORA_REPO="lightx2v/Qwen-Image-Lightning"

    if [[ "$LORA_VER" =~ ^[13]$ ]]; then
        dl_if_missing \
            "$HF/$LORA_REPO/resolve/main/Qwen-Image-Lightning-4steps-V1.0.safetensors" \
            "$LORA_DIR/Qwen-Image-Lightning-4steps-V1.0.safetensors" \
            "Qwen-Image-Lightning-4steps-V1.0.safetensors"
    fi

    if [[ "$LORA_VER" =~ ^[23]$ ]]; then
        dl_if_missing \
            "$HF/$LORA_REPO/resolve/main/Qwen-Image-Lightning-8steps-V1.0.safetensors" \
            "$LORA_DIR/Qwen-Image-Lightning-8steps-V1.0.safetensors" \
            "Qwen-Image-Lightning-8steps-V1.0.safetensors"
    fi

    ok "Lightning LoRA 下載完成"
    echo ""
    echo -e "  ${CYAN}💡 KSampler 建議設定（使用 Lightning LoRA 時）：${NC}"
    echo "     LoRA 強度：1.0（可微調 0.8~1.2）"
    echo "     Steps    ：4（4-step LoRA）或 8（8-step LoRA）"
    echo "     CFG Scale：1.0"
    echo "     Sampler  ：euler（推薦）或 dpmpp_2m"
    echo "     Scheduler：simple 或 beta"
    echo "     Denoise  ：1.0（text-to-image）"
    echo ""
    echo "  節點接法：UNETLoaderGGUF → LoraLoaderModelOnly → KSampler"
    echo "  最終輸出可將 LoRA 強度改為 0 並提高 Steps 至 20~30"
fi

# ─── 完成摘要 ──────────────────────────────────────────────────────
echo ""
echo -e "${CYAN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}║                    🎉 安裝完成！                         ║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "${CYAN}📁 模型路徑：${NC}"
echo "   擴散模型（GGUF/safetensors）：$DIFFUSION_DIR"
echo "   VAE：                          $VAE_DIR"
echo "   文字編碼器：                   $TEXT_ENC_DIR"
echo "   LoRA：                         $LORA_DIR"
echo "   Workflow：                     $WORKFLOW_DIR"
echo ""
echo -e "${CYAN}🚀 下一步：${NC}"
echo "   1) 執行 ~/run-comfyui.sh 啟動 ComfyUI"
echo "   2) 開啟瀏覽器：http://localhost:8188"
echo "   3) 載入 Workflow（拖曳 JSON 或透過 Load 按鈕）："
echo "      → qwen-image_workflow.json     （基礎版，Steps=20）"
echo "      → qwen-image-lora01.json       （⚡ 4-step，~5~15s，最快）"
echo "      → qwen-image-lora02.json       （⚡ 8-step，~10~25s，平衡）"
echo "      → qwen-image-lora03.json       （⚡ 8-step Batch=4 + SaveImage）"
echo "      → qwen-image-manga.json        （📖 多格漫畫，768×1024，4-step）"
echo "   4) LoRA Workflow 需先下載 Lightning LoRA（選項 7）"
echo "   5) 開始生成圖像！"
echo ""
echo -e "${CYAN}💡 模型搭配說明：${NC}"
echo "   GGUF 版（選項 1）→ 需搭配 ComfyUI-GGUF 節點（選項 6），使用 UNETLoaderGGUF"
echo "   safetensors 版（選項 2）→ 使用標準 UNETLoader 節點"
echo "   兩者皆需：Text Encoder（選項 3）+ VAE（選項 4）"
echo "   加速方案：Lightning LoRA（選項 7）→ Steps=4, CFG=1.0, Sampler=euler"
echo ""
echo -e "${CYAN}🔗 參考資料：${NC}"
echo "   GGUF 模型：https://huggingface.co/city96/Qwen-Image-gguf"
echo "   官方模型：https://huggingface.co/Comfy-Org/Qwen-Image_ComfyUI"
echo "   Lightning LoRA：https://huggingface.co/lightx2v/Qwen-Image-Lightning"
echo "   ComfyUI-GGUF：https://github.com/city96/ComfyUI-GGUF"
echo ""
echo -e "${GREEN}🌌 宇宙主腦 Qwen-Image 安裝完成。${NC}"
echo ""

## Changelog
# | 版本 | 日期       | 內容                                                                                     |
# | v1.4 | 2026-04-24 | manga.json 解析度改為 768×1024；強化提示詞與 Note；同步更新 script 說明文字              |
# | v1.3 | 2026-04-24 | 新增 qwen-image-manga.json 部署；漫畫 workflow 加入選項 5 清單                           |
# | v1.2 | 2026-04-24 | 新增 SCRIPT_DIR；選項 5 自動部署 lora01/lora02/lora03 Workflow JSON；更新完成摘要        |
# | v1.1 | 2026-04-23 | 新增選項 7：Lightning LoRA（4-step/8-step）下載、LORA_DIR 路徑、KSampler 提示            |
# | v1.0 | 2026-04-23 | 初始建立：GGUF/safetensors/VAE/TextEncoder/Workflow/ComfyUI-GGUF 節點安裝                |
