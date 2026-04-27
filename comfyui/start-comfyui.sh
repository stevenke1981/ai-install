#!/bin/bash
# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ================================================
# 宇宙主腦 - ComfyUI 安裝 + 啟動腳本
# 版本：v1.4 (2026-04-27)
# 功能：GPU 自動偵測 + CUDA/ROCm 選擇 + 自訂節點安裝 + 參數化啟動
# 套件管理：uv（取代 pip/venv，速度更快）
# 支援：NVIDIA (CUDA) / AMD (ROCm) / CPU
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
echo "║    宇宙主腦 ComfyUI 安裝 + 啟動腳本 v1.4              ║"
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
GPU_VRAM=0

if command -v nvidia-smi &>/dev/null && nvidia-smi --query-gpu=name --format=csv,noheader &>/dev/null 2>&1; then
    GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
    GPU_VRAM=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1)
    GPU_VENDOR="nvidia"
    RECOMMENDED_BACKEND="cuda"
    ok "NVIDIA GPU：$GPU_NAME (${GPU_VRAM}MiB VRAM)"
    CUDA_VER=$(nvidia-smi | grep "CUDA Version" | awk '{print $NF}' | tr -d '|')
    [ -n "$CUDA_VER" ] && ok "CUDA 版本：$CUDA_VER"
elif lspci 2>/dev/null | grep -qi "nvidia"; then
    GPU_VENDOR="nvidia"; RECOMMENDED_BACKEND="cuda"
    ok "偵測到 NVIDIA GPU（未安裝 nvidia-smi）"
elif command -v rocm-smi &>/dev/null && rocm-smi &>/dev/null 2>&1; then
    GPU_NAME=$(rocm-smi --showproductname 2>/dev/null | grep -i "card\|gpu" | head -1 | awk '{print $NF}' || echo "AMD GPU")
    GPU_VENDOR="amd"; RECOMMENDED_BACKEND="rocm"
    ok "AMD GPU (ROCm)：$GPU_NAME"
elif lspci 2>/dev/null | grep -qi "amd\|radeon"; then
    GPU_VENDOR="amd"; RECOMMENDED_BACKEND="rocm"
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

source "$VENV_DIR/bin/activate"
PIP="uv pip"

# ─── 8. 安裝 PyTorch ──────────────────────────────────────────────
hdr "🔥 安裝 PyTorch ($BACKEND_NAME)..."

if python3 -c "import torch; print(torch.__version__)" 2>/dev/null; then
    TORCH_VER=$(python3 -c "import torch; print(torch.__version__)")
    ok "PyTorch 已安裝：$TORCH_VER"
    read -rp "  重新安裝 PyTorch？[y/N] " REINSTALL_TORCH
    [ "${REINSTALL_TORCH,,}" = "y" ] && $PIP install $TORCH_INSTALL
else
    ok "安裝 PyTorch $BACKEND_NAME..."
    $PIP install $TORCH_INSTALL
fi

if [ "$BACKEND_NAME" != "CPU only" ]; then
    CUDA_AVAIL=$(python3 -c "import torch; print(torch.cuda.is_available())" 2>/dev/null || echo "false")
    if [ "$CUDA_AVAIL" = "True" ]; then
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
echo "   1) ComfyUI-GGUF            - 支援 GGUF 模型推理 (city96)"
echo "   2) ComfyUI-Manager         - 節點管理器（必裝）"
echo "   3) ComfyUI-KJNodes         - 常用工具節點"
echo "   4) ComfyUI-LTXVideo        - LTX Video 影片生成"
echo "   5) ComfyUI-VideoHelperSuite - 影片輔助工具"
echo "   6) ComfyUI-Easy-Use        - 簡化 UI 節點"
echo "   7) ComfyUI-WanVideoWrapper  - Wan 影片生成"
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
    for i in "${!NODE_REPOS[@]}"; do SELECTED_NODES+=("$i"); done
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
    [ -f "$NODE_PATH/requirements.txt" ] && $PIP install -r "$NODE_PATH/requirements.txt" --quiet \
        && ok "  依賴安裝完成"
    [ -f "$NODE_PATH/install.py" ] && python3 "$NODE_PATH/install.py" 2>/dev/null || true
done

# ─── 11. 建立啟動腳本 ─────────────────────────────────────────────
hdr "📝 建立啟動腳本（~/run-comfyui.sh）..."
LAUNCH_SCRIPT="$HOME/run-comfyui.sh"
LOCAL_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || echo "localhost")

cat > "$LAUNCH_SCRIPT" << 'RUNEOF'
#!/bin/bash
# ComfyUI 啟動腳本（由 start-comfyui.sh 自動生成）
# ════════════════════════════════════════════════
# 直接執行：~/run-comfyui.sh
# 傳入額外參數：~/run-comfyui.sh --highvram --auto-launch
# ════════════════════════════════════════════════

COMFY_DIR="${COMFY_DIR:-$HOME/ComfyUI}"
VENV_DIR="$COMFY_DIR/venv"

[ -f "$VENV_DIR/bin/activate" ] || { echo "❌ 找不到 venv：$VENV_DIR"; exit 1; }
source "$VENV_DIR/bin/activate"

# ── 預設啟動參數（可依需求取消注解）─────────────────────────────
ARGS=(
    --listen 0.0.0.0          # 允許區域網路連線（僅本機改 127.0.0.1）
    --port 8188               # Web UI 連接埠
    --preview-method auto     # 預覽：auto / taesd / latent2rgb / none
    # --highvram              # ≥ 12GB VRAM：保留模型在 GPU（速度最快）
    # --lowvram               # 4-8GB VRAM：逐層計算節省記憶體
    # --novram                # < 4GB VRAM：全部移至 CPU RAM
    # --cpu                   # 純 CPU 模式（無 GPU）
    --fp16-vae                # VAE 精度：fp16（推薦）/ bf16 / fp32
    # --bf16-vae              # RTX 30/40xx 可改用 bf16，品質更佳
    # --use-pytorch-cross-attention  # 停用 xformers，使用 PyTorch 原生 Attention
    # --use-flash-attention   # Flash Attention 2（Ampere+ GPU，需支援）
    # --disable-xformers      # 強制停用 xformers
    # --cuda-device 0         # 指定 GPU 編號（多 GPU 時使用）
    # --cuda-malloc            # 使用 PyTorch CUDA allocator（某些情況更快）
    # --dont-upcast-attention  # 停用 Attention upcasting（節省 VRAM）
    # --auto-launch           # 自動開啟瀏覽器
    # --output-directory ~/ComfyUI-output   # 自訂輸出目錄
    # --extra-model-paths-config ~/ComfyUI/extra_model_paths.yaml
)

# ── ComfyUI-Manager 自動偵測 ─────────────────────────────────────
[ -d "$COMFY_DIR/custom_nodes/ComfyUI-Manager" ] && ARGS+=(--enable-manager)

# ── 顯示連線資訊 ─────────────────────────────────────────────────
LOCAL_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || echo "localhost")
PORT=$(printf '%s\n' "${ARGS[@]}" | grep -A1 '\-\-port' | tail -1)
PORT="${PORT:-8188}"

echo -e "\033[1;36m╔══════════════════════════════════════════════╗\033[0m"
echo -e "\033[1;36m║         宇宙主腦 ComfyUI 啟動中             ║\033[0m"
echo -e "\033[1;36m╚══════════════════════════════════════════════╝\033[0m"
echo -e "\033[1;32m  本機：http://127.0.0.1:${PORT}\033[0m"
echo -e "\033[1;32m  區域：http://${LOCAL_IP}:${PORT}\033[0m"
echo "  按 Ctrl+C 停止"
echo ""

cd "$COMFY_DIR"
exec python3 main.py "${ARGS[@]}" "$@"
RUNEOF

chmod +x "$LAUNCH_SCRIPT"
ok "啟動腳本：$LAUNCH_SCRIPT"
info "直接執行：$LAUNCH_SCRIPT"
info "傳入額外參數：$LAUNCH_SCRIPT --auto-launch --highvram"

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
echo "    $MODELS_DIR/checkpoints/       ← 主模型（.safetensors/.ckpt）"
echo "    $MODELS_DIR/diffusion_models/  ← Flux/ERNIE/SDXL 模型"
echo "    $MODELS_DIR/gguf/             ← GGUF 模型（搭配 ComfyUI-GGUF）"
echo "    $MODELS_DIR/loras/            ← LoRA 模型"
echo "    $MODELS_DIR/vae/              ← VAE 模型"
echo ""
echo "  📥 下載模型與 Workflow："
echo -e "  ${CYAN}bash $(dirname "$0")/manage-comfyui.sh${NC}"
echo ""

# ─── 14. 啟動 ComfyUI ────────────────────────────────────────────
hdr "🚀 啟動 ComfyUI"
echo ""
read -rp "  現在啟動 ComfyUI？[Y/n] " START_NOW
if [ "${START_NOW,,}" = "n" ]; then
    echo ""
    info "稍後啟動請執行："
    info "  $LAUNCH_SCRIPT"
    info "  或直接傳入參數：$LAUNCH_SCRIPT --highvram --auto-launch"
    exit 0
fi

# ── VRAM 模式 ────────────────────────────────────────────────────
echo ""
echo "  ┌─ VRAM 模式（依 GPU 記憶體選擇）──────────────────────┐"
echo "  │  1) normalvram   ★預設（8-12GB，自動管理）          │"
echo "  │  2) highvram     速度最快（≥ 12GB，模型留在 GPU）    │"
echo "  │  3) lowvram      省記憶體（4-8GB，逐層計算）         │"
echo "  │  4) novram       極省（< 4GB，全移至 CPU RAM）       │"
echo "  │  5) cpu          純 CPU 模式（無 GPU）               │"
echo "  └───────────────────────────────────────────────────────┘"
# 依偵測到的 VRAM 推薦預設值
if   (( GPU_VRAM >= 12000 )); then REC_VM=2
elif (( GPU_VRAM >= 6000  )); then REC_VM=1
elif (( GPU_VRAM >= 3000  )); then REC_VM=3
elif (( GPU_VRAM > 0      )); then REC_VM=4
else REC_VM=5; fi
read -rp "  請選擇 [1-5]（Enter=${REC_VM}）：" VM
VM="${VM:-$REC_VM}"
case "$VM" in
    2) VRAM_F=(--highvram) ;;
    3) VRAM_F=(--lowvram)  ;;
    4) VRAM_F=(--novram)   ;;
    5) VRAM_F=(--cpu)      ;;
    *) VRAM_F=()           ;;
esac

# ── VAE 精度 ─────────────────────────────────────────────────────
echo ""
echo "  ┌─ VAE 精度 ────────────────────────────────────────────┐"
echo "  │  1) fp16   ★推薦（速度/品質平衡，大多數 GPU）         │"
echo "  │  2) bf16   （RTX 30/40xx / A100 更佳，Ampere+）       │"
echo "  │  3) fp32   全精度（較慢，耗 VRAM，相容性最好）        │"
echo "  └───────────────────────────────────────────────────────┘"
read -rp "  請選擇 [1-3]（Enter=1）：" PM
PM="${PM:-1}"
case "$PM" in
    2) PREC_F=(--bf16-vae) ;;
    3) PREC_F=(--fp32-vae) ;;
    *) PREC_F=(--fp16-vae) ;;
esac

# ── Attention 實作 ───────────────────────────────────────────────
echo ""
echo "  ┌─ Attention 實作 ──────────────────────────────────────┐"
echo "  │  1) xformers   ★最快（需已安裝 xformers）            │"
echo "  │  2) pytorch    原生（最相容，無需額外套件）           │"
echo "  │  3) flash      Flash Attention 2（Ampere+ 限定）      │"
echo "  └───────────────────────────────────────────────────────┘"
HAS_XF=$(python3 -c "import xformers" 2>/dev/null && echo "yes" || echo "no")
[ "$HAS_XF" = "yes" ] && REC_ATT=1 || REC_ATT=2
read -rp "  請選擇 [1-3]（Enter=${REC_ATT}）：" ATT
ATT="${ATT:-$REC_ATT}"
case "$ATT" in
    2) ATT_F=(--use-pytorch-cross-attention) ;;
    3) ATT_F=(--use-flash-attention) ;;
    *) ATT_F=() ;;  # xformers：ComfyUI 預設會自動使用
esac

# ── 預覽方式 ─────────────────────────────────────────────────────
echo ""
echo "  ┌─ 預覽方式 ────────────────────────────────────────────┐"
echo "  │  1) auto       ★自動選擇（推薦）                     │"
echo "  │  2) taesd      快速近似（省 VRAM，略低品質）          │"
echo "  │  3) latent2rgb 最快色塊（極省，僅輪廓參考）           │"
echo "  │  4) none       停用預覽（最省 VRAM）                  │"
echo "  └───────────────────────────────────────────────────────┘"
read -rp "  請選擇 [1-4]（Enter=1）：" PV
PV="${PV:-1}"
case "$PV" in
    2) PREV_F=(--preview-method taesd)      ;;
    3) PREV_F=(--preview-method latent2rgb) ;;
    4) PREV_F=(--preview-method none)       ;;
    *) PREV_F=(--preview-method auto)       ;;
esac

# ── 連線設定 ─────────────────────────────────────────────────────
echo ""
read -rp "  Port [Enter=8188]：" PORT_IN
PORT="${PORT_IN:-8188}"

read -rp "  自動開啟瀏覽器？[y/N]：" AL_IN
[[ "${AL_IN,,}" == "y" ]] && AL_F=(--auto-launch) || AL_F=()

# ── 組合啟動指令 ─────────────────────────────────────────────────
LAUNCH_ARGS=(
    --listen 0.0.0.0
    --port "$PORT"
    "${VRAM_F[@]}"
    "${PREC_F[@]}"
    "${ATT_F[@]}"
    "${PREV_F[@]}"
    "${AL_F[@]}"
)
# ComfyUI-Manager 自動加入
[ -d "$CUSTOM_NODES_DIR/ComfyUI-Manager" ] && LAUNCH_ARGS+=(--enable-manager)

# ── 顯示啟動摘要 ─────────────────────────────────────────────────
echo ""
echo -e "  ${BOLD}啟動設定摘要：${NC}"
echo "  ─────────────────────────────────────────────────"
printf "  %-20s %s\n" "VRAM 模式："    "${VRAM_F[*]:-normalvram（預設）}"
printf "  %-20s %s\n" "VAE 精度："     "${PREC_F[*]}"
printf "  %-20s %s\n" "Attention："    "${ATT_F[*]:-xformers（預設）}"
printf "  %-20s %s\n" "預覽方式："     "${PREV_F[*]}"
printf "  %-20s %s\n" "Port："         "$PORT"
printf "  %-20s %s\n" "自動開啟瀏覽器：" "${AL_F[*]:-否}"
echo "  ─────────────────────────────────────────────────"
echo ""
echo -e "  ${BOLD}完整指令：${NC}"
echo "  python3 main.py ${LAUNCH_ARGS[*]}"
echo ""
echo -e "  ${GREEN}本機：http://127.0.0.1:$PORT${NC}"
echo -e "  ${GREEN}區域：http://$LOCAL_IP:$PORT${NC}"
echo ""
echo "  按 Ctrl+C 停止 ComfyUI"
echo ""

# ── 啟動 ─────────────────────────────────────────────────────────
cd "$COMFY_DIR"
source "$VENV_DIR/bin/activate"
exec python3 main.py "${LAUNCH_ARGS[@]}"

## Changelog
# | 版本 | 日期       | 內容                                                                              |
# | v1.4 | 2026-04-27 | 改名 start-comfyui.sh；第 14 節：互動式啟動設定（VRAM/精度/Attention/預覽/Port） |
# |      |            | 更新 run-comfyui.sh 模板加入完整參數說明；參考改為 manage-comfyui.sh             |
# | v1.3 | 2026-04-22 | run-comfyui.sh 自動偵測 ComfyUI-Manager 並加入 --enable-manager                  |
# | v1.2 | 2026-04-24 | 新增第 12 節：ComfyUI Workflow JSON 範本下載                                     |
# | v1.1 | 2026-04-22 | 改用 uv 管理虛擬環境                                                             |
# | v1.0 | 2026-04-22 | 初始建立：GPU 偵測、CUDA/ROCm/CPU PyTorch、自訂節點選擇、啟動腳本生成            |
