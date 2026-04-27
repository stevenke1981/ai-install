#!/bin/bash
# ── 載入共用函數庫 ─────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"
# ================================================
# 宇宙主腦 - ComfyUI 管理器
# 版本：v2.0 (2026-04-27)
# 功能：檢查 / 下載 / Workflow / 刪除 / 工具
# 合併：install-ernie-image.sh + install-qwen-image.sh
# ================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HF="https://huggingface.co"
GH_RAW="https://raw.githubusercontent.com"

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

# ─── 路徑偵測 ────────────────────────────────────────────────────
fn_detect_paths() {
    : "${COMFY_DIR:=$HOME/ComfyUI}"
    if [ ! -d "$COMFY_DIR" ]; then
        warn "未找到 $COMFY_DIR"
        read -rp "  ComfyUI 路徑 [Enter = $COMFY_DIR]：" CUSTOM_DIR
        COMFY_DIR="${CUSTOM_DIR:-$COMFY_DIR}"
    fi
    [ -d "$COMFY_DIR" ] || { err "ComfyUI 目錄不存在，請先執行 install-comfyui.sh"; return 1; }

    MODELS_DIR="$COMFY_DIR/models"
    DIFFUSION_DIR="$MODELS_DIR/diffusion_models"
    VAE_DIR="$MODELS_DIR/vae"
    TEXT_ENC_DIR="$MODELS_DIR/text_encoders"
    CLIP_DIR="$MODELS_DIR/clip"
    LORA_DIR="$MODELS_DIR/loras"
    WORKFLOW_DIR="$COMFY_DIR/workflows"
    CUSTOM_NODES_DIR="$COMFY_DIR/custom_nodes"

    mkdir -p "$DIFFUSION_DIR" "$VAE_DIR" "$TEXT_ENC_DIR" "$CLIP_DIR" \
             "$LORA_DIR" "$WORKFLOW_DIR" "$CUSTOM_NODES_DIR"

    VENV_DIR=""
    for _c in "$COMFY_DIR/venv" "$HOME/comfyui-env" "$HOME/.venv-comfyui"; do
        [ -f "$_c/bin/python" ] && VENV_DIR="$_c" && break
    done
    [ -n "$VENV_DIR" ] && ok "ComfyUI：$COMFY_DIR  venv：$VENV_DIR" \
                       || ok "ComfyUI：$COMFY_DIR"
}

# ─── 下載輔助（hf CLI 優先 → wget 備用，均顯示進度條）──────────
# 用法：fn_dl "標籤" "本機目標路徑" "HF_repo" "repo 內路徑"
fn_dl() {
    local label="$1" target="$2" repo="$3" hf_path="$4"
    local fname; fname=$(basename "$hf_path")
    local url="$HF/$repo/resolve/main/$hf_path"

    if [ -f "$target" ] && [ -s "$target" ]; then
        ok "已存在：$label（跳過）"; return 0
    fi

    echo ""; ok "▶ $label"
    info "目標：${target#"$HOME"/\~}"
    mkdir -p "$(dirname "$target")"

    # ── hf CLI（速度+ETA 進度條，快取可斷點續傳）───────────────
    if command -v hf &>/dev/null; then
        local HF_CACHE="$HOME/.cache/manage-comfyui/$(echo "$repo" | tr '/' '_')"
        mkdir -p "$HF_CACHE"
        info "hf CLI 下載（速度+ETA）..."
        if hf download "$repo" "$hf_path" --local-dir "$HF_CACHE" --resume-download; then
            local src; src=$(find "$HF_CACHE" -name "$fname" -type f 2>/dev/null | head -1)
            if [ -n "$src" ]; then
                mv "$src" "$target"
                ok "完成：$label  ($(stat -c%s "$target" | numfmt --to=iec))"; return 0
            fi
        fi
        info "hf CLI 未找到檔案，改用 wget..."
    fi

    # ── wget（斷點續傳 + 進度條）────────────────────────────────
    info "wget 下載（--continue 斷點續傳）..."
    if wget --progress=bar:force:noscroll -c -O "${target}.part" "$url"; then
        mv "${target}.part" "$target"
        ok "完成：$label  ($(stat -c%s "$target" | numfmt --to=iec))"
    else
        warn "下載失敗：$label（.part 檔保留可重試）"; return 1
    fi
}

# Workflow 下載（小檔案，直接 wget）
fn_dl_wf() {
    local label="$1" target="$2" url="$3"
    if [ -f "$target" ] && [ -s "$target" ]; then
        ok "已存在：$label（跳過）"; return 0
    fi
    echo ""; ok "⬇️  $label"
    if wget -q --show-progress -O "${target}.part" "$url"; then
        mv "${target}.part" "$target"
        ok "完成：$(basename "$target")"
    else
        rm -f "${target}.part"; warn "失敗：$label"; return 1
    fi
}

# ─── A. 檢查已下載模型與 Workflow ────────────────────────────────
fn_check_models() {
    hdr "A. 📋 ComfyUI 模型清單（$MODELS_DIR）"

    local -a CATS=("diffusion_models" "vae" "text_encoders" "clip" "loras" "checkpoints" "gguf")
    local grand_total=0 any_found=false

    for cat in "${CATS[@]}"; do
        local dir="$MODELS_DIR/$cat"
        [ -d "$dir" ] || continue
        local -a FILES
        mapfile -t FILES < <(find "$dir" -maxdepth 2 -type f \
            \( -name "*.safetensors" -o -name "*.gguf" -o -name "*.pt" -o -name "*.bin" \) \
            2>/dev/null | sort)
        [ ${#FILES[@]} -eq 0 ] && continue
        any_found=true

        local cat_total=0
        echo ""; echo -e "  ${BOLD}📁 $cat/${NC}"
        for f in "${FILES[@]}"; do
            local fsize; fsize=$(stat -c%s "$f" 2>/dev/null || echo 0)
            cat_total=$(( cat_total + fsize ))
            printf "    %-56s %s\n" "$(basename "$f")" "$(fmt_size "$fsize")"
        done
        echo -e "    ${BOLD}小計：$(fmt_size "$cat_total")${NC}"
        grand_total=$(( grand_total + cat_total ))
    done

    $any_found || warn "尚未下載任何模型"
    echo ""
    echo "  ─────────────────────────────────────────────────────────"
    echo -e "  模型總計：${BOLD}$(fmt_size "$grand_total")${NC}"

    # Workflow
    echo ""; hdr "  📑 Workflow（$WORKFLOW_DIR）"
    local -a WFS
    mapfile -t WFS < <(find "$WORKFLOW_DIR" -maxdepth 1 -name "*.json" -type f 2>/dev/null | sort)
    if [ ${#WFS[@]} -eq 0 ]; then
        warn "尚未安裝任何 Workflow"
    else
        for wf in "${WFS[@]}"; do
            local sz; sz=$(stat -c%s "$wf" 2>/dev/null || echo 0)
            printf "    ✅ %-45s %s\n" "$(basename "$wf")" "$(fmt_size "$sz")"
        done
        echo "  共 ${#WFS[@]} 個 Workflow"
    fi

    echo ""
    local disk_avail; disk_avail=$(df -h "$COMFY_DIR" | awk 'NR==2{print $4}')
    info "磁碟可用空間：$disk_avail"
}

# ─── B. 下載模型 ─────────────────────────────────────────────────
fn_download_models() {
    hdr "B. ⬇️  下載模型"
    echo ""
    echo "  選擇模型系列（可多選，如 E Q）："
    echo "  E) 🎨 ERNIE Image（擴散模型 + GGUF + 文字編碼器 + VAE）"
    echo "  F) 🌊 FLUX.1（schnell / dev + T5/CLIP + VAE）"
    echo "  Q) 🤖 Qwen-Image（GGUF / safetensors + LoRA + VAE）"
    echo "  0) 返回"
    echo ""
    read -rp "  請選擇：" SERIES
    [[ -z "$SERIES" || "${SERIES^^}" == "0" ]] && return 0

    for ch in $SERIES; do
        case "${ch^^}" in
            E) fn_dl_ernie ;;
            F) fn_dl_flux  ;;
            Q) fn_dl_qwen  ;;
            *) warn "未知系列：$ch" ;;
        esac
    done
}

# ── ERNIE Image ─────────────────────────────────────────────────
fn_dl_ernie() {
    hdr "  🎨 ERNIE Image（Comfy-Org/ERNIE-Image）"
    echo ""
    echo "  可下載項目（可多選，空格分隔）："
    echo "  1) Turbo safetensors  ★推薦生成  (~17GB)"
    echo "  2) Base safetensors   標準版      (~17GB)"
    echo "  3) Turbo GGUF Q4_K_M  量化★      (~4.7GB)"
    echo "  4) Turbo GGUF Q5_K_M  高品質      (~5.5GB)"
    echo "  5) Turbo GGUF Q8_0    最高品質    (~8.1GB)"
    echo "  6) Base  GGUF Q4_K_M              (~4.7GB)"
    echo "  7) 文字編碼器 Ministral-3B         (~6.5GB)"
    echo "  8) Prompt Enhancer（可選）         (~?GB)"
    echo "  9) VAE flux2                       (~330MB)"
    echo "  A) 一鍵：Turbo safetensors + 文字編碼器 + VAE（1 + 7 + 9）"
    echo "  G) 一鍵：GGUF Q4_K_M + 文字編碼器 + VAE（3 + 7 + 9）"
    echo ""
    read -rp "  請選擇：" EC
    [[ "${EC^^}" == "A" ]] && EC="1 7 9"
    [[ "${EC^^}" == "G" ]] && EC="3 7 9"

    for c in $EC; do
        case "${c^^}" in
            1) fn_dl "ERNIE Image Turbo safetensors" "$DIFFUSION_DIR/ernie-image-turbo.safetensors" \
                "Comfy-Org/ERNIE-Image" "diffusion_models/ernie-image-turbo.safetensors" ;;
            2) fn_dl "ERNIE Image Base safetensors" "$DIFFUSION_DIR/ernie-image.safetensors" \
                "Comfy-Org/ERNIE-Image" "diffusion_models/ernie-image.safetensors" ;;
            3) fn_dl "ERNIE Image Turbo GGUF Q4_K_M" "$DIFFUSION_DIR/ernie-image-turbo-Q4_K_M.gguf" \
                "unsloth/ERNIE-Image-Turbo-GGUF" "ernie-image-turbo-Q4_K_M.gguf" ;;
            4) fn_dl "ERNIE Image Turbo GGUF Q5_K_M" "$DIFFUSION_DIR/ernie-image-turbo-Q5_K_M.gguf" \
                "unsloth/ERNIE-Image-Turbo-GGUF" "ernie-image-turbo-Q5_K_M.gguf" ;;
            5) fn_dl "ERNIE Image Turbo GGUF Q8_0" "$DIFFUSION_DIR/ernie-image-turbo-Q8_0.gguf" \
                "unsloth/ERNIE-Image-Turbo-GGUF" "ernie-image-turbo-Q8_0.gguf" ;;
            6) fn_dl "ERNIE Image Base GGUF Q4_K_M" "$DIFFUSION_DIR/ernie-image-Q4_K_M.gguf" \
                "unsloth/ERNIE-Image-GGUF" "ernie-image-Q4_K_M.gguf" ;;
            7) fn_dl "Ministral-3B Text Encoder" "$TEXT_ENC_DIR/ministral-3-3b.safetensors" \
                "Comfy-Org/ERNIE-Image" "text_encoders/ministral-3-3b.safetensors" ;;
            8) fn_dl "ERNIE Prompt Enhancer" "$TEXT_ENC_DIR/ernie-image-prompt-enhancer.safetensors" \
                "Comfy-Org/ERNIE-Image" "text_encoders/ernie-image-prompt-enhancer.safetensors" ;;
            9) fn_dl "flux2 VAE" "$VAE_DIR/flux2-vae.safetensors" \
                "Comfy-Org/ERNIE-Image" "vae/flux2-vae.safetensors" ;;
            *) warn "略過：$c" ;;
        esac
    done
}

# ── FLUX.1 ──────────────────────────────────────────────────────
fn_dl_flux() {
    hdr "  🌊 FLUX.1（black-forest-labs）"
    echo ""
    echo "  1) FLUX.1-schnell  Apache 2.0，免授權 (~23GB)"
    echo "  2) FLUX.1-dev      高品質，需HF授權   (~23GB)"
    echo "  3) T5XXL fp8  文字編碼器 ★推薦         (~5GB)"
    echo "  4) T5XXL fp16 文字編碼器 完整精度       (~10GB)"
    echo "  5) CLIP-L     文字編碼器               (~246MB)"
    echo "  6) VAE flux2                           (~330MB)"
    echo "  A) schnell 完整套件（1 + 3 + 5 + 6）"
    echo ""
    read -rp "  請選擇：" FC
    [[ "${FC^^}" == "A" ]] && FC="1 3 5 6"

    for c in $FC; do
        case "${c^^}" in
            1) fn_dl "FLUX.1-schnell" "$DIFFUSION_DIR/flux1-schnell.safetensors" \
                "black-forest-labs/FLUX.1-schnell" "flux1-schnell.safetensors" ;;
            2)
                warn "FLUX.1-dev 需先在 HuggingFace 同意授權"
                read -rp "  已授權並完成 huggingface-cli login？[y/N] " _AUTH
                [[ "${_AUTH,,}" == "y" ]] && fn_dl "FLUX.1-dev" "$DIFFUSION_DIR/flux1-dev.safetensors" \
                    "black-forest-labs/FLUX.1-dev" "flux1-dev.safetensors" ;;
            3) fn_dl "T5XXL fp8 Text Encoder" "$TEXT_ENC_DIR/t5xxl_fp8_e4m3fn.safetensors" \
                "comfyanonymous/flux_text_encoders" "t5xxl_fp8_e4m3fn.safetensors" ;;
            4) fn_dl "T5XXL fp16 Text Encoder" "$TEXT_ENC_DIR/t5xxl_fp16.safetensors" \
                "comfyanonymous/flux_text_encoders" "t5xxl_fp16.safetensors" ;;
            5) fn_dl "CLIP-L" "$CLIP_DIR/clip_l.safetensors" \
                "comfyanonymous/flux_text_encoders" "clip_l.safetensors" ;;
            6) fn_dl "flux2 VAE" "$VAE_DIR/flux2-vae.safetensors" \
                "Comfy-Org/ERNIE-Image" "vae/flux2-vae.safetensors" ;;
            *) warn "略過：$c" ;;
        esac
    done
}

# ── Qwen-Image ──────────────────────────────────────────────────
fn_dl_qwen() {
    hdr "  🤖 Qwen-Image（city96 / Comfy-Org）"
    echo ""
    echo "  GGUF 量化（ComfyUI-GGUF 節點用）："
    echo "  1) Q4_K_M ★推薦 平衡  (~12.2GB)"
    echo "  2) Q5_K_M  高品質      (~13.9GB)"
    echo "  3) Q8_0    最高品質    (~20.3GB)"
    echo "  4) Q2_K    最輕量      (~6.6GB)"
    echo "  safetensors（標準 UNETLoader）："
    echo "  5) fp8mixed ★推薦      (~19.1GB)"
    echo "  6) bf16    完整精度    (~38.1GB)"
    echo "  共用元件："
    echo "  7) 文字編碼器 Qwen2.5-VL fp8 ★  (~8.7GB)"
    echo "  8) VAE qwen_image                (~242MB)"
    echo "  LoRA 加速（4~8 步生成）："
    echo "  9) Lightning LoRA 4-step ★快速預覽"
    echo "  L) Lightning LoRA 8-step  品質輸出"
    echo "  A) GGUF 完整套件（1 + 7 + 8）"
    echo "  B) safetensors 套件（5 + 7 + 8）"
    echo ""
    read -rp "  請選擇：" QC
    [[ "${QC^^}" == "A" ]] && QC="1 7 8"
    [[ "${QC^^}" == "B" ]] && QC="5 7 8"

    for c in $QC; do
        case "${c^^}" in
            1) fn_dl "Qwen-Image Q4_K_M GGUF" "$DIFFUSION_DIR/qwen-image-Q4_K_M.gguf" \
                "city96/Qwen-Image-gguf" "qwen-image-Q4_K_M.gguf" ;;
            2) fn_dl "Qwen-Image Q5_K_M GGUF" "$DIFFUSION_DIR/qwen-image-Q5_K_M.gguf" \
                "city96/Qwen-Image-gguf" "qwen-image-Q5_K_M.gguf" ;;
            3) fn_dl "Qwen-Image Q8_0 GGUF" "$DIFFUSION_DIR/qwen-image-Q8_0.gguf" \
                "city96/Qwen-Image-gguf" "qwen-image-Q8_0.gguf" ;;
            4) fn_dl "Qwen-Image Q2_K GGUF" "$DIFFUSION_DIR/qwen-image-Q2_K.gguf" \
                "city96/Qwen-Image-gguf" "qwen-image-Q2_K.gguf" ;;
            5) fn_dl "Qwen-Image fp8mixed safetensors" "$DIFFUSION_DIR/qwen_image_fp8mixed.safetensors" \
                "Comfy-Org/Qwen-Image_ComfyUI" "split_files/diffusion_models/qwen_image_fp8mixed.safetensors" ;;
            6) fn_dl "Qwen-Image bf16 safetensors" "$DIFFUSION_DIR/qwen_image_bf16.safetensors" \
                "Comfy-Org/Qwen-Image_ComfyUI" "split_files/diffusion_models/qwen_image_bf16.safetensors" ;;
            7) fn_dl "Qwen2.5-VL Text Encoder fp8" "$TEXT_ENC_DIR/qwen_2.5_vl_7b_fp8_scaled.safetensors" \
                "Comfy-Org/Qwen-Image_ComfyUI" "split_files/text_encoders/qwen_2.5_vl_7b_fp8_scaled.safetensors" ;;
            8) fn_dl "Qwen-Image VAE" "$VAE_DIR/qwen_image_vae.safetensors" \
                "Comfy-Org/Qwen-Image_ComfyUI" "split_files/vae/qwen_image_vae.safetensors" ;;
            9) fn_dl "Qwen-Image Lightning LoRA 4-step" \
                "$LORA_DIR/Qwen-Image-Lightning-4steps-V1.0.safetensors" \
                "lightx2v/Qwen-Image-Lightning" "Qwen-Image-Lightning-4steps-V1.0.safetensors" ;;
            L) fn_dl "Qwen-Image Lightning LoRA 8-step" \
                "$LORA_DIR/Qwen-Image-Lightning-8steps-V1.0.safetensors" \
                "lightx2v/Qwen-Image-Lightning" "Qwen-Image-Lightning-8steps-V1.0.safetensors" ;;
            *) warn "略過：$c" ;;
        esac
    done

    # LoRA 使用提示
    if echo "$QC" | grep -qiE '9|L|B'; then
        echo ""
        echo -e "  ${CYAN}💡 Lightning LoRA KSampler 建議設定：${NC}"
        echo "     Steps=4（4-step）或 8（8-step） | CFG=1.0 | Sampler=euler | LoRA 強度=1.0"
        echo "     節點接法：UNETLoaderGGUF → LoraLoaderModelOnly → KSampler"
    fi
}

# ─── C. Workflow 管理 ────────────────────────────────────────────
fn_manage_workflows() {
    hdr "C. 📑 Workflow 管理（$WORKFLOW_DIR）"

    local -a WFS
    mapfile -t WFS < <(find "$WORKFLOW_DIR" -maxdepth 1 -name "*.json" -type f 2>/dev/null | sort)

    if [ ${#WFS[@]} -gt 0 ]; then
        echo "  已安裝："
        for wf in "${WFS[@]}"; do
            local sz; sz=$(stat -c%s "$wf" 2>/dev/null || echo 0)
            printf "    ✅ %-45s %s\n" "$(basename "$wf")" "$(fmt_size "$sz")"
        done
    else
        warn "尚未安裝任何 Workflow"
    fi

    echo ""
    echo "  操作選項："
    echo "  1) 下載 ERNIE Image 官方 Workflow（Comfy-Org）"
    echo "  2) 下載 FLUX.1-dev Workflow"
    echo "  3) 下載 Qwen-Image 官方 Workflow（city96）"
    echo "  4) 部署本機 Workflow（腳本目錄 JSON → ComfyUI workflows/）"
    echo "  5) 刪除 Workflow"
    echo "  0) 返回"
    echo ""
    read -rp "  請選擇：" WC

    case "$WC" in
        1) fn_dl_wf "ERNIE Image 官方 Workflow" "$WORKFLOW_DIR/image_ernie_image.json" \
            "$GH_RAW/Comfy-Org/workflow_templates/main/templates/image_ernie_image.json" ;;
        2) fn_dl_wf "FLUX.1-dev Workflow" "$WORKFLOW_DIR/flux1-dev.json" \
            "https://comfyanonymous.github.io/ComfyUI_examples/flux/flux1-dev.json" ;;
        3) fn_dl_wf "Qwen-Image 官方 Workflow" "$WORKFLOW_DIR/qwen-image_workflow.json" \
            "$HF/city96/Qwen-Image-gguf/resolve/main/media/qwen-image_workflow.json" ;;
        4)
            local -a LOCAL_WFS
            mapfile -t LOCAL_WFS < <(find "$SCRIPT_DIR" -maxdepth 1 -name "*.json" -type f 2>/dev/null | sort)
            if [ ${#LOCAL_WFS[@]} -eq 0 ]; then
                warn "腳本目錄無 JSON：$SCRIPT_DIR"
            else
                echo ""; ok "部署本機 Workflow → $WORKFLOW_DIR"
                for wf in "${LOCAL_WFS[@]}"; do
                    cp "$wf" "$WORKFLOW_DIR/"
                    ok "  已部署：$(basename "$wf")"
                done
            fi ;;
        5) fn_delete_workflows ;;
        0) return ;;
        *) warn "無效選項" ;;
    esac
}

fn_delete_workflows() {
    local -a WFS
    mapfile -t WFS < <(find "$WORKFLOW_DIR" -maxdepth 1 -name "*.json" -type f 2>/dev/null | sort)
    [ ${#WFS[@]} -eq 0 ] && { warn "沒有可刪除的 Workflow"; return; }

    echo ""
    for i in "${!WFS[@]}"; do
        printf "  %3d) %s\n" "$((i+1))" "$(basename "${WFS[$i]}")"
    done
    echo ""
    read -rp "  選擇刪除 [1-${#WFS[@]}]（多選空格分隔，0=取消）：" DEL
    [ -z "$DEL" ] || [ "$DEL" = "0" ] && { warn "取消"; return; }

    for c in $DEL; do
        if [[ "$c" =~ ^[0-9]+$ ]] && (( c >= 1 && c <= ${#WFS[@]} )); then
            rm -f "${WFS[$((c-1))]}" && ok "已刪除：$(basename "${WFS[$((c-1))]}")"
        else
            warn "略過：$c"
        fi
    done
}

# ─── D. 刪除模型 ─────────────────────────────────────────────────
fn_delete_models() {
    hdr "D. 🗑️  刪除模型"

    local -a ALL_FILES
    mapfile -t ALL_FILES < <(find "$MODELS_DIR" -type f \
        \( -name "*.safetensors" -o -name "*.gguf" -o -name "*.pt" -o -name "*.bin" \) \
        2>/dev/null | sort)

    [ ${#ALL_FILES[@]} -eq 0 ] && { warn "沒有可刪除的模型"; return; }

    echo ""
    printf "  ${BOLD}%-5s %-11s %s${NC}\n" "序號" "大小" "路徑"
    echo "  ─────────────────────────────────────────────────────────────"
    local total_bytes=0
    for i in "${!ALL_FILES[@]}"; do
        local fsize; fsize=$(stat -c%s "${ALL_FILES[$i]}" 2>/dev/null || echo 0)
        total_bytes=$(( total_bytes + fsize ))
        printf "  %-5s %-11s %s\n" "$((i+1)))" "$(fmt_size "$fsize")" "${ALL_FILES[$i]#"$MODELS_DIR"/}"
    done
    echo "  ─────────────────────────────────────────────────────────────"
    echo -e "  共 ${#ALL_FILES[@]} 個，佔用 ${BOLD}$(fmt_size "$total_bytes")${NC}"
    echo ""
    read -rp "  選擇刪除 [1-${#ALL_FILES[@]}]（多選空格分隔，0=取消）：" DEL_CHOICES
    [ -z "$DEL_CHOICES" ] || [ "$DEL_CHOICES" = "0" ] && { warn "取消"; return; }

    local -a TO_DELETE=()
    for c in $DEL_CHOICES; do
        if [[ "$c" =~ ^[0-9]+$ ]] && (( c >= 1 && c <= ${#ALL_FILES[@]} )); then
            TO_DELETE+=("${ALL_FILES[$((c-1))]}")
        else
            warn "略過無效：$c"
        fi
    done
    [ ${#TO_DELETE[@]} -eq 0 ] && { warn "未選擇任何檔案"; return; }

    echo ""; echo "  即將刪除："
    local del_bytes=0
    for f in "${TO_DELETE[@]}"; do
        local fsize; fsize=$(stat -c%s "$f" 2>/dev/null || echo 0)
        del_bytes=$(( del_bytes + fsize ))
        echo "    ✗ ${f#"$MODELS_DIR"/}  ($(fmt_size "$fsize"))"
    done
    echo -e "  可釋放：${BOLD}$(fmt_size "$del_bytes")${NC}"
    echo ""
    read -rp "  ⚠️  確認永久刪除？[y/N] " CONFIRM
    if [[ "${CONFIRM,,}" == "y" ]]; then
        for f in "${TO_DELETE[@]}"; do
            rm -f "$f" && ok "已刪除：${f#"$MODELS_DIR"/}"
        done
        echo ""
        local disk_avail; disk_avail=$(df -h "$COMFY_DIR" | awk 'NR==2{print $4}')
        ok "完成。磁碟可用：$disk_avail"
    else
        warn "取消刪除"
    fi
}

# ─── E. 工具 ─────────────────────────────────────────────────────
fn_tools() {
    hdr "E. 🔧 工具"
    echo ""
    echo "  1) 安裝/更新 ComfyUI-GGUF 節點（載入 .gguf 模型必備）"
    echo "  2) 建立/更新 extra_model_paths.yaml（共用 ~/models/）"
    echo "  0) 返回"
    echo ""
    read -rp "  請選擇：" TC
    case "$TC" in
        1) fn_install_gguf_node    ;;
        2) fn_extra_model_paths    ;;
        0) return ;;
        *) warn "無效選項" ;;
    esac
}

fn_install_gguf_node() {
    hdr "  🔌 ComfyUI-GGUF（city96）"
    local GGUF_NODE_DIR="$CUSTOM_NODES_DIR/ComfyUI-GGUF"

    if [ -d "$GGUF_NODE_DIR/.git" ]; then
        ok "已安裝，更新至最新版..."
        git -C "$GGUF_NODE_DIR" pull --quiet
    else
        info "Clone ComfyUI-GGUF..."
        git clone https://github.com/city96/ComfyUI-GGUF.git "$GGUF_NODE_DIR" --depth 1 --quiet
    fi

    if [ -f "$GGUF_NODE_DIR/requirements.txt" ]; then
        if [ -n "$VENV_DIR" ]; then
            ok "安裝節點依賴..."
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

    ok "ComfyUI-GGUF 安裝完成（重啟 ComfyUI 後生效）"
    info "使用 UNETLoaderGGUF 節點載入 .gguf 模型"
}

fn_extra_model_paths() {
    hdr "  🗺️  extra_model_paths.yaml"
    local EXTRA_YAML="$COMFY_DIR/extra_model_paths.yaml"
    local SHARED_DIR="$HOME/models"

    if [ -f "$EXTRA_YAML" ]; then
        warn "已存在：$EXTRA_YAML"
        echo "  1) 覆蓋（保留備份）  2) 跳過"
        read -rp "  [1/2]（Enter=1）：" YA
        if [ "${YA:-1}" = "2" ]; then warn "跳過"; return; fi
        cp "$EXTRA_YAML" "${EXTRA_YAML}.bak"
        ok "備份：${EXTRA_YAML}.bak"
    fi

    mkdir -p "$SHARED_DIR"/{diffusion_models,vae,text_encoders,checkpoints,clip,loras}

    cat > "$EXTRA_YAML" <<YAML
# extra_model_paths.yaml（manage-comfyui.sh v2.0 自動生成）
# 讓 ComfyUI 同時掃描 ComfyUI 預設目錄與 ~/models/ 共用目錄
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

# 共用目錄（與 sd-cpp / llama.cpp 共用）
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

    ok "已寫入 → $EXTRA_YAML"
    info "重啟 ComfyUI 後自動掃描 $SHARED_DIR"
}

# ─── 主程式 ──────────────────────────────────────────────────────
echo -e "${CYAN}"
echo "╔══════════════════════════════════════════════════════════╗"
echo "║    宇宙主腦 - ComfyUI 管理器 v2.0                     ║"
echo "║    ERNIE Image / FLUX.1 / Qwen-Image                   ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"

for cmd in curl wget git bc; do
    command -v "$cmd" &>/dev/null \
        || { echo -e "${RED}❌ 缺少工具：$cmd（sudo apt install -y $cmd）${NC}"; exit 1; }
done

fn_detect_paths || exit 1

while true; do
    echo ""
    echo -e "  ${BOLD}ComfyUI：${COMFY_DIR}${NC}"
    echo ""
    echo "  A) 📋 檢查已下載模型與 Workflow"
    echo "  B) ⬇️  下載模型（ERNIE Image / FLUX.1 / Qwen-Image）"
    echo "  C) 📑 Workflow 管理（下載 / 部署本機 / 刪除）"
    echo "  D) 🗑️  刪除模型"
    echo "  E) 🔧 工具（GGUF 節點 / extra_model_paths）"
    echo "  Q) 離開"
    echo ""
    read -rp "  請選擇 [A/B/C/D/E/Q]：" MENU_CHOICE

    case "${MENU_CHOICE^^}" in
        A) fn_check_models     ;;
        B) fn_download_models  ;;
        C) fn_manage_workflows ;;
        D) fn_delete_models    ;;
        E) fn_tools            ;;
        Q) echo ""; ok "再見！"; break ;;
        *) warn "無效選項：$MENU_CHOICE" ;;
    esac
done

## Changelog
# | 版本 | 日期       | 內容                                                                         |
# | v1.x |            | install-ernie-image.sh / install-qwen-image.sh 分開腳本                     |
# | v2.0 | 2026-04-27 | 整合為 manage-comfyui.sh：主選單、ERNIE/FLUX/Qwen 下載、Workflow 管理、      |
# |      |            | 檢查模型清單、刪除模型、GGUF 節點、extra_model_paths.yaml、hf CLI 進度顯示   |
