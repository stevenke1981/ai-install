#!/bin/bash
# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ================================================
# 宇宙主腦 - 模型管理器
# 版本：v2.0 (2026-04-27)
# 功能：檢查 / 下載（進度顯示）/ 刪除 GGUF 模型
# 用法：./manage-models.sh [HuggingFace-Repo 或 user/repo]
# ================================================

set -eo pipefail

: "${MODEL_DIR:=$HOME/models}"
HF_BASE="https://huggingface.co"

# ── 顏色備用（common.sh 已定義）────────────────────────────────
RED=${RED:-'\033[1;31m'}; GREEN=${GREEN:-'\033[1;32m'}
YELLOW=${YELLOW:-'\033[1;33m'}; CYAN=${CYAN:-'\033[1;36m'}
BOLD=${BOLD:-'\033[1m'}; NC=${NC:-'\033[0m'}

fmt_size() {
    local bytes="$1"
    if   (( bytes >= 1073741824 )); then printf "%.1f GB" "$(echo "scale=1; $bytes/1073741824" | bc)"
    elif (( bytes >= 1048576    )); then printf "%.1f MB" "$(echo "scale=1; $bytes/1048576"    | bc)"
    else printf "%d KB" $(( bytes / 1024 ))
    fi
}

# ─── A. 檢查已下載模型 ───────────────────────────────────────────
fn_check_models() {
    hdr "A. 📋 已下載模型（$MODEL_DIR）"
    mkdir -p "$MODEL_DIR"

    local -a GGUF_FILES
    mapfile -t GGUF_FILES < <(find "$MODEL_DIR" -name "*.gguf" -type f 2>/dev/null | sort)

    if [ ${#GGUF_FILES[@]} -eq 0 ]; then
        warn "尚未下載任何 GGUF 模型"
        info "請使用選項 B 下載模型"
        return 0
    fi

    echo ""
    printf "  ${BOLD}%-5s %-11s %s${NC}\n" "序號" "大小" "路徑"
    echo "  ─────────────────────────────────────────────────────────────"

    local total_bytes=0
    for i in "${!GGUF_FILES[@]}"; do
        local fpath="${GGUF_FILES[$i]}"
        local fsize; fsize=$(stat -c%s "$fpath" 2>/dev/null || echo 0)
        total_bytes=$(( total_bytes + fsize ))
        printf "  %-5s %-11s %s\n" "$((i+1)))" "$(fmt_size "$fsize")" "${fpath#"$MODEL_DIR"/}"
    done

    echo "  ─────────────────────────────────────────────────────────────"
    echo -e "  共 ${BOLD}${#GGUF_FILES[@]}${NC} 個模型，總計 ${BOLD}$(fmt_size "$total_bytes")${NC}"
    echo ""

    local disk_avail
    disk_avail=$(df -h "$MODEL_DIR" | awk 'NR==2{print $4}')
    info "磁碟可用空間：$disk_avail"
}

# ─── B. 下載模型 ─────────────────────────────────────────────────
fn_download_model() {
    local DIRECT_REPO="${1:-}"
    hdr "B. ⬇️  下載模型"
    mkdir -p "$MODEL_DIR"

    # ── 取得 repo ID ──────────────────────────────────────────────
    local RAW_INPUT
    if [ -n "$DIRECT_REPO" ]; then
        RAW_INPUT="$DIRECT_REPO"
    else
        echo "  常用模型範例："
        echo "    unsloth/gemma-4-E4B-it-GGUF"
        echo "    Abiray/gemma-4-E4B-it-OBLITERATED-GGUF"
        echo "    TrevorJS/gemma-4-E4B-it-uncensored-GGUF"
        echo "    unsloth/gemma-4-26B-A4B-it-GGUF"
        echo "    bartowski/google_gemma-4-31B-it-GGUF"
        echo "    unsloth/Qwen3.6-27B-GGUF"
        echo ""
        read -rp "  輸入 HuggingFace Repo（user/repo 或完整網址）：" RAW_INPUT
    fi

    local REPO_ID
    REPO_ID=$(echo "$RAW_INPUT" | sed -E 's|https?://huggingface\.co/||; s|/$||')
    REPO_ID=$(echo "$REPO_ID" | sed 's|/resolve.*||; s|/tree.*||; s|/blob.*||')
    [[ "$REPO_ID" != *"/"* ]] && { err "無效格式，請輸入 user/repo"; return 1; }

    ok "Repo：$REPO_ID"

    # ── 查詢 HuggingFace API ─────────────────────────────────────
    hdr "  🌐 查詢檔案列表..."
    local MODEL_JSON
    MODEL_JSON=$(curl -sf "$HF_BASE/api/models/$REPO_ID?blobs=true" 2>/dev/null) \
        || { err "無法查詢（repo 不存在或需登入）"; return 1; }

    local AUTHOR DOWNLOADS LIKES
    AUTHOR=$(echo   "$MODEL_JSON" | jq -r '.author    // empty' 2>/dev/null || true)
    DOWNLOADS=$(echo "$MODEL_JSON" | jq -r '.downloads // 0'   2>/dev/null || echo 0)
    LIKES=$(echo     "$MODEL_JSON" | jq -r '.likes     // 0'   2>/dev/null || echo 0)
    [ -n "$AUTHOR" ] && ok "作者：$AUTHOR"
    echo "  ❤️  Likes: $LIKES   📥 Downloads: $DOWNLOADS"

    # ── 過濾 GGUF 檔案 ───────────────────────────────────────────
    hdr "  📋 可用 GGUF 檔案"
    read -rp "  只顯示 GGUF 檔案？[Y/n] " GGUF_ONLY
    GGUF_ONLY="${GGUF_ONLY:-y}"

    local FILES_JSON
    if [[ "${GGUF_ONLY,,}" != "n" ]]; then
        FILES_JSON=$(echo "$MODEL_JSON" | jq -r \
            '.siblings[] | select(.rfilename | endswith(".gguf")) | "\(.rfilename)\t\(.size // 0)"' \
            2>/dev/null || true)
    else
        FILES_JSON=$(echo "$MODEL_JSON" | jq -r \
            '.siblings[] | "\(.rfilename)\t\(.size // 0)"' 2>/dev/null || true)
    fi

    # 備用：tree API
    if [ -z "$FILES_JSON" ]; then
        warn "API 未返回檔案，嘗試備用方式..."
        FILES_JSON=$(curl -sf "$HF_BASE/api/models/$REPO_ID/tree/main" 2>/dev/null \
            | jq -r '.[] | select(.type=="file") | select(.path | endswith(".gguf")) | "\(.path)\t\(.size // 0)"' \
            2>/dev/null || true)
    fi

    [ -z "$FILES_JSON" ] && { err "未找到 GGUF 檔案"; return 1; }

    local -a FILE_NAMES FILE_SIZES
    mapfile -t FILE_NAMES < <(echo "$FILES_JSON" | cut -f1)
    mapfile -t FILE_SIZES < <(echo "$FILES_JSON" | cut -f2)

    local LOCAL_DIR="$MODEL_DIR/$(basename "$REPO_ID")"
    echo ""
    local -a MMPROJ_INDICES=()
    for i in "${!FILE_NAMES[@]}"; do
        local size_str="" vision_tag="" exist_tag=""
        (( FILE_SIZES[i] > 0 )) && size_str="($(fmt_size "${FILE_SIZES[$i]}"))"
        [[ "${FILE_NAMES[$i]}" == mmproj-* ]] && { vision_tag=" ${YELLOW}[🖼️ Vision]${NC}"; MMPROJ_INDICES+=("$i"); }
        [ -f "$LOCAL_DIR/${FILE_NAMES[$i]}" ] && exist_tag=" ${GREEN}[已存在]${NC}"
        printf "  %3d) %-55s %s" "$((i+1))" "${FILE_NAMES[$i]}" "$size_str"
        echo -e "$vision_tag$exist_tag"
    done
    echo "     0) 全部下載"

    if [ ${#MMPROJ_INDICES[@]} -gt 0 ]; then
        echo ""
        echo -e "  ${CYAN}💡 mmproj 為 Vision 投影器，搭配主模型可輸入圖片。${NC}"
    fi
    echo ""

    # ── 選擇下載項目 ─────────────────────────────────────────────
    local TOTAL=${#FILE_NAMES[@]}
    read -rp "  請選擇 [0-${TOTAL}]（多選用空格分隔）：" CHOICES

    local -a SELECTED_INDICES=()
    if [ "$CHOICES" = "0" ]; then
        for i in "${!FILE_NAMES[@]}"; do SELECTED_INDICES+=("$i"); done
    else
        for choice in $CHOICES; do
            if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= TOTAL )); then
                SELECTED_INDICES+=("$((choice-1))")
            else
                warn "略過無效選項：$choice"
            fi
        done
    fi

    [ ${#SELECTED_INDICES[@]} -eq 0 ] && { warn "未選擇任何檔案"; return 0; }

    # ── mmproj 自動建議 ──────────────────────────────────────────
    if [ ${#MMPROJ_INDICES[@]} -gt 0 ]; then
        local HAS_MAIN=false HAS_MMPROJ=false
        for idx in "${SELECTED_INDICES[@]}"; do
            [[ "${FILE_NAMES[$idx]}" == mmproj-* ]] && HAS_MMPROJ=true || HAS_MAIN=true
        done
        if $HAS_MAIN && ! $HAS_MMPROJ; then
            echo ""
            warn "偵測到 Vision 投影器，建議一併下載："
            for midx in "${MMPROJ_INDICES[@]}"; do
                echo "    🖼️  $((midx+1))) ${FILE_NAMES[$midx]} ($(fmt_size "${FILE_SIZES[$midx]}"))"
            done
            echo ""
            read -rp "  是否一併下載 mmproj？[Y/n] " ADD_MMPROJ
            if [[ "${ADD_MMPROJ,,}" != "n" ]]; then
                for midx in "${MMPROJ_INDICES[@]}"; do SELECTED_INDICES+=("$midx"); done
                ok "已加入 mmproj 至清單"
            fi
        fi
    fi

    # ── 確認清單 ─────────────────────────────────────────────────
    echo ""; echo "  下載目錄：$LOCAL_DIR"
    local TOTAL_BYTES=0
    for idx in "${SELECTED_INDICES[@]}"; do
        local size_str=""; (( FILE_SIZES[idx] > 0 )) && size_str="($(fmt_size "${FILE_SIZES[$idx]}"))"
        echo "    • ${FILE_NAMES[$idx]} $size_str"
        TOTAL_BYTES=$(( TOTAL_BYTES + FILE_SIZES[idx] ))
    done
    (( TOTAL_BYTES > 0 )) && echo "  總計：$(fmt_size "$TOTAL_BYTES")"
    echo ""
    read -rp "  確認下載？[Y/n] " CONFIRM
    [ "${CONFIRM,,}" = "n" ] && { warn "取消下載"; return 0; }

    # ── 執行下載（hf CLI 優先，顯示速度+ETA；備用 wget 斷點續傳）──
    hdr "  ⬇️  開始下載..."
    mkdir -p "$LOCAL_DIR"

    local -a FAILED=()
    for idx in "${SELECTED_INDICES[@]}"; do
        local FNAME="${FILE_NAMES[$idx]}"
        local FPATH="$LOCAL_DIR/$FNAME"
        local FSIZE="${FILE_SIZES[$idx]}"

        echo ""; ok "▶ $FNAME"

        # 已存在且完整則跳過
        if [ -f "$FPATH" ] && (( FSIZE > 0 )); then
            local existing; existing=$(stat -c%s "$FPATH" 2>/dev/null || echo 0)
            if (( existing >= FSIZE )); then
                ok "已存在完整檔案，跳過"; continue
            else
                warn "不完整 ($(fmt_size "$existing") / $(fmt_size "$FSIZE"))，繼續斷點續傳..."
            fi
        fi

        # ── hf CLI：顯示速度、ETA、進度條 ──────────────────────
        if command -v hf &>/dev/null; then
            info "使用 hf CLI（速度+ETA 進度顯示）"
            if hf download "$REPO_ID" "$FNAME" --local-dir "$LOCAL_DIR" --resume-download; then
                ok "完成：$FNAME  ($(stat -c%s "$FPATH" | numfmt --to=iec))"
            else
                FAILED+=("$FNAME"); warn "下載失敗：$FNAME"
            fi
        # ── wget：進度條 + 斷點續傳 ─────────────────────────────
        else
            local DURL="$HF_BASE/$REPO_ID/resolve/main/$FNAME?download=true"
            info "使用 wget（--continue 斷點續傳）"
            if wget --progress=bar:force:noscroll -c -O "$FPATH" "$DURL"; then
                ok "完成：$FNAME  ($(stat -c%s "$FPATH" | numfmt --to=iec))"
            else
                FAILED+=("$FNAME"); warn "下載失敗：$FNAME"
            fi
        fi
    done

    if [ ${#FAILED[@]} -gt 0 ]; then
        echo ""
        warn "以下檔案下載失敗（可重新執行選擇，支援斷點續傳）："
        for f in "${FAILED[@]}"; do echo "    ✗ $f"; done
    fi
}

# ─── C. 刪除模型 ─────────────────────────────────────────────────
fn_delete_model() {
    hdr "C. 🗑️  刪除模型"

    local -a GGUF_FILES
    mapfile -t GGUF_FILES < <(find "$MODEL_DIR" -name "*.gguf" -type f 2>/dev/null | sort)

    if [ ${#GGUF_FILES[@]} -eq 0 ]; then
        warn "沒有可刪除的模型"; return 0
    fi

    echo ""
    printf "  ${BOLD}%-5s %-11s %s${NC}\n" "序號" "大小" "路徑"
    echo "  ─────────────────────────────────────────────────────────────"
    local total_bytes=0
    for i in "${!GGUF_FILES[@]}"; do
        local fpath="${GGUF_FILES[$i]}"
        local fsize; fsize=$(stat -c%s "$fpath" 2>/dev/null || echo 0)
        total_bytes=$(( total_bytes + fsize ))
        printf "  %-5s %-11s %s\n" "$((i+1)))" "$(fmt_size "$fsize")" "${fpath#"$MODEL_DIR"/}"
    done
    echo "  ─────────────────────────────────────────────────────────────"
    echo -e "  共 ${BOLD}${#GGUF_FILES[@]}${NC} 個模型，佔用 ${BOLD}$(fmt_size "$total_bytes")${NC}"
    echo ""
    read -rp "  選擇刪除 [1-${#GGUF_FILES[@]}]（多選空格分隔，0/Enter=取消）：" DEL_CHOICES

    [ -z "$DEL_CHOICES" ] || [ "$DEL_CHOICES" = "0" ] && { warn "取消"; return 0; }

    local -a TO_DELETE=()
    for choice in $DEL_CHOICES; do
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#GGUF_FILES[@]} )); then
            TO_DELETE+=("${GGUF_FILES[$((choice-1))]}")
        else
            warn "略過無效選項：$choice"
        fi
    done

    [ ${#TO_DELETE[@]} -eq 0 ] && { warn "未選擇任何檔案"; return 0; }

    echo ""; echo "  即將刪除："
    local del_bytes=0
    for f in "${TO_DELETE[@]}"; do
        local fsize; fsize=$(stat -c%s "$f" 2>/dev/null || echo 0)
        del_bytes=$(( del_bytes + fsize ))
        echo "    ✗ ${f#"$MODEL_DIR"/}  ($(fmt_size "$fsize"))"
    done
    echo -e "  可釋放空間：${BOLD}$(fmt_size "$del_bytes")${NC}"
    echo ""
    read -rp "  ⚠️  確認永久刪除？[y/N] " DEL_CONFIRM

    if [[ "${DEL_CONFIRM,,}" = "y" ]]; then
        for f in "${TO_DELETE[@]}"; do
            rm -f "$f" && ok "已刪除：${f#"$MODEL_DIR"/}"
            # 空目錄一併清除
            local dir; dir=$(dirname "$f")
            [[ "$dir" != "$MODEL_DIR" ]] && [ -z "$(ls -A "$dir" 2>/dev/null)" ] \
                && rmdir "$dir" && info "空目錄已清除：${dir#"$MODEL_DIR"/}"
        done
        echo ""
        local disk_avail; disk_avail=$(df -h "$MODEL_DIR" | awk 'NR==2{print $4}')
        ok "完成。磁碟可用空間：$disk_avail"
    else
        warn "取消刪除"
    fi
}

# ─── 主程式 ──────────────────────────────────────────────────────
echo -e "${CYAN}"
echo "╔══════════════════════════════════════════════════════════╗"
echo "║        宇宙主腦 - 模型管理器 v2.0                     ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"

for cmd in curl jq wget bc; do
    command -v "$cmd" &>/dev/null || { echo -e "${RED}❌ 缺少工具：$cmd（sudo apt install -y $cmd）${NC}"; exit 1; }
done

# 若有命令列參數，直接進入下載流程
if [ -n "${1:-}" ]; then
    fn_download_model "$1"
    exit 0
fi

# 主選單
while true; do
    echo ""
    echo -e "  ${BOLD}模型目錄：${MODEL_DIR}${NC}"
    echo ""
    echo "  A) 📋 檢查已下載模型"
    echo "  B) ⬇️  下載模型（HuggingFace）"
    echo "  C) 🗑️  刪除模型"
    echo "  Q) 離開"
    echo ""
    read -rp "  請選擇 [A/B/C/Q]：" MENU_CHOICE

    case "${MENU_CHOICE^^}" in
        A) fn_check_models   ;;
        B) fn_download_model "" ;;
        C) fn_delete_model   ;;
        Q) echo ""; ok "再見！"; break ;;
        *) warn "無效選項：$MENU_CHOICE" ;;
    esac
done

## Changelog
# | 版本 | 日期       | 內容                                                                      |
# | v1.0 | 2026-04-22 | 初始建立：HF API 查詢、GGUF 過濾、大小顯示、斷點續傳、批量下載            |
# | v1.1 | 2026-04-22 | 新增 mmproj [🖼️ Vision] 標示；智能偵測 mmproj 並提示一併下載              |
# | v2.0 | 2026-04-27 | 改版為管理器：主選單、檢查/刪除模型、hf CLI 進度（速度+ETA）、已存在標記 |
