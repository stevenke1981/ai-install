#!/bin/bash
n# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ================================================
# 宇宙主腦 - AI 工具最新版本查詢腳本
# 版本：v1.0 (2026-04-22)
# 功能：查詢 GitHub 最新 Release、比對本地版本、提供下載連結
#       支援 GitHub 搜尋 + X.com/Google 搜尋 URL 生成
# ================================================

set -e

RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
CYAN='\033[1;36m'
BLUE='\033[1;34m'
NC='\033[0m'

ok()   { echo -e "  ${GREEN}✅ $*${NC}"; }
warn() { echo -e "  ${YELLOW}⚠️  $*${NC}"; }
err()  { echo -e "${RED}❌ $*${NC}"; exit 1; }
hdr()  { echo -e "\n${CYAN}$*${NC}"; }
new()  { echo -e "  ${RED}🆕 $*${NC}"; }
info() { echo -e "  ${BLUE}ℹ️  $*${NC}"; }

echo -e "${CYAN}"
echo "╔══════════════════════════════════════════════════════════╗"
echo "║       宇宙主腦 AI 工具最新版本查詢器 v1.0             ║"
echo "║   GitHub / HuggingFace / X.com 在線資訊整合           ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"

# ─── 1. 必要工具 ──────────────────────────────────────────────────
for cmd in curl jq; do
    command -v "$cmd" &>/dev/null || err "缺少工具：$cmd（sudo apt install -y $cmd）"
done

LLAMA_DIR="$HOME/llama.cpp"
: "${SD_DIR:=$HOME/sd-cpp}"
: "${COMFY_DIR:=$HOME/ComfyUI}"

# ─── 2. 定義監控的 GitHub Repos ───────────────────────────────────
declare -A REPOS
REPOS["llama.cpp (官方)"]="ggerganov/llama.cpp"
REPOS["llama.cpp-cuda (ai-dock)"]="ai-dock/llama.cpp-cuda"
REPOS["stable-diffusion.cpp"]="leejet/stable-diffusion.cpp"
REPOS["ComfyUI"]="comfyanonymous/ComfyUI"
REPOS["Ollama"]="ollama/ollama"
REPOS["LM Studio"]="lmstudio-ai/lmstudio-bug-tracker"
REPOS["koboldcpp"]="LostRuins/koboldcpp"
REPOS["text-generation-webui"]="oobabooga/text-generation-webui"
REPOS["AUTOMATIC1111"]="AUTOMATIC1111/stable-diffusion-webui"
REPOS["ComfyUI-GGUF"]="city96/ComfyUI-GGUF"

# ─── 3. 取得本地安裝版本 ──────────────────────────────────────────
get_local_version() {
    local dir="$1"
    local file="$2"
    if [ -f "$dir/$file" ]; then
        cat "$dir/$file" 2>/dev/null || echo "已安裝（版本未知）"
    else
        echo "未安裝"
    fi
}

LLAMA_LOCAL=$(get_local_version "$LLAMA_DIR" ".installed_version")
SD_LOCAL=$(get_local_version "$SD_DIR" ".installed_version")
COMFY_LOCAL=$([ -d "$COMFY_DIR/.git" ] && git -C "$COMFY_DIR" rev-parse --short HEAD 2>/dev/null || echo "未安裝")

# ─── 4. 主選單 ────────────────────────────────────────────────────
hdr "📋 功能選單"
echo "   1) 查詢所有監控工具的最新版本"
echo "   2) 查詢指定 GitHub Repo 的最新 Release"
echo "   3) 搜尋 GitHub（關鍵字搜尋 AI 工具/模型）"
echo "   4) 生成 X.com 搜尋連結（AI 工具最新討論）"
echo "   5) 生成 HuggingFace 模型搜尋連結"
echo "   6) 查詢 HuggingFace 模型資訊"
echo "   7) 查詢並下載指定 Repo 的最新 Release"
echo ""
read -rp "請選擇 [1-7]: " MAIN_CHOICE

case "$MAIN_CHOICE" in
    1)
        # ─── 4a. 批量查詢所有監控 Repos ───────────────────────────
        hdr "🌐 查詢所有監控工具最新版本..."
        echo ""
        printf "  %-35s %-20s %s\n" "工具" "最新版本" "狀態"
        echo "  $(printf '─%.0s' {1..75})"

        for tool_name in "${!REPOS[@]}"; do
            repo="${REPOS[$tool_name]}"
            RELEASE_JSON=$(curl -sf \
                "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null || echo "{}")
            LATEST_TAG=$(echo "$RELEASE_JSON" | jq -r '.tag_name // "查詢失敗"' 2>/dev/null || echo "查詢失敗")
            PUB_DATE=$(echo "$RELEASE_JSON" | jq -r '.published_at // ""' 2>/dev/null | cut -c1-10)

            if [ "$LATEST_TAG" = "查詢失敗" ] || [ "$LATEST_TAG" = "null" ]; then
                STATUS="${YELLOW}⚠ 查詢失敗${NC}"
                LATEST_TAG="—"
            else
                STATUS="${GREEN}✓ OK${NC}"
            fi
            printf "  %-35s %-20s " "$tool_name" "$LATEST_TAG ($PUB_DATE)"
            echo -e "$STATUS"
        done

        echo ""
        echo "  本地安裝狀態："
        echo "    llama.cpp：$LLAMA_LOCAL"
        echo "    sd-cpp：   $SD_LOCAL"
        echo "    ComfyUI：  $COMFY_LOCAL"
        ;;

    2)
        # ─── 4b. 查詢指定 Repo ────────────────────────────────────
        hdr "🔍 查詢 GitHub Repo 最新 Release"
        read -rp "  輸入 owner/repo（例如：ggerganov/llama.cpp）: " CUSTOM_REPO
        [ -z "$CUSTOM_REPO" ] && err "未輸入 Repo"

        echo "  查詢 $CUSTOM_REPO ..."
        RELEASE_JSON=$(curl -sf \
            "https://api.github.com/repos/$CUSTOM_REPO/releases/latest" 2>/dev/null) \
            || err "查詢失敗，請確認 repo 名稱正確"

        LATEST_TAG=$(echo "$RELEASE_JSON" | jq -r '.tag_name')
        RELEASE_NAME=$(echo "$RELEASE_JSON" | jq -r '.name // empty')
        PUB_DATE=$(echo "$RELEASE_JSON" | jq -r '.published_at' | cut -c1-10)
        RELEASE_URL=$(echo "$RELEASE_JSON" | jq -r '.html_url')
        IS_PRE=$(echo "$RELEASE_JSON" | jq -r '.prerelease')
        BODY=$(echo "$RELEASE_JSON" | jq -r '.body // ""' | head -10)

        ok "版本：$LATEST_TAG"
        [ -n "$RELEASE_NAME" ] && info "名稱：$RELEASE_NAME"
        info "發布日期：$PUB_DATE"
        [ "$IS_PRE" = "true" ] && warn "⚠️ 此為 Pre-release 版本"
        info "Release 頁面：$RELEASE_URL"

        # 列出下載資源
        echo ""
        echo "  可下載的 Assets："
        echo "$RELEASE_JSON" | jq -r '.assets[] | "    • \(.name) (\(.size // 0 | . / 1048576 | floor)MB) - \(.browser_download_url)"' \
            2>/dev/null | head -20 || true

        if [ -n "$BODY" ]; then
            echo ""
            echo "  更新內容（前10行）："
            echo "$BODY" | sed 's/^/    /'
        fi
        ;;

    3)
        # ─── 4c. GitHub 搜尋 ──────────────────────────────────────
        hdr "🔎 GitHub 關鍵字搜尋"
        read -rp "  輸入搜尋關鍵字（例如：llama.cpp GGUF）: " SEARCH_QUERY
        [ -z "$SEARCH_QUERY" ] && err "未輸入搜尋詞"

        ENCODED=$(python3 -c "import urllib.parse; print(urllib.parse.quote('$SEARCH_QUERY'))" 2>/dev/null \
            || echo "$SEARCH_QUERY" | tr ' ' '+')

        echo ""
        echo "  搜尋 GitHub Repos..."
        SEARCH_JSON=$(curl -sf \
            "https://api.github.com/search/repositories?q=${ENCODED}&sort=stars&order=desc&per_page=10" \
            2>/dev/null) || err "搜尋失敗"

        TOTAL=$(echo "$SEARCH_JSON" | jq -r '.total_count')
        info "共找到 $TOTAL 個 Repos（顯示前10名）"
        echo ""
        echo "$SEARCH_JSON" | jq -r \
            '.items[] | "  ⭐ \(.stargazers_count) | \(.full_name)\n    \(.description // "無描述")\n    🔗 \(.html_url)\n"' \
            2>/dev/null || warn "解析結果失敗"

        # 也提供瀏覽器搜尋連結
        echo ""
        info "在瀏覽器中搜尋："
        echo "    https://github.com/search?q=${ENCODED}&type=repositories&sort=stars"
        ;;

    4)
        # ─── 4d. X.com 搜尋連結 ───────────────────────────────────
        hdr "🐦 生成 X.com (Twitter) 搜尋連結"
        echo "  預設搜尋主題："
        echo "    1) llama.cpp 最新消息"
        echo "    2) ComfyUI 最新更新"
        echo "    3) GGUF 模型推薦"
        echo "    4) AI 圖像生成"
        echo "    5) 自訂搜尋"
        echo ""
        read -rp "  請選擇 [1-5]: " X_CHOICE

        case "$X_CHOICE" in
            1) SEARCH_TERM="llama.cpp release" ;;
            2) SEARCH_TERM="ComfyUI update" ;;
            3) SEARCH_TERM="GGUF model" ;;
            4) SEARCH_TERM="AI image generation stable diffusion" ;;
            5) read -rp "  輸入搜尋詞: " SEARCH_TERM ;;
            *) SEARCH_TERM="llama.cpp" ;;
        esac

        ENCODED=$(python3 -c "import urllib.parse; print(urllib.parse.quote('$SEARCH_TERM'))" 2>/dev/null \
            || echo "$SEARCH_TERM" | tr ' ' '%20')

        echo ""
        ok "搜尋：$SEARCH_TERM"
        echo ""
        echo -e "  ${CYAN}X.com 搜尋連結：${NC}"
        echo "  https://x.com/search?q=${ENCODED}&src=typed_query&f=live"
        echo ""
        echo -e "  ${CYAN}Google 搜尋連結：${NC}"
        GOOGLE_ENCODED=$(echo "$SEARCH_TERM site:x.com OR site:reddit.com" | tr ' ' '+')
        echo "  https://www.google.com/search?q=${GOOGLE_ENCODED}"
        echo ""
        echo -e "  ${CYAN}Reddit 搜尋連結：${NC}"
        echo "  https://www.reddit.com/search/?q=${ENCODED}&sort=new"

        # 嘗試自動開啟瀏覽器
        if command -v xdg-open &>/dev/null; then
            read -rp "  在瀏覽器開啟 X.com 搜尋？[y/N] " OPEN_BR
            [ "${OPEN_BR,,}" = "y" ] && xdg-open "https://x.com/search?q=${ENCODED}&src=typed_query&f=live" &
        fi
        ;;

    5)
        # ─── 4e. HuggingFace 模型搜尋連結 ────────────────────────
        hdr "🤗 HuggingFace 模型搜尋"
        echo "  搜尋方向："
        echo "    1) 搜尋 GGUF 模型"
        echo "    2) 搜尋特定架構（例如 Qwen/Llama/Gemma）"
        echo "    3) 搜尋趨勢模型"
        echo "    4) 自訂搜尋"
        echo ""
        read -rp "  請選擇 [1-4]: " HF_CHOICE

        case "$HF_CHOICE" in
            1) SEARCH_TERM="GGUF"; FILTER="library:gguf" ;;
            2)
                read -rp "  輸入架構名稱（Qwen/Llama/Gemma 等）: " ARCH_NAME
                SEARCH_TERM="$ARCH_NAME GGUF"
                FILTER="library:gguf"
                ;;
            3) SEARCH_TERM=""; FILTER="sort=trending" ;;
            4)
                read -rp "  輸入搜尋詞: " SEARCH_TERM
                FILTER=""
                ;;
        esac

        ENCODED=$(python3 -c "import urllib.parse; print(urllib.parse.quote('$SEARCH_TERM'))" 2>/dev/null \
            || echo "$SEARCH_TERM" | tr ' ' '+')

        echo ""
        ok "HuggingFace 搜尋連結："
        echo "  https://huggingface.co/models?search=${ENCODED}&${FILTER}"
        echo ""

        # 使用 HuggingFace API 搜尋
        if [ -n "$SEARCH_TERM" ]; then
            echo "  API 搜尋結果（前5個）："
            SEARCH_RESULT=$(curl -sf \
                "https://huggingface.co/api/models?search=${ENCODED}&limit=5&sort=downloads&direction=-1" \
                2>/dev/null) || true
            if [ -n "$SEARCH_RESULT" ]; then
                echo "$SEARCH_RESULT" | jq -r \
                    '.[] | "  📦 \(.id)\n    下載：\(.downloads // 0)  ❤️ \(.likes // 0)\n    https://huggingface.co/\(.id)\n"' \
                    2>/dev/null || warn "解析結果失敗"
            fi
        fi
        ;;

    6)
        # ─── 4f. 查詢 HuggingFace 模型資訊 ──────────────────────
        hdr "📊 查詢 HuggingFace 模型詳細資訊"
        read -rp "  輸入 user/repo（例如：bartowski/Qwen3-8B-GGUF）: " HF_REPO
        [ -z "$HF_REPO" ] && err "未輸入 Repo"

        HF_REPO=$(echo "$HF_REPO" | sed -E 's|https?://huggingface\.co/||; s|/$||')
        echo "  查詢 $HF_REPO ..."

        MODEL_JSON=$(curl -sf "https://huggingface.co/api/models/$HF_REPO" 2>/dev/null) \
            || err "查詢失敗，請確認 repo 存在"

        AUTHOR=$(echo "$MODEL_JSON" | jq -r '.author // "未知"')
        DOWNLOADS=$(echo "$MODEL_JSON" | jq -r '.downloads // 0')
        LIKES=$(echo "$MODEL_JSON" | jq -r '.likes // 0')
        LAST_MOD=$(echo "$MODEL_JSON" | jq -r '.lastModified // ""' | cut -c1-10)
        TAGS=$(echo "$MODEL_JSON" | jq -r '.tags // [] | join(", ")' 2>/dev/null | cut -c1-80)
        PIPELINE=$(echo "$MODEL_JSON" | jq -r '.pipeline_tag // "未知"')

        ok "Repo：$HF_REPO"
        info "作者：$AUTHOR"
        info "任務類型：$PIPELINE"
        info "最後更新：$LAST_MOD"
        info "下載次數：$DOWNLOADS"
        info "❤️ Likes：$LIKES"
        [ -n "$TAGS" ] && info "標籤：$TAGS"

        echo ""
        echo "  GGUF 檔案列表："
        FILES=$(echo "$MODEL_JSON" | jq -r \
            '.siblings[] | select(.rfilename | endswith(".gguf")) | "  • \(.rfilename)"' \
            2>/dev/null | head -20 || echo "  （無 GGUF 檔案）")
        echo "$FILES"

        echo ""
        info "🔗 https://huggingface.co/$HF_REPO"
        ;;

    7)
        # ─── 4g. 查詢並下載最新 Release ──────────────────────────
        hdr "⬇️  查詢並下載 GitHub 最新 Release"
        read -rp "  輸入 owner/repo: " DL_REPO
        [ -z "$DL_REPO" ] && err "未輸入 Repo"

        RELEASE_JSON=$(curl -sf \
            "https://api.github.com/repos/$DL_REPO/releases/latest" 2>/dev/null) \
            || err "查詢失敗"

        LATEST_TAG=$(echo "$RELEASE_JSON" | jq -r '.tag_name')
        ok "最新版本：$LATEST_TAG"

        echo ""
        echo "  可下載的 Assets："
        mapfile -t ASSET_NAMES < <(echo "$RELEASE_JSON" | jq -r '.assets[].name' 2>/dev/null)
        mapfile -t ASSET_URLS  < <(echo "$RELEASE_JSON" | jq -r '.assets[].browser_download_url' 2>/dev/null)
        mapfile -t ASSET_SIZES < <(echo "$RELEASE_JSON" | jq -r '.assets[].size' 2>/dev/null)

        for i in "${!ASSET_NAMES[@]}"; do
            SIZE_MB=$(( ${ASSET_SIZES[$i]:-0} / 1048576 ))
            printf "  %3d) %-50s %dMB\n" $((i+1)) "${ASSET_NAMES[$i]}" "$SIZE_MB"
        done

        echo ""
        read -rp "  選擇要下載的 Asset [1-${#ASSET_NAMES[@]}]: " DL_CHOICE
        if ! [[ "$DL_CHOICE" =~ ^[0-9]+$ ]] || (( DL_CHOICE < 1 || DL_CHOICE > ${#ASSET_NAMES[@]} )); then
            err "無效選項"
        fi

        DL_URL="${ASSET_URLS[$((DL_CHOICE-1))]}"
        DL_NAME="${ASSET_NAMES[$((DL_CHOICE-1))]}"

        read -rp "  儲存到（Enter = $HOME/Downloads）: " DL_DIR
        DL_DIR="${DL_DIR:-$HOME/Downloads}"
        mkdir -p "$DL_DIR"

        ok "下載：$DL_NAME"
        wget --progress=bar:force:noscroll -c -O "$DL_DIR/$DL_NAME" "$DL_URL"
        ok "已儲存：$DL_DIR/$DL_NAME"
        ;;

    *)
        err "無效選項"
        ;;
esac

echo ""
echo -e "${GREEN}查詢完成。${NC}"

## Changelog
# | 版本 | 日期       | 內容                                                                     |
# | v1.0 | 2026-04-22 | 初始建立：GitHub 多 Repo 批量查詢、Release 下載、GitHub 搜尋、X.com/HuggingFace 連結生成 |
