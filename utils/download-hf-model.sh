#!/bin/bash
n# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ================================================
# 宇宙主腦 - HuggingFace 模型下載器
# 版本：v1.0 (2026-04-22)
# 功能：自動列出 GGUF 檔案、互動選擇、斷點續傳
# 用法：./download-hf-model.sh [HuggingFace-Repo-URL 或 user/repo]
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

# 格式化檔案大小
fmt_size() {
    local bytes="$1"
    if   (( bytes >= 1073741824 )); then printf "%.1f GB" "$(echo "scale=1; $bytes/1073741824" | bc)"
    elif (( bytes >= 1048576    )); then printf "%.1f MB" "$(echo "scale=1; $bytes/1048576"    | bc)"
    else printf "%d KB" $(( bytes / 1024 ))
    fi
}

echo -e "${CYAN}"
echo "╔══════════════════════════════════════════════════════════╗"
echo "║        宇宙主腦 HuggingFace 模型下載器 v1.0           ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"

# ─── 1. 必要工具 ──────────────────────────────────────────────────
for cmd in curl jq wget bc; do
    if ! command -v "$cmd" &>/dev/null; then
        err "缺少工具：$cmd（sudo apt install -y $cmd）"
    fi
done

: "${MODEL_DIR:=$HOME/models}"
mkdir -p "$MODEL_DIR"

# ─── 2. 取得 repo ID ──────────────────────────────────────────────
hdr "📦 設定下載來源"

if [ -n "$1" ]; then
    RAW_INPUT="$1"
else
    echo "  常用模型範例："
    echo "    Jiunsong/supergemma4-26b-uncensored-gguf-v2"
    echo "    bartowski/Qwen3-8B-GGUF"
    echo "    TheBloke/Llama-2-7B-GGUF"
    echo ""
    read -rp "  輸入 HuggingFace Repo（user/repo 或完整網址）: " RAW_INPUT
fi

# 支援完整 URL 或 user/repo 格式
REPO_ID=$(echo "$RAW_INPUT" | sed -E \
    's|https?://huggingface\.co/||; s|/$||')
REPO_ID=$(echo "$REPO_ID" | sed 's|/resolve.*||; s|/tree.*||; s|/blob.*||')

if [[ "$REPO_ID" != *"/"* ]]; then
    err "無效格式，請輸入 user/repo（例如：bartowski/Qwen3-8B-GGUF）"
fi

ok "Repo：$REPO_ID"
HF_BASE="https://huggingface.co"
API_URL="$HF_BASE/api/models/$REPO_ID"

# ─── 3. 查詢 HuggingFace API ──────────────────────────────────────
hdr "🌐 查詢 HuggingFace 檔案列表..."
echo "  URL：$HF_BASE/$REPO_ID"

MODEL_JSON=$(curl -sf "$API_URL?blobs=true" 2>/dev/null) \
    || err "無法查詢 HuggingFace API（repo 可能不存在或需登入）"

# 取得 model card 資訊
MODEL_DESC=$(echo "$MODEL_JSON" | jq -r '.cardData.language // empty | join(", ")' 2>/dev/null || echo "")
AUTHOR=$(echo "$MODEL_JSON" | jq -r '.author // empty' 2>/dev/null || echo "")
DOWNLOADS=$(echo "$MODEL_JSON" | jq -r '.downloads // 0' 2>/dev/null || echo "0")
LIKES=$(echo "$MODEL_JSON" | jq -r '.likes // 0' 2>/dev/null || echo "0")

[ -n "$AUTHOR" ]    && ok "作者：$AUTHOR"
[ -n "$MODEL_DESC" ] && ok "語言：$MODEL_DESC"
echo "  ❤️  Likes: $LIKES   📥 Downloads: $DOWNLOADS"

# ─── 4. 過濾 GGUF 檔案 ────────────────────────────────────────────
hdr "📋 可用 GGUF 檔案"

# 選擇是否只顯示 GGUF
read -rp "  只顯示 GGUF 檔案？[Y/n] " GGUF_ONLY
GGUF_ONLY="${GGUF_ONLY:-y}"

if [[ "${GGUF_ONLY,,}" != "n" ]]; then
    FILES_JSON=$(echo "$MODEL_JSON" | jq -r \
        '.siblings[] | select(.rfilename | endswith(".gguf")) | "\(.rfilename)\t\(.size // 0)"' \
        2>/dev/null || echo "")
else
    FILES_JSON=$(echo "$MODEL_JSON" | jq -r \
        '.siblings[] | "\(.rfilename)\t\(.size // 0)"' 2>/dev/null || echo "")
fi

if [ -z "$FILES_JSON" ]; then
    # 備用：嘗試樹形 API
    warn "API 未返回檔案，嘗試備用方式..."
    FILES_JSON=$(curl -sf "$HF_BASE/api/models/$REPO_ID/tree/main" 2>/dev/null \
        | jq -r '.[] | select(.type == "file") | select(.path | endswith(".gguf")) | "\(.path)\t\(.size // 0)"' \
        2>/dev/null || echo "")
fi

if [ -z "$FILES_JSON" ]; then
    err "未找到 GGUF 檔案（此 repo 可能使用其他格式）"
fi

# 建立陣列
mapfile -t FILE_NAMES < <(echo "$FILES_JSON" | cut -f1)
mapfile -t FILE_SIZES < <(echo "$FILES_JSON" | cut -f2)

echo ""
MMPROJ_INDICES=()
for i in "${!FILE_NAMES[@]}"; do
    SIZE_STR=""
    if (( FILE_SIZES[$i] > 0 )); then
        SIZE_STR="($(fmt_size "${FILE_SIZES[$i]}"))"
    fi
    # 標示 mmproj / Vision 投影器
    VISION_TAG=""
    if [[ "${FILE_NAMES[$i]}" == mmproj-* ]]; then
        VISION_TAG=" ${YELLOW}[🖼️  Vision投影器]${NC}"
        MMPROJ_INDICES+=($i)
    fi
    printf "  %3d) %-58s %s" $((i+1)) "${FILE_NAMES[$i]}" "$SIZE_STR"
    echo -e "$VISION_TAG"
done
echo "     0) 全部下載"
# 提示 mmproj 用途
if [ ${#MMPROJ_INDICES[@]} -gt 0 ]; then
    echo ""
    echo -e "  ${CYAN}💡 mmproj 為 Vision 投影器，搭配主模型可輸入圖片。"
    echo -e "     建議同時選擇主模型 + mmproj 檔案。${NC}"
fi
echo ""

# ─── 5. 選擇下載檔案 ──────────────────────────────────────────────
TOTAL=${#FILE_NAMES[@]}
read -rp "  請選擇 [0-${TOTAL}]（可輸入多個，用空格分隔）: " CHOICES

SELECTED_INDICES=()
if [ "$CHOICES" = "0" ]; then
    for i in "${!FILE_NAMES[@]}"; do
        SELECTED_INDICES+=($i)
    done
else
    for choice in $CHOICES; do
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= TOTAL )); then
            SELECTED_INDICES+=($((choice-1)))
        else
            warn "略過無效選項：$choice"
        fi
    done
fi

if [ ${#SELECTED_INDICES[@]} -eq 0 ]; then
    err "未選擇任何檔案"
fi

# ─── 智能 mmproj 配對建議 ────────────────────────────────────────
if [ ${#MMPROJ_INDICES[@]} -gt 0 ]; then
    HAS_MAIN=false
    HAS_MMPROJ=false
    for idx in "${SELECTED_INDICES[@]}"; do
        [[ "${FILE_NAMES[$idx]}" == mmproj-* ]] && HAS_MMPROJ=true || HAS_MAIN=true
    done
    # 有選主模型但沒選 mmproj → 建議加入
    if $HAS_MAIN && ! $HAS_MMPROJ; then
        echo ""
        warn "偵測到此 repo 有 Vision 投影器（mmproj），但你未選擇："
        for midx in "${MMPROJ_INDICES[@]}"; do
            SIZE_STR="($(fmt_size "${FILE_SIZES[$midx]}"))"
            echo "    🖼️  $((midx+1))) ${FILE_NAMES[$midx]} $SIZE_STR"
        done
        echo ""
        read -rp "  是否一併下載 mmproj 以啟用視覺模式？[Y/n] " ADD_MMPROJ
        if [[ "${ADD_MMPROJ,,}" != "n" ]]; then
            for midx in "${MMPROJ_INDICES[@]}"; do
                SELECTED_INDICES+=($midx)
            done
            ok "已加入 mmproj 至下載清單"
        fi
    fi
fi

# ─── 6. 確認下載 ──────────────────────────────────────────────────
echo ""
echo "  確認下載以下檔案到 $MODEL_DIR："
TOTAL_BYTES=0
for idx in "${SELECTED_INDICES[@]}"; do
    SIZE_STR=""
    (( FILE_SIZES[$idx] > 0 )) && SIZE_STR="($(fmt_size "${FILE_SIZES[$idx]}"))"
    echo "    • ${FILE_NAMES[$idx]} $SIZE_STR"
    TOTAL_BYTES=$(( TOTAL_BYTES + FILE_SIZES[$idx] ))
done
if (( TOTAL_BYTES > 0 )); then
    echo "  總計：$(fmt_size $TOTAL_BYTES)"
fi
echo ""
read -rp "  確認下載？[Y/n] " CONFIRM
[ "${CONFIRM,,}" = "n" ] && { warn "取消下載"; exit 0; }

# ─── 7. 下載 ──────────────────────────────────────────────────────
hdr "⬇️  開始下載..."

FAILED=()
for idx in "${SELECTED_INDICES[@]}"; do
    FNAME="${FILE_NAMES[$idx]}"
    FPATH="$MODEL_DIR/$FNAME"
    DURL="$HF_BASE/$REPO_ID/resolve/main/$FNAME?download=true"

    echo ""
    ok "下載：$FNAME"
    echo "  目標：$FPATH"

    # 斷點續傳
    if [ -f "$FPATH" ]; then
        EXISTING=$(stat -c%s "$FPATH" 2>/dev/null || echo 0)
        if (( FILE_SIZES[$idx] > 0 && EXISTING >= FILE_SIZES[$idx] )); then
            ok "已存在完整檔案，跳過"
            continue
        elif (( EXISTING > 0 )); then
            warn "偵測到不完整下載（${EXISTING}B），繼續斷點續傳..."
        fi
    fi

    if wget --progress=bar:force:noscroll -c -O "$FPATH" "$DURL"; then
        ok "完成：$FNAME ($(stat -c%s "$FPATH" | numfmt --to=iec))"
    else
        FAILED+=("$FNAME")
        warn "下載失敗：$FNAME"
    fi
done

# ─── 8. 完成摘要 ──────────────────────────────────────────────────
echo -e "${CYAN}"
echo "╔══════════════════════════════════════════════════════════╗"
echo "║                    下載完成 ✅                          ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"
echo "  儲存目錄：$MODEL_DIR"
echo ""
echo "  已下載的模型："
ls -lh "$MODEL_DIR"/*.gguf 2>/dev/null | awk '{printf "  • %-50s %s\n", $9, $5}' || true

if [ ${#FAILED[@]} -gt 0 ]; then
    echo ""
    warn "以下檔案下載失敗："
    for f in "${FAILED[@]}"; do
        echo "    ✗ $f"
    done
    echo "  可重新執行腳本並選擇失敗的檔案（支援斷點續傳）"
fi

echo ""
echo -e "  執行 ${CYAN}run-llama.sh${NC} 即可選擇模型開始使用"

## Changelog
# | 版本 | 日期       | 內容                                                              |
# | v1.0 | 2026-04-22 | 初始建立：HF API 查詢、GGUF 過濾、大小顯示、斷點續傳、批量下載 |
# | v1.1 | 2026-04-22 | 新增 mmproj [🖼️ Vision] 標示；智能偵測 mmproj 並提示一併下載  |
