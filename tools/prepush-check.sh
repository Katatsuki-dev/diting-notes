#!/usr/bin/env bash
# prepush-check.sh —— 推公开仓库前的红线自查（只读，不改文件）
# 用法：bash tools/prepush-check.sh        # 检查已暂存内容
#       bash tools/prepush-check.sh --all  # 检查整个仓库已跟踪文件
set -uo pipefail
LIST=$(git diff --cached --name-only 2>/dev/null)
[ "${1:-}" = "--all" ] && LIST=$(git ls-files)
fail=0
echo "== 1. 禁止的二进制/媒体文件 =="
echo "$LIST" | grep -Ei '\.(jpe?g|png|webp|gif|mp4|mov|mkv|mp3|wav|safetensors|bin|onnx|zip|tar|gz|apk|so|dex)$' && { echo "!! 命中媒体/模型/二进制，禁止入库"; fail=1; }
echo "== 2. 疑似凭据 =="
echo "$LIST" | while read -r f; do [ -f "$f" ] || continue; grep -nEI 'sk-[A-Za-z0-9]{16,}|ghp_[A-Za-z0-9]{20,}|BEGIN [A-Z ]*PRIVATE KEY|password\s*[:=]\s*\S+|token\s*[:=]\s*[A-Za-z0-9_\-]{16,}' "$f" /dev/null 2>/dev/null | sed "s|^|$f:|"; done | head -20
echo "== 3. 个人路径/账号痕迹 =="
echo "$LIST" | while read -r f; do [ -f "$f" ] || continue; grep -nE '/data/user/0/|/data/data/|@[A-Za-z0-9.-]+\.(com|cn|net)|抖音号|手机号|身份证' "$f" 2>/dev/null | sed "s|^|$f:|"; done | head -20

echo "== 5. 成人/敏感内容痕迹（一律不发） =="
echo "$LIST" | while read -r f; do [ -f "$f" ] || continue; grep -nEi 'nsfw|hentai|r-?18|porn|xxx|擦边|无码|里番|色情|裸|走光|福利图|adult' "$f" 2>/dev/null | sed "s|^|$f:|"; done | head -20
echo "$LIST" | grep -Ei 'nsfw|hentai|r18|porn|擦边|色情|裸|福利' && { echo "!! 文件名含成人关键词，禁止入库"; fail=1; }

echo "== 4. 条目数 =="
echo "$LIST" | wc -l
[ "$fail" = 0 ] && echo "结论：未发现禁止项（仍建议人工过一眼 diff）" || echo "结论：有禁止项，先处理再推"
