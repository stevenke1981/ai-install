# 宇宙主腦 AI 安裝工具集

自動化 AI 工具部署腳本，支援 llama.cpp / stable-diffusion.cpp / ComfyUI。

## 目錄結構

```
ai-install/
├── lib/
│   └── common.sh           # 共用函數庫（顏色、日誌、路徑變數）
├── llama-cpp/
│   ├── install-llama-cpp.sh    # 安裝 llama.cpp（CUDA/ROCm/CPU）
│   ├── run-llama.sh            # 快速執行推理
│   ├── start-llama.cpp.sh      # 完整一站式部署工具（v1.6）
│   ├── start-qwen36.sh         # Qwen3.6 模型部署（27B/35B-A3B）
│   ├── start-tq.sh             # TurboQuant KV Cache 壓縮部署
│   └── llama-chat.html         # 本地 Web Chat UI
├── sd-cpp/
│   └── install-sd-ernie.sh     # stable-diffusion.cpp + ERNIE 模型
├── comfyui/
│   ├── install-comfyui.sh      # 安裝 ComfyUI
│   ├── install-ernie-image.sh  # ERNIE Image / FLUX 模型
│   ├── install-qwen-image.sh   # Qwen-Image GGUF 模型
│   └── workflows/              # ComfyUI Workflow JSON
│       ├── flux_fp8.json
│       ├── qwen-image.json
│       └── ...
└── utils/
    ├── check-ai-updates.sh     # 查詢 GitHub 最新版本
    └── download-hf-model.sh    # HuggingFace 模型下載工具
```

## 共用路徑設定

所有腳本共用 `lib/common.sh` 的路徑變數，可透過環境變數覆蓋：

```bash
export AI_BASE="$HOME"           # 基準目錄（預設 $HOME）
export MODEL_DIR="$HOME/models"  # 模型存放目錄（所有工具共用）
export LLAMA_DIR="$HOME/llama.cpp"
export SD_DIR="$HOME/sd-cpp"
export COMFY_DIR="$HOME/ComfyUI"
```

### 模型共用目錄結構

```
$MODEL_DIR/
├── llama/    # GGUF 語言模型（llama.cpp 使用）
├── sd/       # Stable Diffusion 模型
└── comfyui/  # ComfyUI 模型（可 symlink 至其他目錄）
```

避免重複下載相同模型佔用磁碟空間。

## 快速開始

### 安裝 llama.cpp

```bash
bash llama-cpp/install-llama-cpp.sh
```

### 安裝並啟動（一站式）

```bash
bash llama-cpp/start-llama.cpp.sh      # llama.cpp 完整部署
bash llama-cpp/start-qwen36.sh         # Qwen3.6 模型
bash llama-cpp/start-tq.sh             # TurboQuant 壓縮版
```

### 安裝 ComfyUI

```bash
bash comfyui/install-comfyui.sh
bash comfyui/install-ernie-image.sh    # ERNIE Image 模型
bash comfyui/install-qwen-image.sh     # Qwen-Image 模型
```

### 安裝 stable-diffusion.cpp

```bash
bash sd-cpp/install-sd-ernie.sh
```

### 工具

```bash
bash utils/check-ai-updates.sh     # 查詢所有工具最新版本
bash utils/download-hf-model.sh    # 下載 HuggingFace 模型
```

## 系統需求

- Ubuntu 22.04+ / WSL2
- NVIDIA GPU（CUDA 12.x 建議）或 AMD ROCm 或 CPU only
- curl、jq、git、wget
- Python 3.10+（ComfyUI 需要）

## 注意事項

- CUDA 13.2 已知輸出亂碼，請使用 CUDA 12.x
- Qwen3.6 不支援 Ollama（Vision mmproj 獨立）
- TurboQuant fork 尚未合併主線，與標準 llama.cpp 二進位不相容
