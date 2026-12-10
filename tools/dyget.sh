#!/usr/bin/env bash
# dyget.sh —— 抖音/网页视频取原片：全程在 proot 内的无头浏览器里跑，**绝不启动手机前台 App**
#
# 用法：
#   bash tools/dyget.sh <分享链接|完整URL|aweme_id> [输出文件]
# 例：
#   bash tools/dyget.sh https://v.douyin.com/QnRFTANDvA0/ /tmp/cat.mp4
#   bash tools/dyget.sh 7716869689594416399
#
# 输出：最后一行为 MP4 绝对路径；退出码 0=成功 2=参数错 64=内存不足 65=取不到播放地址 66=下载失败
set -uo pipefail
UA_M="Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/124 Mobile Safari/537.36"
MIN_MEM="${DYGET_MIN_MEM:-2000}"

[ $# -ge 1 ] || { echo "用法: bash tools/dyget.sh <链接|id> [输出.mp4]" >&2; exit 2; }
IN="$1"; OUT="${2:-/tmp/dyget_$(date +%s).mp4}"

avail=$(awk '/MemAvailable/{printf "%d",$2/1024}' /proc/meminfo)
[ "$avail" -ge "$MIN_MEM" ] || { echo "内存不足：MemAvailable=${avail}MB < ${MIN_MEM}MB" >&2; exit 64; }

# 1) 归一成 douyin.com/video/<id> 或保留原 URL
TARGET=$(python3 - "$IN" <<'PY'
import re,sys,urllib.request
s=sys.argv[1].strip()
m=re.search(r'(\d{15,})', s)
if 'v.douyin.com' in s and not m:
    req=urllib.request.Request(s, method='HEAD', headers={'User-Agent':'Mozilla/5.0'})
    with urllib.request.urlopen(req, timeout=20) as r:
        s=r.geturl()
    m=re.search(r'(\d{15,})', s)
if 'douyin.com' in s and m:
    print(f"https://www.douyin.com/video/{m.group(1)}")
elif s.startswith('http'):
    print(s)
elif m:
    print(f"https://www.douyin.com/video/{m.group(1)}")
else:
    print("")
PY
)
[ -n "$TARGET" ] || { echo "解析不了这个链接/ID：$IN" >&2; exit 2; }
echo "页面: $TARGET"

# 2) 无头浏览器里点一下播放，读出 video.currentSrc（playwm 直链）
SRC=$(timeout 180 python3 - "$TARGET" <<'PY'
import sys
from playwright.sync_api import sync_playwright
url=sys.argv[1]
UA="Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/124 Mobile Safari/537.36"
with sync_playwright() as p:
    b=p.chromium.launch(headless=True,args=["--no-sandbox","--autoplay-policy=no-user-gesture-required","--mute-audio"])
    pg=b.new_page(user_agent=UA)
    pg.goto(url, wait_until="domcontentloaded", timeout=60000)
    pg.wait_for_timeout(6000)
    for sel in ("video","[class*=player] video"):
        try:
            pg.click(sel, timeout=2500); break
        except Exception: pass
    pg.wait_for_timeout(4000)
    src=pg.evaluate("()=>{const v=document.querySelector('video');return v?v.currentSrc:''}")
    b.close()
    print(src or "")
PY
)
[ -n "$SRC" ] || { echo "取不到播放地址（可能需登录/风控）" >&2; exit 65; }
echo "地址: ${SRC:0:90}..."

# 3) 下载（带 Referer，否则 403）
curl -sL -m 180 -A "$UA_M" -e "https://www.douyin.com/" "$SRC" -o "$OUT" || { echo "下载失败" >&2; exit 66; }
sz=$(stat -c%s "$OUT" 2>/dev/null || echo 0)
[ "$sz" -gt 10000 ] || { echo "下载文件异常：${sz} 字节" >&2; exit 66; }

# 4) 顺带报一下规格
ffprobe -v error -show_entries format=duration:stream=codec_name,width,height -of default=nw=1 "$OUT" 2>/dev/null | tr '\n' ' ' | sed 's/^/规格: /'; echo
echo "$OUT"
