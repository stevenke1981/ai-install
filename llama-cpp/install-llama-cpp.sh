#!/bin/bash
n# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ================================================
# 宇宙主腦 - llama.cpp 完整安裝管理腳本
# 版本：v1.1 (2026-04-22)
# 功能：GPU 自動偵測 + 動態 GitHub 版本獲取 + 多後端支援
#       + 自訂 Web UI（公式複製、程式碼複製、Markdown 下載）
# 支援：CUDA (ai-dock) / Vulkan / CPU / 自行編譯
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
echo "║       宇宙主腦 llama.cpp 完整安裝管理工具 v1.0        ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"

# ─── 1. 必要工具 ──────────────────────────────────────────────────
for cmd in curl jq wget tar; do
    if ! command -v "$cmd" &>/dev/null; then
        err "缺少工具：$cmd"
        echo "請執行：sudo apt update && sudo apt install -y curl jq wget tar"
        exit 1
    fi
done

# ─── 2. 目錄設定 ──────────────────────────────────────────────────
LLAMA_DIR="$HOME/llama.cpp"
: "${MODEL_DIR:=$HOME/models}"
WEB_DIR="$LLAMA_DIR/web"
mkdir -p "$LLAMA_DIR" "$MODEL_DIR" "$WEB_DIR"
VERSION_FILE="$LLAMA_DIR/.installed_version"

AIDOCK_REPO="ai-dock/llama.cpp-cuda"
OFFICIAL_REPO="ggerganov/llama.cpp"

# ─── 3. GPU 自動偵測 ──────────────────────────────────────────────
hdr "🔍 偵測 GPU..."
GPU_VENDOR="none"
RECOMMENDED_BACKEND="cpu"

if command -v nvidia-smi &>/dev/null && nvidia-smi --query-gpu=name --format=csv,noheader &>/dev/null 2>&1; then
    GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
    GPU_VRAM=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1)
    GPU_VENDOR="nvidia"
    RECOMMENDED_BACKEND="cuda"
    ok "NVIDIA GPU：$GPU_NAME (${GPU_VRAM}MiB VRAM)"
elif lspci 2>/dev/null | grep -qi "nvidia"; then
    GPU_VENDOR="nvidia"
    RECOMMENDED_BACKEND="vulkan"
    ok "偵測到 NVIDIA GPU（未安裝 nvidia-smi）→ 建議 Vulkan"
elif command -v rocm-smi &>/dev/null && rocm-smi &>/dev/null 2>&1; then
    GPU_VENDOR="amd"
    RECOMMENDED_BACKEND="vulkan"
    ok "偵測到 AMD GPU (ROCm) → 建議 Vulkan"
elif lspci 2>/dev/null | grep -qi "amd\|radeon"; then
    GPU_VENDOR="amd"
    RECOMMENDED_BACKEND="vulkan"
    ok "偵測到 AMD GPU → 建議 Vulkan"
else
    warn "未偵測到支援的 GPU → 建議 CPU 模式"
fi

# ─── 4. 選擇後端 ──────────────────────────────────────────────────
case "$RECOMMENDED_BACKEND" in
    cuda)   REC_NUM=1 ;;
    vulkan) REC_NUM=2 ;;
    cpu)    REC_NUM=3 ;;
esac

hdr "📦 選擇安裝後端："
echo "   1) CUDA  (ai-dock 預編譯)  - NVIDIA GPU 最佳效能，自動抓最新版"
echo "   2) Vulkan (官方預編譯)      - 通用 NVIDIA/AMD/Intel GPU"
echo "   3) CPU   (官方預編譯)       - 最穩定，無需 GPU"
echo "   4) 自行編譯 CUDA            - 最新版 + 自訂 CUDA 架構"
echo "   5) 查看已安裝版本並退出"
echo ""
read -rp "請選擇 [1-5]（Enter = ${REC_NUM}）: " BACKEND_CHOICE
BACKEND_CHOICE="${BACKEND_CHOICE:-$REC_NUM}"

# ─── 5. 動態取得最新版本 ──────────────────────────────────────────
hdr "🌐 查詢 GitHub 最新版本..."

OFFICIAL_JSON=""
AIDOCK_JSON=""
OFFICIAL_TAG=""
AIDOCK_TAG=""
DOWNLOAD_URL=""
BACKEND=""
TARGET_VER=""

case "$BACKEND_CHOICE" in
    1)
        BACKEND="cuda-aidock"
        echo "  查詢 github.com/$AIDOCK_REPO/releases ..."
        AIDOCK_JSON=$(curl -sf "https://api.github.com/repos/$AIDOCK_REPO/releases/latest") \
            || err "無法連接 GitHub API，請檢查網路"
        AIDOCK_TAG=$(echo "$AIDOCK_JSON" | jq -r '.tag_name')
        TARGET_VER="$AIDOCK_TAG"
        ok "ai-dock 最新版本：$AIDOCK_TAG"

        # 從 assets 列出可用 CUDA 版本
        CUDA_ASSETS=$(echo "$AIDOCK_JSON" | jq -r '.assets[].name' 2>/dev/null \
            | grep -E "\.tar\.gz$" | sort -V || echo "")
        if [ -z "$CUDA_ASSETS" ]; then
            warn "無法列出 assets，使用預設 CUDA 12.8"
            CUDA_VER="12.8"
        else
            echo ""
            echo "  可用版本："
            mapfile -t ASSET_ARR < <(echo "$CUDA_ASSETS")
            for i in "${!ASSET_ARR[@]}"; do
                printf "    %2d) %s\n" $((i+1)) "${ASSET_ARR[$i]}"
            done
            echo ""
            read -rp "  請選擇版本 [1-${#ASSET_ARR[@]}]（Enter = 最新）: " ASSET_CHOICE
            if [ -z "$ASSET_CHOICE" ]; then
                CHOSEN_ASSET="${ASSET_ARR[-1]}"
            else
                CHOSEN_ASSET="${ASSET_ARR[$((ASSET_CHOICE-1))]}"
            fi
            ok "選擇：$CHOSEN_ASSET"
            DOWNLOAD_URL="https://github.com/$AIDOCK_REPO/releases/download/$AIDOCK_TAG/$CHOSEN_ASSET"
        fi
        if [ -z "$DOWNLOAD_URL" ]; then
            CUDA_VER=$(echo "$CUDA_ASSETS" | grep -oP 'cuda-\K[0-9]+\.[0-9]+' | sort -V | tail -1)
            CUDA_VER="${CUDA_VER:-12.8}"
            CHOSEN_ASSET="llama.cpp-${AIDOCK_TAG}-cuda-${CUDA_VER}.tar.gz"
            DOWNLOAD_URL="https://github.com/$AIDOCK_REPO/releases/download/$AIDOCK_TAG/$CHOSEN_ASSET"
        fi
        ;;
    2)
        BACKEND="vulkan"
        echo "  查詢 github.com/$OFFICIAL_REPO/releases ..."
        OFFICIAL_JSON=$(curl -sf "https://api.github.com/repos/$OFFICIAL_REPO/releases/latest") \
            || err "無法連接 GitHub API，請檢查網路"
        OFFICIAL_TAG=$(echo "$OFFICIAL_JSON" | jq -r '.tag_name')
        TARGET_VER="$OFFICIAL_TAG"
        ok "官方最新版本：$OFFICIAL_TAG"
        OFFICIAL_FILENAME="llama-${OFFICIAL_TAG}-bin-ubuntu-vulkan-x64.zip"
        DOWNLOAD_URL="https://github.com/$OFFICIAL_REPO/releases/download/$OFFICIAL_TAG/$OFFICIAL_FILENAME"
        ;;
    3)
        BACKEND="cpu"
        echo "  查詢 github.com/$OFFICIAL_REPO/releases ..."
        OFFICIAL_JSON=$(curl -sf "https://api.github.com/repos/$OFFICIAL_REPO/releases/latest") \
            || err "無法連接 GitHub API，請檢查網路"
        OFFICIAL_TAG=$(echo "$OFFICIAL_JSON" | jq -r '.tag_name')
        TARGET_VER="$OFFICIAL_TAG"
        ok "官方最新版本：$OFFICIAL_TAG"
        OFFICIAL_FILENAME="llama-${OFFICIAL_TAG}-bin-ubuntu-cpu-x64.zip"
        DOWNLOAD_URL="https://github.com/$OFFICIAL_REPO/releases/download/$OFFICIAL_TAG/$OFFICIAL_FILENAME"
        ;;
    4)
        BACKEND="cuda-compile"
        echo "  查詢 github.com/$OFFICIAL_REPO/releases ..."
        OFFICIAL_JSON=$(curl -sf "https://api.github.com/repos/$OFFICIAL_REPO/releases/latest") \
            || err "無法連接 GitHub API，請檢查網路"
        OFFICIAL_TAG=$(echo "$OFFICIAL_JSON" | jq -r '.tag_name')
        TARGET_VER="$OFFICIAL_TAG"
        ok "將編譯版本：$OFFICIAL_TAG"
        # 偵測 CUDA 架構
        if command -v nvidia-smi &>/dev/null; then
            COMPUTE_CAP=$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null \
                | head -1 | tr -d '.')
            ok "CUDA Compute Capability：$COMPUTE_CAP"
        else
            COMPUTE_CAP="86"
            warn "未能偵測 CUDA 架構，預設 86 (Ampere/RTX 30xx)"
        fi
        ;;
    5)
        hdr "📋 已安裝版本資訊"
        if [ -f "$VERSION_FILE" ]; then
            echo "  版本記錄：$(cat "$VERSION_FILE")"
        else
            warn "尚未安裝或無版本記錄"
        fi
        for f in llama-cli llama-server llama-bench; do
            if [ -f "$LLAMA_DIR/$f" ]; then
                ok "$f：$(ls -lh "$LLAMA_DIR/$f" | awk '{print $5, $6, $7, $8}')"
            else
                warn "$f：未找到"
            fi
        done
        exit 0
        ;;
    *)
        err "無效選項"
        ;;
esac

# ─── 6. 檢查是否已安裝同版本 ──────────────────────────────────────
if [ "$BACKEND" != "cuda-compile" ]; then
    INSTALLED_VER=$(cat "$VERSION_FILE" 2>/dev/null || echo "")
    if [ "$INSTALLED_VER" = "${TARGET_VER}-${BACKEND}" ] && [ -f "$LLAMA_DIR/llama-cli" ]; then
        ok "已安裝最新版本 $TARGET_VER ($BACKEND)"
        read -rp "  是否重新下載覆蓋？[y/N] " FORCE_DL
        [ "${FORCE_DL,,}" != "y" ] && { ok "保留現有安裝"; exit 0; }
    fi
fi

# ─── 7. 安裝 ──────────────────────────────────────────────────────
hdr "⬇️  開始安裝..."

if [ "$BACKEND" = "cuda-compile" ]; then
    for cmd in cmake g++ git; do
        command -v "$cmd" &>/dev/null \
            || err "缺少 $cmd，請執行：sudo apt install -y cmake g++ git"
    done
    command -v nvcc &>/dev/null \
        || err "缺少 nvcc，請先安裝 CUDA Toolkit：https://developer.nvidia.com/cuda-downloads"

    SRC_DIR="$LLAMA_DIR/source"
    if [ -d "$SRC_DIR/.git" ]; then
        ok "更新原始碼..."
        git -C "$SRC_DIR" pull
    else
        ok "下載原始碼（ggerganov/llama.cpp）..."
        git clone "https://github.com/$OFFICIAL_REPO.git" "$SRC_DIR" --depth 1
    fi

    BUILD_DIR="$SRC_DIR/build"
    mkdir -p "$BUILD_DIR"
    cd "$BUILD_DIR"
    ok "配置 CMake (CUDA arch=$COMPUTE_CAP)..."
    cmake .. -DLLAMA_CUDA=ON \
             -DCMAKE_CUDA_ARCHITECTURES="$COMPUTE_CAP" \
             -DCMAKE_BUILD_TYPE=Release
    NPROC=$(nproc)
    ok "編譯中（$NPROC 執行緒，預計 5~15 分鐘）..."
    cmake --build . --config Release -j "$NPROC"
    ok "複製執行檔..."
    for bin in llama-cli llama-server llama-bench; do
        [ -f "bin/$bin" ] && cp "bin/$bin" "$LLAMA_DIR/"
    done
    echo "cuda-compile-${OFFICIAL_TAG}" > "$VERSION_FILE"
    cd "$LLAMA_DIR"
else
    TMP_FILE="/tmp/llama_install_$$.tmp"
    ok "下載：$DOWNLOAD_URL"
    wget --progress=bar:force:noscroll -O "$TMP_FILE" "$DOWNLOAD_URL"
    ok "解壓縮到 $LLAMA_DIR..."
    if echo "$DOWNLOAD_URL" | grep -q "\.zip$"; then
        command -v unzip &>/dev/null || sudo apt-get install -y unzip
        unzip -o "$TMP_FILE" -d "$LLAMA_DIR"
    else
        tar -xzf "$TMP_FILE" -C "$LLAMA_DIR" --strip-components=1
    fi
    rm -f "$TMP_FILE"
    echo "${TARGET_VER}-${BACKEND}" > "$VERSION_FILE"
fi

chmod +x "$LLAMA_DIR"/llama-* 2>/dev/null || true

# ─── 8. NCCL 相依性檢查 (ai-dock CUDA 版) ────────────────────────
if [ "$BACKEND" = "cuda-aidock" ]; then
    if ! ldconfig -p 2>/dev/null | grep -q "libnccl"; then
        warn "缺少 NCCL 函式庫（ai-dock CUDA 版需要）"
        echo ""
        read -rp "  立即安裝 libnccl2？[Y/n] " INSTALL_NCCL
        if [ "${INSTALL_NCCL,,}" != "n" ]; then
            sudo apt update && sudo apt install -y libnccl2 libnccl-dev
            ok "NCCL 安裝完成"
        fi
    else
        ok "NCCL 函式庫已存在"
    fi
fi

# ─── 9. 建立自訂 Web UI ───────────────────────────────────────────
hdr "🌐 建立自訂 Web UI..."
mkdir -p "$WEB_DIR"

cat << 'HTMLEOF' > "$WEB_DIR/index.html"
<!DOCTYPE html>
<html lang="zh-TW">
<head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>🧠 宇宙主腦 Chat</title>
<link rel="stylesheet" href="https://cdnjs.cloudflare.com/ajax/libs/highlight.js/11.9.0/styles/github-dark.min.css">
<link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/katex@0.16.22/dist/katex.min.css">
<style>
:root{
  --bg:#0d1117;--bg2:#161b22;--bg3:#21262d;--border:#30363d;
  --txt:#e6edf3;--txt2:#8b949e;--accent:#58a6ff;--green:#3fb950;
  --red:#f85149;--yellow:#d29922;--user-bg:#1f4068
}
*,*::before,*::after{box-sizing:border-box;margin:0;padding:0}
body{font-family:'Segoe UI',system-ui,sans-serif;background:var(--bg);color:var(--txt);height:100vh;display:flex;flex-direction:column;overflow:hidden}
header{background:var(--bg2);border-bottom:1px solid var(--border);padding:10px 20px;display:flex;align-items:center;gap:10px;flex-shrink:0}
header h1{font-size:17px;font-weight:600}
#status{font-size:12px;background:var(--bg3);padding:2px 10px;border-radius:12px;margin-left:auto;color:var(--txt2)}
#layout{display:flex;flex:1;overflow:hidden}
aside{width:262px;background:var(--bg2);border-right:1px solid var(--border);padding:14px;display:flex;flex-direction:column;gap:10px;overflow-y:auto;flex-shrink:0}
aside h3{font-size:11px;color:var(--txt2);text-transform:uppercase;letter-spacing:.5px;margin-top:4px}
.sg{display:flex;flex-direction:column;gap:4px}
.sg label{font-size:12px;color:var(--txt2);display:flex;justify-content:space-between;align-items:center}
textarea,select{width:100%;background:var(--bg3);border:1px solid var(--border);color:var(--txt);border-radius:6px;padding:6px 8px;font-size:13px;font-family:inherit;outline:none}
textarea:focus,select:focus{border-color:var(--accent)}
textarea{resize:vertical}
input[type=range]{width:100%;cursor:pointer;accent-color:var(--accent)}
.btn{border:none;border-radius:6px;padding:6px 12px;cursor:pointer;font-size:13px;font-weight:500;transition:all .15s;display:inline-flex;align-items:center;gap:4px;white-space:nowrap}
.btn-p{background:var(--accent);color:#0d1117}.btn-p:hover{filter:brightness(1.12)}
.btn-s{background:var(--bg3);color:var(--txt);border:1px solid var(--border)}.btn-s:hover{background:var(--border)}
.btn-d{background:transparent;color:var(--red);border:1px solid var(--red)}.btn-d:hover{background:rgba(248,81,73,.08)}
.btn-c{background:var(--bg3);color:var(--txt2);border:1px solid var(--border);padding:3px 8px;font-size:11px}
.btn-c:hover{color:var(--txt);border-color:var(--accent)}
.btn-c.ok{color:var(--green)!important;border-color:var(--green)!important}
#main{flex:1;display:flex;flex-direction:column;overflow:hidden}
#msgs{flex:1;overflow-y:auto;padding:16px 20px;display:flex;flex-direction:column;gap:14px;scroll-behavior:smooth}
#msgs:empty::after{content:'👋 在下方輸入訊息，開始和 AI 對話';color:var(--txt2);text-align:center;margin:auto;font-size:14px}
.msg{display:flex;flex-direction:column;gap:5px;max-width:88%}
.msg.user{align-self:flex-end}
.msg.assistant{align-self:flex-start}
.mh{display:flex;align-items:center;gap:6px}
.mr{font-size:11px;font-weight:600;color:var(--txt2);text-transform:uppercase;letter-spacing:.5px}
.ma{display:flex;gap:3px;margin-left:auto;opacity:0;transition:opacity .15s}
.msg:hover .ma,.msg:focus-within .ma{opacity:1}
.mb{border-radius:12px 12px 4px 12px;padding:11px 15px;line-height:1.65;background:var(--user-bg)}
.msg.assistant .mb{background:var(--bg2);border:1px solid var(--border);border-radius:4px 12px 12px 12px}
.mb h1{font-size:1.3em;margin:12px 0 5px;border-bottom:1px solid var(--border);padding-bottom:4px}
.mb h2{font-size:1.15em;margin:10px 0 4px}.mb h3{font-size:1.05em;margin:9px 0 3px}
.mb p{margin-bottom:7px}.mb p:last-child{margin-bottom:0}
.mb ul,.mb ol{padding-left:20px;margin-bottom:7px}.mb li{margin-bottom:2px}
.mb blockquote{border-left:3px solid var(--accent);padding-left:11px;color:var(--txt2);margin:7px 0;font-style:italic}
.mb table{border-collapse:collapse;width:100%;margin:7px 0;font-size:13px;display:block;overflow-x:auto}
.mb th,.mb td{border:1px solid var(--border);padding:5px 10px}
.mb th{background:var(--bg3);font-weight:600}
.mb a{color:var(--accent);text-decoration:none}.mb a:hover{text-decoration:underline}
.mb img{max-width:100%;border-radius:8px}.mb hr{border:none;border-top:1px solid var(--border);margin:10px 0}
.cb{margin:8px 0;border:1px solid var(--border);border-radius:8px;overflow:hidden}
.ch{display:flex;align-items:center;justify-content:space-between;background:var(--bg2);padding:5px 11px;border-bottom:1px solid var(--border)}
.cl{font-size:11px;color:var(--txt2);font-family:'Cascadia Code','Fira Code',monospace}
.cb pre{margin:0;padding:11px 13px;overflow-x:auto;font-size:13px;line-height:1.5}
.cb code{font-family:'Cascadia Code','Fira Code',Consolas,monospace!important}
code.ic{background:var(--bg3);padding:1px 5px;border-radius:4px;font-family:'Cascadia Code','Fira Code',Consolas,monospace;font-size:.88em}
.math-wrap{margin:8px 0;padding:10px 14px;background:var(--bg3);border-radius:8px;overflow-x:auto;position:relative;text-align:center}
.math-copy-btn{position:absolute;top:5px;right:5px;opacity:0;transition:opacity .15s}
.math-wrap:hover .math-copy-btn{opacity:1}
details.tk{margin:6px 0;border:1px solid var(--border);border-radius:8px;overflow:hidden}
details.tk>summary{padding:6px 12px;cursor:pointer;font-size:12px;color:var(--yellow);background:var(--bg3);user-select:none;list-style:none}
details.tk>summary::before{content:'▶ ';font-size:10px}
details.tk[open]>summary::before{content:'▼ '}
.tk-body{padding:10px 12px;font-size:12px;color:var(--txt2);white-space:pre-wrap;max-height:300px;overflow-y:auto}
.dots span{display:inline-block;width:7px;height:7px;background:var(--txt2);border-radius:50%;animation:pulse 1.2s infinite;margin:0 2px}
.dots span:nth-child(2){animation-delay:.2s}.dots span:nth-child(3){animation-delay:.4s}
@keyframes pulse{0%,60%,100%{opacity:.25}30%{opacity:1}}
#ia{background:var(--bg2);border-top:1px solid var(--border);padding:12px 18px;flex-shrink:0}
#ir{display:flex;gap:8px;align-items:flex-end}
#prompt{flex:1;background:var(--bg3);border:1px solid var(--border);color:var(--txt);border-radius:8px;padding:9px 12px;font-size:14px;resize:none;min-height:40px;max-height:180px;line-height:1.5;font-family:inherit;outline:none}
#prompt:focus{border-color:var(--accent)}
#ib{display:flex;align-items:center;justify-content:space-between;margin-top:7px}
.hint{font-size:11px;color:var(--txt2)}
#sbar{font-size:11px;color:var(--txt2);padding:2px 0}
.toast{position:fixed;bottom:78px;right:18px;background:var(--green);color:#0d1117;padding:7px 14px;border-radius:8px;font-size:13px;z-index:9999;pointer-events:none}
</style>
</head>
<body>
<header>
  <h1>🧠 宇宙主腦 Chat</h1>
  <span id="status">⚪ 連線中...</span>
</header>
<div id="layout">
  <aside>
    <h3>⚙️ 對話設定</h3>
    <div class="sg">
      <label>系統提示詞</label>
      <textarea id="sys-prompt" rows="4">你是個有幫助、精準且善解人意的 AI 助手。請用繁體中文回應。</textarea>
    </div>
    <div class="sg">
      <label>溫度 <span id="tv">0.7</span></label>
      <input type="range" id="temp" min="0" max="2" step="0.05" value="0.7">
    </div>
    <div class="sg">
      <label>最大輸出 <span id="mtv">2048</span> tok</label>
      <input type="range" id="max-tok" min="256" max="8192" step="256" value="2048">
    </div>
    <div class="sg">
      <label>Think 模式</label>
      <select id="think">
        <option value="">預設 (auto)</option>
        <option value="none">關閉推理 (none)</option>
        <option value="deepseek">deepseek</option>
        <option value="deepseek-legacy">deepseek-legacy</option>
      </select>
    </div>
    <hr style="border-color:var(--border)">
    <button class="btn btn-s" onclick="downloadChat()">📥 下載對話 .md</button>
    <button class="btn btn-d" onclick="clearAll()">🗑️ 清除對話</button>
    <div id="sbar"></div>
  </aside>
  <div id="main">
    <div id="msgs"></div>
    <div id="ia">
      <div id="ir">
        <textarea id="prompt" placeholder="輸入訊息... (Ctrl+Enter 發送)" rows="1"></textarea>
        <button class="btn btn-p" id="send-btn" onclick="sendMsg()">🚀</button>
      </div>
      <div id="ib">
        <span class="hint">Ctrl+Enter 發送 · Enter 換行</span>
        <div style="display:flex;gap:5px">
          <button class="btn btn-s" style="font-size:11px;padding:3px 9px" onclick="cpLastPrompt()">📋 複製提示詞</button>
          <button class="btn btn-s" style="font-size:11px;padding:3px 9px" onclick="cpLastResp()">📄 複製回應</button>
        </div>
      </div>
    </div>
  </div>
</div>
<script src="https://cdnjs.cloudflare.com/ajax/libs/highlight.js/11.9.0/highlight.min.js"></script>
<script src="https://cdn.jsdelivr.net/npm/marked@9/marked.min.js"></script>
<script src="https://cdn.jsdelivr.net/npm/katex@0.16.22/dist/katex.min.js"></script>
<script src="https://cdn.jsdelivr.net/npm/katex@0.16.22/dist/contrib/auto-render.min.js"></script>
<script>
let history=[],streaming=false,t0=0;
const msgsEl=document.getElementById('msgs'),promptEl=document.getElementById('prompt'),
      sendBtn=document.getElementById('send-btn'),statusEl=document.getElementById('status'),
      sbarEl=document.getElementById('sbar');

marked.setOptions({breaks:true,gfm:true});

function postProcess(html){
  const d=document.createElement('div');d.innerHTML=html;
  d.querySelectorAll('pre > code').forEach(code=>{
    const pre=code.parentElement,lang=(code.className.match(/language-(\S+)/)||[])[1]||'',
          id='c'+Math.random().toString(36).slice(2,9);
    pre.id=id;
    if(lang&&hljs.getLanguage(lang))code.innerHTML=hljs.highlight(code.textContent,{language:lang,ignoreIllegals:true}).value;
    else hljs.highlightElement(code);
    const wrap=document.createElement('div');wrap.className='cb';
    const hdr=document.createElement('div');hdr.className='ch';
    hdr.innerHTML=`<span class="cl">${lang||'text'}</span>`+
      `<button class="btn btn-c" onclick="cpCode(this,'${id}')">📋 複製程式碼</button>`;
    pre.parentNode.insertBefore(wrap,pre);wrap.appendChild(hdr);wrap.appendChild(pre);
  });
  d.querySelectorAll('code:not(pre code)').forEach(c=>c.classList.add('ic'));
  return d.innerHTML;
}

function esc(s){return s.replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;')}

function renderAssistant(text){
  let t=text.replace(/<think>([\s\S]*?)<\/think>/g,(_,c)=>
    `<details class="tk"><summary>💭 思考過程（點擊展開）</summary><div class="tk-body">${esc(c)}</div></details>`);
  t=t.replace(/<think>([\s\S]*)$/,(_,c)=>
    `<details class="tk" open><summary>💭 思考中...</summary><div class="tk-body">${esc(c)}</div></details>`);
  return postProcess(marked.parse(t));
}

function applyMath(el){
  try{
    renderMathInElement(el,{
      delimiters:[{left:'$$',right:'$$',display:true},{left:'$',right:'$',display:false},
                  {left:'\\(',right:'\\)',display:false},{left:'\\[',right:'\\]',display:true}],
      ignoredTags:['pre','code','script','style','textarea'],throwOnError:false
    });
    el.querySelectorAll('.katex-display').forEach(k=>{
      if(k.closest('.math-wrap'))return;
      const latex=k.querySelector('annotation[encoding="application/x-tex"]')?.textContent||'',
            enc=encodeURIComponent(latex),wrap=document.createElement('div');
      wrap.className='math-wrap';
      wrap.innerHTML=`<button class="btn btn-c math-copy-btn" onclick="cpTxt(this,'${enc}')">📐 複製 LaTeX</button>`;
      k.parentNode.insertBefore(wrap,k);wrap.appendChild(k);
    });
  }catch(_){}
}

function cpCode(btn,id){clip(btn,document.getElementById(id)?.querySelector('code')?.textContent||'','📋 複製程式碼')}
function cpTxt(btn,enc){clip(btn,decodeURIComponent(enc),'📐 複製 LaTeX')}
function clip(btn,text,origLabel){
  navigator.clipboard.writeText(text).then(()=>{
    const orig=btn.textContent;btn.textContent='✅ 已複製';btn.classList.add('ok');
    setTimeout(()=>{btn.textContent=origLabel||orig;btn.classList.remove('ok')},2200);
  });
}
function cpMsg(idx){const m=history[idx];if(m)navigator.clipboard.writeText(m.content).then(()=>toast('已複製！'))}
function dlMsg(idx){const m=history[idx];if(m)dl(m.content,`llama-${m.role}-${Date.now()}.md`)}
function cpLastPrompt(){
  const u=[...history].reverse().find(m=>m.role==='user');
  u?navigator.clipboard.writeText(u.content).then(()=>toast('提示詞已複製！')):toast('尚無提示詞');
}
function cpLastResp(){
  const a=[...history].reverse().find(m=>m.role==='assistant');
  a?navigator.clipboard.writeText(a.content).then(()=>toast('回應已複製！')):toast('尚無回應');
}
function downloadChat(){
  if(!history.length){toast('沒有對話可下載');return;}
  const body=history.map(m=>`## ${m.role==='user'?'👤 User':'🤖 Assistant'}\n\n${m.content}`).join('\n\n---\n\n');
  dl(`# 🧠 宇宙主腦 Chat 記錄\n\n> 生成時間：${new Date().toLocaleString('zh-TW')}\n\n---\n\n${body}`,
     `chat-${new Date().toISOString().slice(0,10)}.md`);
  toast('✅ 已下載 chat.md');
}
function dl(content,filename){
  const a=document.createElement('a');
  a.href=URL.createObjectURL(new Blob([content],{type:'text/markdown'}));
  a.download=filename;a.click();setTimeout(()=>URL.revokeObjectURL(a.href),3000);
}
function clearAll(){if(!history.length||confirm('確定清除全部對話？')){history=[];msgsEl.innerHTML='';sbarEl.textContent=''}}
function toast(msg,ms=2500){
  const t=document.createElement('div');t.className='toast';t.textContent=msg;
  document.body.appendChild(t);setTimeout(()=>t.remove(),ms);
}
function addBubble(role,content,stream=false){
  const idx=history.length-1,div=document.createElement('div');
  div.className=`msg ${role}`;
  div.innerHTML=`<div class="mh"><span class="mr">${role==='user'?'👤 你':'🤖 AI'}</span>`+
    `<div class="ma"><button class="btn btn-c" onclick="cpMsg(${idx})">📋 複製</button>`+
    `<button class="btn btn-c" onclick="dlMsg(${idx})">📄 下載 .md</button></div></div><div class="mb"></div>`;
  msgsEl.appendChild(div);
  const body=div.querySelector('.mb');
  if(stream)body.innerHTML=`<div class="dots"><span></span><span></span><span></span></div>`;
  else if(role==='assistant'){body.innerHTML=renderAssistant(content);applyMath(body);}
  else body.textContent=content;
  msgsEl.scrollTop=msgsEl.scrollHeight;
  return body;
}
async function sendMsg(){
  const text=promptEl.value.trim();if(!text||streaming)return;
  const sysPrompt=document.getElementById('sys-prompt').value.trim(),
        temperature=parseFloat(document.getElementById('temp').value),
        maxTokens=parseInt(document.getElementById('max-tok').value),
        think=document.getElementById('think').value;
  history.push({role:'user',content:text});
  addBubble('user',text);promptEl.value='';promptEl.style.height='40px';
  const apiMsgs=[];
  if(sysPrompt)apiMsgs.push({role:'system',content:sysPrompt});
  apiMsgs.push(...history);
  history.push({role:'assistant',content:''});
  const body=addBubble('assistant','',true);
  streaming=true;sendBtn.disabled=true;sendBtn.textContent='⏳';t0=Date.now();
  let full='',toks=0;
  try{
    const payload={model:'local',messages:apiMsgs,stream:true,temperature,max_tokens:maxTokens};
    if(think)payload.reasoning_format=think;
    const resp=await fetch('/v1/chat/completions',{method:'POST',
      headers:{'Content-Type':'application/json'},body:JSON.stringify(payload)});
    if(!resp.ok)throw new Error(`HTTP ${resp.status} – ${resp.statusText}`);
    const reader=resp.body.getReader(),decoder=new TextDecoder();let buf='';
    while(true){
      const{done,value}=await reader.read();if(done)break;
      buf+=decoder.decode(value,{stream:true});
      const lines=buf.split('\n');buf=lines.pop();
      for(const line of lines){
        if(!line.startsWith('data: '))continue;
        const raw=line.slice(6).trim();if(raw==='[DONE]')continue;
        try{const tok=JSON.parse(raw).choices?.[0]?.delta?.content||'';
          if(tok){full+=tok;toks++;body.innerHTML=renderAssistant(full);msgsEl.scrollTop=msgsEl.scrollHeight;}}
        catch(_){}
      }
    }
    history[history.length-1].content=full;
    body.innerHTML=renderAssistant(full);applyMath(body);
    const elapsed=((Date.now()-t0)/1000).toFixed(1);
    sbarEl.textContent=`${toks} tokens · ${elapsed}s · ${(toks/elapsed).toFixed(1)} tok/s`;
  }catch(e){
    body.innerHTML=`<span style="color:var(--red)">❌ 錯誤：${esc(e.message)}</span>`;
    history.pop();toast('❌ '+e.message);
  }finally{streaming=false;sendBtn.disabled=false;sendBtn.textContent='🚀';msgsEl.scrollTop=msgsEl.scrollHeight;}
}
promptEl.addEventListener('keydown',e=>{if(e.key==='Enter'&&e.ctrlKey){e.preventDefault();sendMsg();}});
promptEl.addEventListener('input',()=>{promptEl.style.height='40px';promptEl.style.height=Math.min(promptEl.scrollHeight,180)+'px';});
document.getElementById('temp').addEventListener('input',e=>document.getElementById('tv').textContent=e.target.value);
document.getElementById('max-tok').addEventListener('input',e=>document.getElementById('mtv').textContent=e.target.value);
(async function checkConn(){
  try{
    const r=await fetch('/health',{signal:AbortSignal.timeout(3000)});
    if(r.ok){let model='local';
      try{model=(await fetch('/v1/models').then(r=>r.json())).data?.[0]?.id||'local';}catch(_){}
      statusEl.textContent=`🟢 ${model}`;statusEl.style.color='var(--green)';}
  }catch(_){statusEl.textContent='🔴 無法連線（llama-server 未啟動？）';statusEl.style.color='var(--red)';}
  setTimeout(checkConn,30000);
})();
</script>
</body>
</html>
HTMLEOF

ok "Web UI 已建立：$WEB_DIR/index.html"

# ─── 10. 完成摘要 ──────────────────────────────────────────────────
echo -e "${CYAN}"
echo "╔══════════════════════════════════════════════════════════╗"
echo "║                    安裝完成 ✅                          ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"
ok "安裝目錄：$LLAMA_DIR"
ok "模型目錄：$MODEL_DIR"
ok "Web UI：$WEB_DIR/index.html"
[ -f "$VERSION_FILE" ] && ok "版本：$(cat "$VERSION_FILE")"
echo ""
echo "  常用指令："
echo -e "  ${CYAN}# CLI 模式${NC}"
echo -e "  ~/llama.cpp/llama-cli -m ~/models/模型.gguf -c 8192 -ngl 99 --color"
echo -e "  ${CYAN}# Server 模式（使用自訂 Web UI）${NC}"
echo -e "  ~/llama.cpp/llama-server -m ~/models/模型.gguf -c 8192 -ngl 99 --port 8080 --host 0.0.0.0 --path $WEB_DIR"
echo ""
echo -e "  執行 ${CYAN}run-llama.sh${NC} 進行互動式選擇（Server 模式自動載入 Web UI）"

## Changelog
# | 版本 | 日期       | 內容                                                              |
# | v1.1 | 2026-04-22 | 新增自訂 Web UI（公式複製、程式碼複製、提示詞複製、Markdown 下載、Think 折疊、串流聊天）|
# | v1.0 | 2026-04-22 | 初始建立：GPU 偵測、動態 GitHub API 版本獲取、CUDA ai-dock/自編譯/Vulkan/CPU、NCCL 檢查 |
