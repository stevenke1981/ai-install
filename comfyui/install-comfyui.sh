#!/bin/bash
n# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ================================================
# 宇宙主腦 - ComfyUI 完整安裝腳本
# 版本：v1.3 (2026-04-22)
# 功能：GPU 自動偵測 + CUDA/ROCm 選擇 + 自訂節點安裝
# 套件管理：uv（取代 pip/venv，速度更快）
# 支援：NVIDIA (CUDA) / AMD (ROCm) / CPU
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
echo "║        宇宙主腦 ComfyUI 完整安裝腳本 v1.0             ║"
echo "║    CUDA / ROCm / CPU 多後端支援 + 自訂節點             ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"

# ─── 1. 必要工具 ──────────────────────────────────────────────────
for cmd in curl git python3; do
    command -v "$cmd" &>/dev/null \
        || err "缺少工具：$cmd（sudo apt install -y $cmd）"
done

# ─── 1.5 安裝 / 確認 uv ──────────────────────────────────────────
hdr "📦 確認 uv 套件管理器..."
if ! command -v uv &>/dev/null; then
    ok "安裝 uv（Astral.sh）..."
    curl -LsSf https://astral.sh/uv/install.sh | sh
    export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
    ok "uv 安裝完成：$(uv --version)"
else
    export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
    ok "uv 已存在：$(uv --version)"
fi

# ─── 2. 目錄設定 ──────────────────────────────────────────────────
: "${COMFY_DIR:=$HOME/ComfyUI}"
MODELS_DIR="$COMFY_DIR/models"
CUSTOM_NODES_DIR="$COMFY_DIR/custom_nodes"
VENV_DIR="$COMFY_DIR/venv"
VERSION_FILE="$COMFY_DIR/.installed_version"

COMFY_REPO="comfyanonymous/ComfyUI"

# ─── 3. 取得最新版本 ──────────────────────────────────────────────
hdr "🌐 查詢 ComfyUI 最新版本..."
echo "  查詢 github.com/$COMFY_REPO ..."
RELEASE_JSON=$(curl -sf "https://api.github.com/repos/$COMFY_REPO/releases/latest" 2>/dev/null) \
    || { warn "無法查詢 GitHub API，將使用 main 分支"; LATEST_TAG="main"; }
LATEST_TAG="${LATEST_TAG:-$(echo "$RELEASE_JSON" | jq -r '.tag_name' 2>/dev/null || echo "main")}"
ok "最新版本：$LATEST_TAG"

# ─── 4. GPU 自動偵測 ──────────────────────────────────────────────
hdr "🔍 偵測 GPU..."
GPU_VENDOR="none"
RECOMMENDED_BACKEND="cpu"

if command -v nvidia-smi &>/dev/null && nvidia-smi --query-gpu=name --format=csv,noheader &>/dev/null 2>&1; then
    GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
    GPU_VRAM=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1)
    GPU_VENDOR="nvidia"
    RECOMMENDED_BACKEND="cuda"
    ok "NVIDIA GPU：$GPU_NAME (${GPU_VRAM}MiB VRAM)"

    # 取得 CUDA 版本
    CUDA_VER=$(nvidia-smi | grep "CUDA Version" | awk '{print $NF}' | tr -d '|')
    [ -n "$CUDA_VER" ] && ok "CUDA 版本：$CUDA_VER"
elif lspci 2>/dev/null | grep -qi "nvidia"; then
    GPU_VENDOR="nvidia"
    RECOMMENDED_BACKEND="cuda"
    ok "偵測到 NVIDIA GPU（未安裝 nvidia-smi）"
elif command -v rocm-smi &>/dev/null && rocm-smi &>/dev/null 2>&1; then
    GPU_NAME=$(rocm-smi --showproductname 2>/dev/null | grep -i "card\|gpu" | head -1 | awk '{print $NF}' || echo "AMD GPU")
    GPU_VENDOR="amd"
    RECOMMENDED_BACKEND="rocm"
    ok "AMD GPU (ROCm)：$GPU_NAME"
elif lspci 2>/dev/null | grep -qi "amd\|radeon"; then
    GPU_VENDOR="amd"
    RECOMMENDED_BACKEND="rocm"
    ok "偵測到 AMD GPU（建議安裝 ROCm）"
else
    warn "未偵測到支援的 GPU → 使用 CPU 模式"
fi

# ─── 5. 選擇後端 ──────────────────────────────────────────────────
case "$RECOMMENDED_BACKEND" in
    cuda) REC_NUM=1 ;;
    rocm) REC_NUM=2 ;;
    cpu)  REC_NUM=3 ;;
esac

hdr "📦 選擇 PyTorch 後端："
echo "   1) CUDA 12.x  - NVIDIA GPU (RTX 20xx / 30xx / 40xx 推薦)"
echo "   2) ROCm 6.x   - AMD GPU (RX 6000 / 7000 系列)"
echo "   3) CPU only   - 無 GPU 或相容性問題時使用"
echo "   4) CUDA 11.8  - 舊版 NVIDIA GPU"
echo ""
read -rp "請選擇 [1-4]（Enter = ${REC_NUM}）: " BACKEND_CHOICE
BACKEND_CHOICE="${BACKEND_CHOICE:-$REC_NUM}"

case "$BACKEND_CHOICE" in
    1)
        TORCH_INSTALL="torch torchvision torchaudio --extra-index-url https://download.pytorch.org/whl/cu124"
        BACKEND_NAME="CUDA 12.4"
        ;;
    2)
        TORCH_INSTALL="torch torchvision torchaudio --extra-index-url https://download.pytorch.org/whl/rocm6.2"
        BACKEND_NAME="ROCm 6.2"
        # AMD ROCm 額外設定
        if command -v rocm-smi &>/dev/null; then
            GPU_GFX=$(rocminfo 2>/dev/null | grep "gfx" | head -1 | awk '{print $2}' || echo "")
            if [ -n "$GPU_GFX" ]; then
                ok "AMD GPU 架構：$GPU_GFX"
                export HSA_OVERRIDE_GFX_VERSION="${GPU_GFX#gfx}"
                echo "  export HSA_OVERRIDE_GFX_VERSION=$HSA_OVERRIDE_GFX_VERSION  # 加入 ~/.bashrc 以永久生效"
            fi
        fi
        ;;
    3)
        TORCH_INSTALL="torch torchvision torchaudio"
        BACKEND_NAME="CPU only"
        ;;
    4)
        TORCH_INSTALL="torch torchvision torchaudio --extra-index-url https://download.pytorch.org/whl/cu118"
        BACKEND_NAME="CUDA 11.8"
        ;;
    *)
        err "無效選項"
        ;;
esac

ok "選擇：$BACKEND_NAME"

# ─── 6. 安裝/更新 ComfyUI ─────────────────────────────────────────
hdr "📥 安裝 ComfyUI..."

if [ -d "$COMFY_DIR/.git" ]; then
    INSTALLED_COMMIT=$(git -C "$COMFY_DIR" rev-parse --short HEAD 2>/dev/null || echo "未知")
    ok "已安裝 ComfyUI（commit: $INSTALLED_COMMIT）"
    read -rp "  更新到最新版本？[Y/n] " UPDATE_COMFY
    if [ "${UPDATE_COMFY,,}" != "n" ]; then
        git -C "$COMFY_DIR" pull
        ok "ComfyUI 已更新"
    fi
else
    ok "下載 ComfyUI..."
    git clone "https://github.com/$COMFY_REPO.git" "$COMFY_DIR" --depth 1
fi

mkdir -p "$MODELS_DIR"/{checkpoints,vae,text_encoders,loras,clip,diffusion_models,gguf} \
         "$CUSTOM_NODES_DIR"

# ─── 7. 建立虛擬環境 ──────────────────────────────────────────────
hdr "🐍 設定 Python 虛擬環境..."

if [ -d "$VENV_DIR" ]; then
    ok "虛擬環境已存在：$VENV_DIR"
else
    uv venv "$VENV_DIR"
    ok "虛擬環境已建立（uv）：$VENV_DIR"
fi

# 啟動 venv，改用 uv pip
source "$VENV_DIR/bin/activate"
PIP="uv pip"

# ─── 8. 安裝 PyTorch ──────────────────────────────────────────────
hdr "🔥 安裝 PyTorch ($BACKEND_NAME)..."

# 檢查是否已安裝
if python3 -c "import torch; print(torch.__version__)" 2>/dev/null; then
    TORCH_VER=$(python3 -c "import torch; print(torch.__version__)")
    ok "PyTorch 已安裝：$TORCH_VER"
    read -rp "  重新安裝 PyTorch？[y/N] " REINSTALL_TORCH
    if [ "${REINSTALL_TORCH,,}" = "y" ]; then
        $PIP install $TORCH_INSTALL
    fi
else
    ok "安裝 PyTorch $BACKEND_NAME..."
    $PIP install $TORCH_INSTALL
fi

# 驗證安裝
if [ "$BACKEND_NAME" != "CPU only" ]; then
    CUDA_AVAIL=$(python3 -c "import torch; print(torch.cuda.is_available())" 2>/dev/null || echo "false")
    ROCM_AVAIL=$(python3 -c "import torch; print(torch.cuda.is_available())" 2>/dev/null || echo "false")
    if [ "$CUDA_AVAIL" = "True" ] || [ "$ROCM_AVAIL" = "True" ]; then
        GPU_COUNT=$(python3 -c "import torch; print(torch.cuda.device_count())" 2>/dev/null || echo "0")
        ok "GPU 加速可用（$GPU_COUNT 個裝置）"
    else
        warn "GPU 加速不可用，將使用 CPU"
    fi
fi

# ─── 9. 安裝 ComfyUI 依賴 ─────────────────────────────────────────
hdr "📦 安裝 ComfyUI 依賴套件..."
$PIP install -r "$COMFY_DIR/requirements.txt" --quiet
ok "ComfyUI 依賴安裝完成"

# ─── 10. 自訂節點安裝 ─────────────────────────────────────────────
hdr "🔌 自訂節點安裝"
echo ""
echo "  常用自訂節點（可複選，輸入數字以空格分隔）："
echo "   1) ComfyUI-GGUF           - 支援 GGUF 模型推理 (city96)"
echo "   2) ComfyUI-Manager         - 節點管理器（必裝）"
echo "   3) ComfyUI-KJNodes         - 常用工具節點"
echo "   4) ComfyUI-LTXVideo        - LTX Video 影片生成"
echo "   5) ComfyUI-VideoHelperSuite - 影片輔助工具"
echo "   6) ComfyUI-Easy-Use        - 簡化 UI 節點"
echo "   7) ComfyUI-WanVideoWrapper - Wan 影片生成"
echo "   8) 全部安裝"
echo "   0) 跳過"
echo ""
read -rp "  請選擇 [0-8]（Enter = 1 2）: " NODE_CHOICES
NODE_CHOICES="${NODE_CHOICES:-1 2}"

declare -A NODE_REPOS
NODE_REPOS[1]="city96/ComfyUI-GGUF"
NODE_REPOS[2]="ltdrdata/ComfyUI-Manager"
NODE_REPOS[3]="kijai/ComfyUI-KJNodes"
NODE_REPOS[4]="Lightricks/ComfyUI-LTXVideo"
NODE_REPOS[5]="Kosinkadink/ComfyUI-VideoHelperSuite"
NODE_REPOS[6]="yolain/ComfyUI-Easy-Use"
NODE_REPOS[7]="kijai/ComfyUI-WanVideoWrapper"

SELECTED_NODES=()
if [ "$NODE_CHOICES" = "0" ]; then
    warn "跳過自訂節點安裝"
elif [ "$NODE_CHOICES" = "8" ]; then
    for i in "${!NODE_REPOS[@]}"; do
        SELECTED_NODES+=("$i")
    done
else
    for choice in $NODE_CHOICES; do
        [[ "$choice" =~ ^[1-7]$ ]] && SELECTED_NODES+=("$choice")
    done
fi

for idx in "${SELECTED_NODES[@]}"; do
    REPO="${NODE_REPOS[$idx]}"
    NODE_NAME=$(basename "$REPO")
    NODE_PATH="$CUSTOM_NODES_DIR/$NODE_NAME"

    echo ""
    if [ -d "$NODE_PATH/.git" ]; then
        ok "更新：$NODE_NAME"
        git -C "$NODE_PATH" pull --quiet
    else
        ok "安裝：$NODE_NAME (https://github.com/$REPO)"
        git clone "https://github.com/$REPO.git" "$NODE_PATH" --depth 1 --quiet
    fi

    # 安裝節點依賴
    if [ -f "$NODE_PATH/requirements.txt" ]; then
        $PIP install -r "$NODE_PATH/requirements.txt" --quiet
        ok "  依賴安裝完成"
    fi
    if [ -f "$NODE_PATH/install.py" ]; then
        python3 "$NODE_PATH/install.py" 2>/dev/null || true
    fi
done

# ─── 11. 建立啟動腳本 ─────────────────────────────────────────────
hdr "📝 建立啟動腳本..."
LAUNCH_SCRIPT="$HOME/run-comfyui.sh"

cat > "$LAUNCH_SCRIPT" << EOF
#!/bin/bash
# ComfyUI 啟動腳本（由 install-comfyui.sh 自動生成）
COMFY_DIR="$COMFY_DIR"
VENV_DIR="$VENV_DIR"

source "\$VENV_DIR/bin/activate"

# AMD ROCm 設定（如需要）
# export HSA_OVERRIDE_GFX_VERSION=10.3.0

LOCAL_IP=\$(hostname -I 2>/dev/null | awk '{print \$1}' || echo "localhost")

echo -e "\033[1;36m=== 啟動 ComfyUI ===\033[0m"
echo -e "\033[1;32m本機：http://127.0.0.1:8188\033[0m"
echo -e "\033[1;32m區域：http://\${LOCAL_IP}:8188\033[0m"
echo "按 Ctrl+C 停止"
echo ""

cd "\$COMFY_DIR"

# 自動偵測 ComfyUI-Manager，啟用 --enable-manager
EXTRA_ARGS=""
if [ -d "\$COMFY_DIR/custom_nodes/ComfyUI-Manager" ]; then
    EXTRA_ARGS="--enable-manager"
    echo -e "\033[1;32m  ✅ ComfyUI-Manager 偵測到 → 啟用 --enable-manager\033[0m"
fi

python3 main.py --listen 0.0.0.0 --port 8188 \$EXTRA_ARGS "\$@"
EOF

chmod +x "$LAUNCH_SCRIPT"
ok "啟動腳本：$LAUNCH_SCRIPT"

# 記錄版本
INSTALL_COMMIT=$(git -C "$COMFY_DIR" rev-parse --short HEAD 2>/dev/null || echo "unknown")
echo "$LATEST_TAG-$BACKEND_NAME-$INSTALL_COMMIT" > "$VERSION_FILE"

deactivate 2>/dev/null || true

# ─── 12. Workflow 範本下載 ────────────────────────────────────────
hdr "📑 下載 ComfyUI Workflow 範本..."
WORKFLOW_DIR="$COMFY_DIR/workflows"
mkdir -p "$WORKFLOW_DIR"

echo ""
echo "  選擇 Workflow 範本："
echo "   1) ERNIE Image Workflow（Comfy-Org 官方）"
echo "   2) FLUX.1-dev Workflow"
echo "   3) 全部下載"
echo "   0) 跳過"
echo ""
read -rp "  請選擇 [0-3]（Enter = 0）: " WF_CHOICE
WF_CHOICE="${WF_CHOICE:-0}"

if [ "$WF_CHOICE" != "0" ]; then
    WF_DL() {
        local URL="$1" TARGET="$2" LABEL="$3"
        if [ -f "$TARGET" ] && [ -s "$TARGET" ]; then
            ok "已存在：$LABEL"
        else
            echo "  ⬇️  下載 $LABEL..."
            wget -q --show-progress -O "$TARGET" "$URL" && ok "完成：$LABEL"
        fi
    }
    [[ "$WF_CHOICE" =~ ^[13]$ ]] && WF_DL \
        "https://raw.githubusercontent.com/Comfy-Org/workflow_templates/main/templates/image_ernie_image.json" \
        "$WORKFLOW_DIR/image_ernie_image.json" "ERNIE Image Workflow"
    [[ "$WF_CHOICE" =~ ^[23]$ ]] && WF_DL \
        "https://comfyanonymous.github.io/ComfyUI_examples/flux/flux1-dev.json" \
        "$WORKFLOW_DIR/flux1-dev.json" "FLUX.1-dev Workflow"
    ok "Workflow 下載至 $WORKFLOW_DIR"
fi

# ─── 13. 完成摘要 ─────────────────────────────────────────────────
echo -e "${CYAN}"
echo "╔══════════════════════════════════════════════════════════╗"
echo "║                    安裝完成 ✅                          ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"
ok "ComfyUI 目錄：$COMFY_DIR"
ok "後端：$BACKEND_NAME"
ok "版本：$(cat "$VERSION_FILE" 2>/dev/null || echo "未知")"
echo ""
echo "  模型目錄結構："
echo "    $MODELS_DIR/checkpoints/   ← 主模型（.safetensors/.ckpt）"
echo "    $MODELS_DIR/diffusion_models/ ← Flux/SDXL 模型"
echo "    $MODELS_DIR/gguf/          ← GGUF 模型（搭配 ComfyUI-GGUF）"
echo "    $MODELS_DIR/loras/         ← LoRA 模型"
echo "    $MODELS_DIR/vae/           ← VAE 模型"
echo ""
echo "  啟動 ComfyUI："
echo -e "  ${CYAN}$LAUNCH_SCRIPT${NC}"
echo -e "  ${CYAN}$LAUNCH_SCRIPT --auto-launch${NC}  # 自動開啟瀏覽器"
echo ""
echo "  ComfyUI-Manager 說明："
echo "    若已安裝 ComfyUI-Manager，啟動腳本自動加入 --enable-manager"
echo "    Manager 介面：http://localhost:8188 → 右上角 Manager 按鈕"
echo ""
echo "  Web 介面：http://localhost:8188"
echo ""
echo "  📥 下載 ERNIE Image / FLUX / Qwen 模型："
echo -e "  ${CYAN}bash ~/install/install-ernie-image.sh${NC}"

## Changelog
# | 版本 | 日期       | 內容                                                                          |
# | v1.3 | 2026-04-22 | run-comfyui.sh 自動偵測 ComfyUI-Manager 並加入 --enable-manager              |
# | v1.2 | 2026-04-24 | 新增第 12 節：ComfyUI Workflow JSON 範本下載（ERNIE Image / FLUX.1）          |
# | v1.1 | 2026-04-22 | 改用 uv 管理虛擬環境：自動安裝 uv，venv 改為 uv venv，pip 改為 uv pip        |
# | v1.0 | 2026-04-22 | 初始建立：GPU 偵測、CUDA/ROCm/CPU PyTorch、自訂節點選擇、啟動腳本生成        |
