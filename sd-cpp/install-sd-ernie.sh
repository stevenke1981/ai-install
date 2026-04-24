#!/bin/bash
n# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ================================================
# 宇宙主腦 - stable-diffusion.cpp 完整部署腳本
# 版本：v5.0 (2026-04-22)
# 功能：GPU 自動偵測 + 版本選擇 + ERNIE/LoRA 模型下載
# ================================================

set -e

RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
CYAN='\033[1;36m'
NC='\033[0m'

ok()   { echo -e "  ${GREEN}✅ $*${NC}"; }
warn() { echo -e "  ${YELLOW}⚠️  $*${NC}"; }
err()  { echo -e "${RED}❌ $*${NC}"; }
hdr()  { echo -e "\n${CYAN}$*${NC}"; }

echo -e "${CYAN}"
echo "╔══════════════════════════════════════════════════════════╗"
echo "║    宇宙主腦 stable-diffusion.cpp 完整部署工具 v5.0     ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"

# ─── 1. 必要工具 ──────────────────────────────────────────────────
for cmd in curl jq wget unzip; do
    if ! command -v "$cmd" &>/dev/null; then
        err "缺少工具：$cmd"
        echo "請執行：sudo apt update && sudo apt install -y curl jq wget unzip"
        exit 1
    fi
done

# ─── 2. 目錄 ──────────────────────────────────────────────────────
INSTALL_DIR="$HOME/sd-cpp"
BIN_DIR="$HOME/bin"
MODELS_DIR="$HOME/models"
DIFFUSION_DIR="$MODELS_DIR/diffusion_models"
VAE_DIR="$MODELS_DIR/vae"
TEXT_ENC_DIR="$MODELS_DIR/text_encoders"
LORA_DIR="$MODELS_DIR/extras/lora"
mkdir -p "$INSTALL_DIR" "$BIN_DIR" "$DIFFUSION_DIR" "$VAE_DIR" "$TEXT_ENC_DIR" "$LORA_DIR"

REPO="leejet/stable-diffusion.cpp"
HF="https://huggingface.co"

# ─── 3. 取得最新版本 ──────────────────────────────────────────────
hdr "🌐 取得最新 Release 版本資訊..."
RELEASE_JSON=$(curl -sf "https://api.github.com/repos/$REPO/releases/latest")
LATEST_TAG=$(echo "$RELEASE_JSON" | jq -r '.tag_name')
# Tag 格式：master-585-44cca3d → 取最後一段 hash
GIT_HASH="${LATEST_TAG##*-}"
BASE_NAME="sd-master-${GIT_HASH}"
ok "最新版本：$LATEST_TAG"

# ─── 4. GPU 自動偵測 ──────────────────────────────────────────────
hdr "🔍 偵測 GPU..."
RECOMMENDED_BACKEND="vulkan"

if command -v nvidia-smi &>/dev/null && nvidia-smi --query-gpu=name --format=csv,noheader &>/dev/null 2>&1; then
    GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
    ok "偵測到 NVIDIA GPU：$GPU_NAME → 建議 Vulkan"
    RECOMMENDED_BACKEND="vulkan"
elif lspci 2>/dev/null | grep -qi "nvidia"; then
    ok "偵測到 NVIDIA GPU（未安裝 nvidia-smi）→ 建議 Vulkan"
    RECOMMENDED_BACKEND="vulkan"
elif command -v rocm-smi &>/dev/null && rocm-smi &>/dev/null 2>&1; then
    ok "偵測到 AMD ROCm 環境 → 建議 ROCm"
    RECOMMENDED_BACKEND="rocm"
elif lspci 2>/dev/null | grep -qi "amd\|radeon"; then
    ok "偵測到 AMD GPU（未安裝 ROCm）→ 建議 Vulkan"
    RECOMMENDED_BACKEND="vulkan"
elif lspci 2>/dev/null | grep -qi "intel.*uhd\|intel.*iris\|intel.*graphics"; then
    ok "偵測到 Intel 整合顯示 → 建議 Vulkan"
    RECOMMENDED_BACKEND="vulkan"
else
    warn "未偵測到支援的 GPU → 建議 CPU 模式"
    RECOMMENDED_BACKEND="cpu"
fi

# ─── 5. 選擇後端版本 ──────────────────────────────────────────────
case "$RECOMMENDED_BACKEND" in
    vulkan) M_V=" ← 建議"; M_R=""; M_C=""; REC_NUM=1 ;;
    rocm)   M_V=""; M_R=" ← 建議"; M_C=""; REC_NUM=2 ;;
    cpu)    M_V=""; M_R=""; M_C=" ← 建議"; REC_NUM=3 ;;
esac

hdr "📦 選擇 stable-diffusion.cpp 後端版本："
echo "   1) Vulkan  - 適用 NVIDIA / AMD / Intel GPU${M_V}"
echo "   2) ROCm    - 適用 AMD GPU（需已安裝 ROCm）${M_R}"
echo "   3) CPU     - 僅使用 CPU，無需 GPU${M_C}"
echo ""
read -rp "請選擇 [1-3]（Enter = ${REC_NUM}）: " BACKEND_CHOICE
BACKEND_CHOICE="${BACKEND_CHOICE:-$REC_NUM}"

case "$BACKEND_CHOICE" in
    1) BACKEND="vulkan"; SUFFIX="-vulkan" ;;
    2) BACKEND="rocm";   SUFFIX="-rocm"   ;;
    3) BACKEND="cpu";    SUFFIX=""        ;;
    *) warn "無效選項，使用 Vulkan"; BACKEND="vulkan"; SUFFIX="-vulkan" ;;
esac
ok "後端：$BACKEND"

# ─── 6. 下載並安裝 sd-cpp 二進位 ─────────────────────────────────
hdr "📥 sd-cpp 二進位安裝..."

ASSET_FILE="${BASE_NAME}-bin-Linux-Ubuntu-24.04-x86_64${SUFFIX}.zip"
DOWNLOAD_URL="https://github.com/$REPO/releases/download/$LATEST_TAG/$ASSET_FILE"
LOCAL_ZIP="$INSTALL_DIR/$ASSET_FILE"

# 檢查已安裝版本
INSTALLED_VER=""
[ -f "$INSTALL_DIR/.installed_version" ] && INSTALLED_VER=$(cat "$INSTALL_DIR/.installed_version")

if [ "$INSTALLED_VER" = "${LATEST_TAG}-${BACKEND}" ] && [ -x "$INSTALL_DIR/sd-cli" ]; then
    ok "已安裝最新版 ($LATEST_TAG / $BACKEND)，跳過下載"
else
    if [ -f "$LOCAL_ZIP" ] && [ -s "$LOCAL_ZIP" ]; then
        ok "已有本地 zip：$ASSET_FILE"
    else
        echo "  ⬇️  下載 $ASSET_FILE..."
        wget --progress=bar:force -O "$LOCAL_ZIP" "$DOWNLOAD_URL"
    fi

    echo "  📦 解壓縮至 $INSTALL_DIR..."
    unzip -o "$LOCAL_ZIP" -d "$INSTALL_DIR"

    # 找 sd-cli（可能在子目錄）
    SD_CLI=$(find "$INSTALL_DIR" -type f -name "sd-cli" -executable 2>/dev/null | head -1)
    if [ -z "$SD_CLI" ]; then
        err "無法找到 sd-cli，請執行：ls -la $INSTALL_DIR"
        exit 1
    fi

    # 若在子目錄則搬移到根目錄
    SD_DIR=$(dirname "$SD_CLI")
    if [ "$SD_DIR" != "$INSTALL_DIR" ]; then
        mv "$SD_DIR"/* "$INSTALL_DIR/"
        rmdir "$SD_DIR" 2>/dev/null || true
    fi

    chmod +x "$INSTALL_DIR/sd-cli"
    ln -sf "$INSTALL_DIR/sd-cli" "$BIN_DIR/sd"
    echo "${LATEST_TAG}-${BACKEND}" > "$INSTALL_DIR/.installed_version"
    ok "sd-cli 安裝完成"
fi

# PATH
if [[ ":$PATH:" != *":$BIN_DIR:"* ]]; then
    echo 'export PATH="$HOME/bin:$PATH"' >> ~/.bashrc
    echo 'export PATH="$HOME/bin:$PATH"' >> ~/.zshrc 2>/dev/null || true
    ok "已將 ~/bin 加入 PATH（重開終端機或 source ~/.bashrc 生效）"
fi

# ─── 7. 模型下載 ──────────────────────────────────────────────────
hdr "🤖 ERNIE Image 模型下載"

# 7a. 選擇 ERNIE 變體
echo ""
echo "   選擇 ERNIE 擴散模型版本："
echo "   1) ERNIE-Image-Turbo（推薦，生成速度更快）"
echo "   2) ERNIE-Image（標準版）"
read -rp "請選擇 [1-2]（Enter = 1）: " ERNIE_VARIANT
ERNIE_VARIANT="${ERNIE_VARIANT:-1}"

case "$ERNIE_VARIANT" in
    2) ERNIE_REPO="unsloth/ERNIE-Image-GGUF";       ERNIE_PFX="ernie-image";       ERNIE_LABEL="ERNIE-Image" ;;
    *) ERNIE_REPO="unsloth/ERNIE-Image-Turbo-GGUF"; ERNIE_PFX="ernie-image-turbo"; ERNIE_LABEL="ERNIE-Image-Turbo" ;;
esac

# 7b. 選擇量化精度
echo ""
echo "   選擇量化精度（VRAM / 品質）："
echo "   1) Q4_K_M  ~4.7 GB  ★★★☆  推薦平衡"
echo "   2) Q5_K_M  ~5.5 GB  ★★★★  高品質"
echo "   3) Q8_0    ~8.1 GB  ★★★★★ 最高品質"
echo "   4) Q3_K_M  ~3.6 GB  ★★☆☆  低記憶體"
read -rp "請選擇 [1-4]（Enter = 1）: " QUANT_CHOICE
QUANT_CHOICE="${QUANT_CHOICE:-1}"

case "$QUANT_CHOICE" in
    2) QUANT="Q5_K_M" ;;
    3) QUANT="Q8_0"   ;;
    4) QUANT="Q3_K_M" ;;
    *) QUANT="Q4_K_M" ;;
esac

ERNIE_FILE="${ERNIE_PFX}-${QUANT}.gguf"
ERNIE_TARGET="$DIFFUSION_DIR/$ERNIE_FILE"

# 是否已有同變體的模型
if [ -f "$ERNIE_TARGET" ] && [ -s "$ERNIE_TARGET" ]; then
    ok "已有模型：$ERNIE_FILE（跳過下載）"
else
    # 偵測既有模型（任何量化版本）
    EXISTING_ERNIE=$(ls "$DIFFUSION_DIR"/${ERNIE_PFX}-*.gguf 2>/dev/null | head -1)
    if [ -n "$EXISTING_ERNIE" ]; then
        warn "偵測到既有模型：$(basename "$EXISTING_ERNIE")"
        read -rp "  使用既有模型，跳過下載 $ERNIE_FILE？(Y/n): " USE_EX
        if [[ "${USE_EX:-Y}" =~ ^[Yy] ]]; then
            ERNIE_TARGET="$EXISTING_ERNIE"
            ERNIE_FILE=$(basename "$EXISTING_ERNIE")
            ok "使用：$ERNIE_FILE"
        else
            echo "  ⬇️  下載 $ERNIE_LABEL ($QUANT)..."
            wget --progress=bar:force -O "$ERNIE_TARGET" \
                "$HF/$ERNIE_REPO/resolve/main/$ERNIE_FILE"
        fi
    else
        echo "  ⬇️  下載 $ERNIE_LABEL ($QUANT)..."
        wget --progress=bar:force -O "$ERNIE_TARGET" \
            "$HF/$ERNIE_REPO/resolve/main/$ERNIE_FILE"
    fi
fi

# 7c. VAE
hdr "🎨 VAE 下載"
VAE_TARGET="$VAE_DIR/flux2-vae.safetensors"
VAE_ALT="$VAE_DIR/flux2_ae.safetensors"

if [ -f "$VAE_TARGET" ] && [ -s "$VAE_TARGET" ]; then
    ok "已有 VAE：flux2-vae.safetensors（跳過）"
elif [ -f "$VAE_ALT" ] && [ -s "$VAE_ALT" ]; then
    ok "已有 VAE：flux2_ae.safetensors（跳過）"
    VAE_TARGET="$VAE_ALT"
else
    echo "  ⬇️  下載 VAE（~320 MB）..."
    wget --progress=bar:force -O "$VAE_TARGET" \
        "$HF/Comfy-Org/ERNIE-Image/resolve/main/vae/flux2-vae.safetensors"
fi

# 7d. 文字編碼器（Ministral-3B GGUF）
hdr "📝 文字編碼器下載（Ministral-3B）"

# 偵測既有 LLM（safetensors 或 GGUF）
LLM_TARGET=""
for candidate in \
    "$TEXT_ENC_DIR/ministral-3-3b.safetensors" \
    "$TEXT_ENC_DIR/Ministral-3-3B-Instruct-2512-Q4_K_M.gguf" \
    "$TEXT_ENC_DIR/Ministral-3-3B-Instruct-2512-Q5_K_M.gguf" \
    "$TEXT_ENC_DIR/Ministral-3-3B-Instruct-2512-Q8_0.gguf" \
    "$TEXT_ENC_DIR/Ministral-3-3B-Instruct-2512-Q3_K_M.gguf"; do
    if [ -f "$candidate" ] && [ -s "$candidate" ]; then
        LLM_TARGET="$candidate"
        break
    fi
done

if [ -n "$LLM_TARGET" ]; then
    ok "偵測到既有文字編碼器：$(basename "$LLM_TARGET")"
    read -rp "  使用既有模型，跳過下載？(Y/n): " USE_LLM
    if [[ "${USE_LLM:-Y}" =~ ^[Nn] ]]; then
        LLM_TARGET=""
    fi
fi

if [ -z "$LLM_TARGET" ]; then
    echo ""
    echo "   選擇 Ministral-3B 量化精度："
    echo "   1) Q4_K_M  推薦平衡"
    echo "   2) Q5_K_M  較高品質"
    echo "   3) Q8_0    最高品質"
    read -rp "請選擇 [1-3]（Enter = 1）: " LLM_Q
    LLM_Q="${LLM_Q:-1}"

    case "$LLM_Q" in
        2) LLM_QUANT="Q5_K_M" ;;
        3) LLM_QUANT="Q8_0"   ;;
        *) LLM_QUANT="Q4_K_M" ;;
    esac

    LLM_FILE="Ministral-3-3B-Instruct-2512-${LLM_QUANT}.gguf"
    LLM_TARGET="$TEXT_ENC_DIR/$LLM_FILE"
    echo "  ⬇️  下載 Ministral-3B ($LLM_QUANT)..."
    wget --progress=bar:force -O "$LLM_TARGET" \
        "$HF/unsloth/Ministral-3-3B-Instruct-2512-GGUF/resolve/main/$LLM_FILE"
fi

# ─── 8. 完成摘要 ──────────────────────────────────────────────────
echo ""
echo -e "${CYAN}╔══════════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}║                    🎉 部署完成！                         ║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${CYAN}版本：${NC}$LATEST_TAG ($BACKEND)"
echo -e "  ${CYAN}sd-cli：${NC}$INSTALL_DIR/sd-cli"
echo -e "  ${CYAN}全域指令：${NC}sd --help"
echo ""
echo -e "${CYAN}📁 模型路徑：${NC}"
echo "   擴散模型：$ERNIE_TARGET"
echo "   VAE：     $VAE_TARGET"
echo "   LLM：     $LLM_TARGET"
echo ""
echo -e "${CYAN}🚀 ERNIE Image 測試指令：${NC}"
echo ""
cat <<EOF
  LD_LIBRARY_PATH="$INSTALL_DIR" sd \\
    -m "$ERNIE_TARGET" \\
    --vae "$VAE_TARGET" \\
    --llm "$LLM_TARGET" \\
    -p "a beautiful mountain landscape at sunset" \\
    --steps 20 --cfg-scale 4.5 -v
EOF
echo ""
echo -e "${CYAN}🎨 搭配 LoRA：${NC}"
echo ""
cat <<EOF
  LD_LIBRARY_PATH="$INSTALL_DIR" sd \\
    -m "$ERNIE_TARGET" \\
    --vae "$VAE_TARGET" \\
    --llm "$LLM_TARGET" \\
    --lora-model-dir "$LORA_DIR" \\
    -p "a beautiful cat<lora:your_lora:0.8>" \\
    --steps 20 --cfg-scale 4.5 -v
EOF
echo ""
echo -e "${CYAN}💡 常用選項：${NC}"
echo "   --vae-on-cpu      降低 VRAM 用量（慢）"
echo "   -W 1024 -H 1024   指定輸出尺寸"
echo "   --threads N       指定 CPU 執行緒數"
echo "   -o output.png     指定輸出檔名"
echo "   LoRA 模型放入：$LORA_DIR"
echo ""
echo -e "${GREEN}🌌 宇宙主腦 v5.0 部署完成。${NC}"
