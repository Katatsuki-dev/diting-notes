#!/bin/bash
# nightshift.sh —— 夜间算力：充电且内存够时，跑低优先级批处理。
#
# 用法:
#   bash tools/nightshift.sh --dry                 # 只看会跑什么，不动手
#   bash tools/nightshift.sh                        # 默认任务，跑到底
#   bash tools/nightshift.sh --hours 3              # 最多跑 3 小时，到点收工（支持小数 0.1）
#   bash tools/nightshift.sh --jobs fingerprint,zipcheck
#   bash tools/nightshift.sh --jobs shrink --src /sdcard/DCIM/Camera --dst /root/papers/log/nightshift/thumbs
#   bash tools/nightshift.sh --jobs asr --src /sdcard/Recordings
#   bash tools/nightshift.sh --jobs transcribe      # 批量转写 papers/log/audio/*.wav → papers/log/asr/<同名>.txt
#   bash tools/nightshift.sh --jobs thumb           # /sdcard/Pictures 大图 → /sdcard/Pictures/_thumb/ 480 宽
#   bash tools/nightshift.sh --report               # 读最近一次运行，输出三行人话（可直接贴进汇报）
#
# 任务（白名单，只做本地、只读原文件、不删任何东西）:
#   fingerprint  给 ≥200MB 的模型/大文件算「前 8MB sha256」指纹，查重复（省时、不吃内存）
#   zipcheck     逐个跑 zip 完整性校验（流式，低内存），坏包早发现
#   shrink       批量缩图到 --dst（ffmpeg，低优先级，CPU 密集、内存小）
#   asr          批量转写（套 memguard，最吃内存，默认不跑）
#   transcribe   papers/log/audio 下未转写的音频批量走 asr_best.sh（NPU 优先），已有 txt 跳过
#   thumb        /sdcard/Pictures 下 >1MB 的图生成 480 宽缩略图到 _thumb/（保目录结构，已有跳过）
#
# 闸门（不满足直接退出，不动任何文件）:
#   充电中（status=Charging/Full）且 MemAvailable ≥ MINMEM（默认 2500 MB）
#   跑的过程中每个 job 内部复查内存，跌破 FLOOR（默认 1500）立即收工 —— 引擎死因是 LOW_MEMORY。
#
# 并发: 写死在实现里 —— 任务串行（for 循环），且整脚本有锁文件，
#       同一时刻只允许一个 nightshift 在跑（吃内存的 job 永不同时开两个）。
#
# 退出码:
#   0  正常完成
#   2  参数错
#   64 闸门没过（没充电 / 内存不足）
#   65 有任务失败
#   66 到 --hours 时限，提前收工（已完成的部分有效）
#   67 已有另一个 nightshift 在跑（锁被占）
#
# 日志: /root/papers/log/nightshift.log（追加，带时间戳与退出码）
# 运行档案: /root/papers/log/nightshift/last-run.json（--report 读它）

set -uo pipefail
ROOT="${ROOT:-/root}"
LOG="${NS_LOG:-$ROOT/papers/log/nightshift.log}"
STATE_DIR="$ROOT/papers/log/nightshift"
STATE="$STATE_DIR/last-run.json"
LOCK="$STATE_DIR/.lock"
MINMEM="${MINMEM:-2500}"
FLOOR="${FLOOR:-1500}"
# 转写类任务的专用门槛：实测单次转写峰值吃 1.78 GB（3295MB→1514MB，2026-12-11），
# 所以开跑前至少要 3300MB，才能保证跑中仍在 1500MB 以上（引擎死因 LOW_MEMORY）。
ASR_MINMEM="${ASR_MINMEM:-3300}"
HOURS="0"
DRY=0
REPORT=0
JOBS="fingerprint,zipcheck"
SRC=""
DST=""
mkdir -p "$(dirname "$LOG")" "$STATE_DIR"

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG" >&2; }
usage() { awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry) DRY=1 ;;
    --report) REPORT=1 ;;
    --hours) HOURS="${2:?}"; shift ;;
    --jobs) JOBS="${2:?}"; shift ;;
    --src) SRC="${2:?}"; shift ;;
    --dst) DST="${2:?}"; shift ;;
    --min-mem) MINMEM="${2:?}"; shift ;;
    -h|--help) usage ;;
    *) echo "未知参数: $1" >&2; usage ;;
  esac
  shift
done
# 时限允许小数（0.1 = 6 分钟）；用 awk 换算成秒，避免 bash 只认整数
case "$HOURS" in
  ''|*[!0-9.]*|*.*.*) echo "--hours 要数字（可带小数，如 0.1）" >&2; exit 2 ;;
esac
TIMEOUT_SECS=$(awk -v h="$HOURS" 'BEGIN{printf "%d", h*3600}')

mem_avail() { awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo; }
charging() {
  local st
  st=$(adb -s 127.0.0.1:5555 shell dumpsys battery 2>/dev/null | awk '/status:/{print $2; exit}')
  case "$st" in 2|5) return 0 ;; esac
  local s2
  s2=$(cat /sys/class/power_supply/battery/status 2>/dev/null)
  case "$s2" in Charging|Full) return 0 ;; *) return 1 ;; esac
}

# ---------- --report：三行人话，读上次运行档案 ----------
write_report() {
  local rc="$1" reason="$2"
  python3 - "$STATE" "$JOBS" "$HOURS" "$AVAIL" "$CHG" "$DRY" "$rc" "$reason" "$JOBREC" <<'PY'
import json, sys, time, os
state, jobs, hours, avail, chg, dry, rc, reason, recpath = sys.argv[1:10]
rows=[]
if os.path.exists(recpath):
    for line in open(recpath, encoding='utf-8'):
        p=line.rstrip('\n').split('\t')
        if len(p)==4:
            rows.append({"job":p[0],"rc":int(p[1]),"secs":float(p[2]),"minmem":int(p[3])})
data={"finished":time.strftime('%F %T'),"jobs":jobs,"hours":hours,"mem_mb":int(avail),
      "charging":chg=="yes","dry":dry=="1","rc":int(rc),"reason":reason,"runs":rows,
      "total_secs":round(sum(r["secs"] for r in rows),1),
      "minmem":min([r["minmem"] for r in rows], default=None)}
json.dump(data, open(state,'w',encoding='utf-8'), ensure_ascii=False, indent=1)
PY
}

if [ "$REPORT" = 1 ]; then
  python3 - "$STATE" <<'PY'
import json, sys, os
p=sys.argv[1]
if not os.path.exists(p):
    print("还没跑过夜间任务。先跑一次：bash tools/nightshift.sh --hours 0.1 --jobs transcribe,thumb")
    raise SystemExit(0)
d=json.load(open(p,encoding='utf-8'))
runs=d.get("runs") or []
ok=[r for r in runs if r["rc"]==0]
bad=[r for r in runs if r["rc"]!=0]
names={"fingerprint":"查大文件指纹","zipcheck":"查压缩包坏没坏","shrink":"缩图",
       "asr":"批量转写","transcribe":"转写录音","thumb":"生成缩略图"}
did="、".join(f'{names.get(r["job"], r["job"])}（{r["job"]}）' for r in ok) or "没干成活"
secs=int(d.get("total_secs") or 0)
line1=f'1) 干了什么：{d["finished"]} 那一趟，跑的是 {did}。'
line2=f'2) 用了多久：一共 {secs//60} 分 {secs%60} 秒，完成 {len(ok)} 项、没成 {len(bad)} 项，最低内存 {d.get("minmem")} MB。'
res = "全部正常" if not bad and d.get("rc")==0 else ("到点了提前收工" if d.get("rc")==66 else f'有 {len(bad)} 项没成')
line3=f'3) 结果好不好：{res}（退出码 {d.get("rc")}）。'
if bad:
    line3 += "没成的：" + "、".join(names.get(r["job"], r["job"]) for r in bad) + "，细节看日志。"
print(line1); print(line2); print(line3)
PY
  exit 0
fi

# ---------- 单实例锁（并发=1 的硬保证）----------
if ! mkdir "$LOCK" 2>/dev/null; then
  OLD=$(cat "$LOCK/pid" 2>/dev/null || echo 0)
  if [ "${OLD:-0}" -gt 0 ] && [ -d "/proc/$OLD" ]; then
    log "已有 nightshift 在跑（pid $OLD），本次退出 67，未动任何文件。"
    exit 67
  fi
  log "发现陈旧锁（pid ${OLD:-?} 已不在），接管。"
  echo $$ > "$LOCK/pid"
else
  echo $$ > "$LOCK/pid"
fi
cleanup() { rm -rf "$LOCK"; }
trap cleanup EXIT

# ---------- 闸门 ----------
AVAIL=$(mem_avail)
CHG=no; charging && CHG=yes
ITEMS_SRC="${SRC:-/sdcard/Download}"
if [ "$DRY" = 1 ]; then
  log "[dry] 任务=$JOBS 充电=$CHG 可用内存=${AVAIL}MB 门槛=${MINMEM}MB 时限=${HOURS}h 源=$ITEMS_SRC"
fi
if [ "$CHG" != yes ] || [ "${AVAIL:-0}" -lt "$MINMEM" ]; then
  log "闸门未过：充电=$CHG 可用内存=${AVAIL}MB (<${MINMEM}MB)。退出 64，未动任何文件。"
  exit 64
fi

DEADLINE=0
[ "$TIMEOUT_SECS" -gt 0 ] && DEADLINE=$(( $(date +%s) + TIMEOUT_SECS ))
out_of_time() { [ "$DEADLINE" -gt 0 ] && [ "$(date +%s)" -ge "$DEADLINE" ]; }
mem_ok() { [ "$(mem_avail)" -ge "$FLOOR" ]; }
NI() { if command -v ionice >/dev/null 2>&1; then ionice -c3 nice -n 19 "$@"; else nice -n 19 "$@"; fi; }

# 跑一项重活，同时每秒盯内存：跌破 FLOOR 就把这一项整组停掉（返回 90）
# 为什么要有它：单次转写内部会吃掉 1.5G 左右，只在「每个文件开跑前」检查不够 ——
# 2026-12-11 实测 asr 单文件期间可用内存从 2794MB 掉到 1222MB，引擎就是被这样杀掉的。
run_guarded() {
  local cpid pgid
  setsid "$@" & cpid=$!
  pgid=$cpid
  while kill -0 "$cpid" 2>/dev/null; do
    if [ "$(mem_avail)" -lt "$FLOOR" ]; then
      log "[guard] 可用内存跌破 ${FLOOR}MB（现 $(mem_avail)MB），停掉本项"
      kill -TERM -"$pgid" 2>/dev/null || kill -TERM "$cpid" 2>/dev/null
      sleep 2
      kill -KILL -"$pgid" 2>/dev/null || kill -KILL "$cpid" 2>/dev/null
      wait "$cpid" 2>/dev/null
      return 90
    fi
    sleep 1
  done
  wait "$cpid"; return $?
}
JOBREC="$STATE_DIR/.jobrec.$$"
: > "$JOBREC"

FAILED=0
TIMEOUT=0
trap 'log "收工：内存跌破 ${FLOOR}MB 或收到中断，已停。"; rm -rf "$LOCK"; exit 66' USR1

# ---------- 任务 ----------
job_fingerprint() {
  log "[fingerprint] 开始，源=$ITEMS_SRC"
  python3 - "$ITEMS_SRC" "$STATE_DIR/fingerprints.txt" <<'PY'
import hashlib, os, sys, time
src, out = sys.argv[1], sys.argv[2]
rows=[]
for dp, dn, fn in os.walk(src):
    dn[:] = [d for d in dn if d not in ('.thumbs', '.git')]
    for f in fn:
        p=os.path.join(dp,f)
        try: st=os.stat(p)
        except OSError: continue
        if st.st_size < 200*1024*1024: continue
        h=hashlib.sha256()
        try:
            with open(p,'rb') as fh: h.update(fh.read(8<<20))
        except OSError: continue
        rows.append((h.hexdigest(), st.st_size, p))
        print(f"  {st.st_size/2**30:6.2f}G {h.hexdigest()[:16]} {p}", file=sys.stderr, flush=True)
by={}
for h,s,p in rows: by.setdefault(h,[]).append(p)
with open(out,'a',encoding='utf-8') as fh:
    fh.write(f"# {time.strftime('%F %T')} 源={src}\n")
    for h,s,p in rows: fh.write(f"{h} {s} {p}\n")
    dups=[v for v in by.values() if len(v)>1]
    for grp in dups:
        fh.write("DUP " + " | ".join(grp) + "\n")
print(f"  指纹 {len(rows)} 个，写入 {out}", file=sys.stderr)
for grp in [v for v in by.values() if len(v)>1]:
    print("  重复: " + " | ".join(grp), file=sys.stderr)
PY
  [ $? -ne 0 ] && { log "[fingerprint] 失败"; return 1; }
  log "[fingerprint] 完成"
  return 0
}

job_zipcheck() {
  log "[zipcheck] 开始，源=$ITEMS_SRC"
  python3 - "$ITEMS_SRC" <<'PY'
import os, sys, zipfile
src=sys.argv[1]; bad=0; n=0
for dp, dn, fn in os.walk(src):
    dn[:] = [d for d in dn if d not in ('.thumbs', '.git')]
    for f in fn:
        if not f.lower().endswith('.zip'): continue
        p=os.path.join(dp,f)
        try:
            if os.path.getsize(p) < 100*1024*1024: continue
        except OSError: continue
        n+=1
        try:
            with zipfile.ZipFile(p) as z:
                r=z.testzip()
                print(f"  {'OK ' if r is None else 'BAD'} {p}" + (f" (首坏项 {r})" if r else ""), file=sys.stderr, flush=True)
                if r is not None: bad+=1
        except Exception as e:
            print(f"  BAD {p} ({e})", file=sys.stderr, flush=True); bad+=1
print(f"  校验 {n} 个 zip，坏 {bad} 个", file=sys.stderr)
sys.exit(1 if bad else 0)
PY
  local rc=$?
  [ $rc -ne 0 ] && { log "[zipcheck] 有坏包或失败"; return 1; }
  log "[zipcheck] 完成"
  return 0
}

job_shrink() {
  local src="${SRC:-/sdcard/DCIM/Camera}" dst="${DST:-$STATE_DIR/thumbs}"
  command -v ffmpeg >/dev/null || { log "[shrink] 没 ffmpeg，跳过"; return 1; }
  mkdir -p "$dst"
  log "[shrink] 开始 $src -> $dst"
  local n=0 f out
  while IFS= read -r -d '' f; do
    out="$dst/$(basename "${f%.*}").jpg"
    [ -e "$out" ] && continue
    NI ffmpeg -loglevel error -y -i "$f" -vf "scale='min(1024,iw)':-2" -q:v 4 "$out" </dev/null >/dev/null 2>&1 && n=$((n+1))
    out_of_time && { log "[shrink] 到时限，缩了 $n 张"; TIMEOUT=1; return 0; }
    mem_ok || { log "[shrink] 内存跌破 ${FLOOR}MB，停"; return 1; }
  done < <(find "$src" -maxdepth 3 -type f \( -iname '*.jpg' -o -iname '*.png' -o -iname '*.webp' -o -iname '*.heic' \) -print0 2>/dev/null)
  log "[shrink] 完成，新缩 $n 张到 $dst"
  return 0
}

job_asr() {
  local src="${SRC:-/sdcard/Recordings}" dst="${DST:-$STATE_DIR/asr}"
  local runner="$ROOT/tools/asr_best.sh"
  [ -x "$runner" ] || { log "[asr] 缺 $runner，跳过"; return 1; }
  export ASR_NPU_GATE="$ASR_MINMEM"
  mkdir -p "$dst"
  log "[asr] 开始 $src -> $dst"
  local f name n=0 rc
  while IFS= read -r -d '' f; do
    name=$(basename "${f%.*}")
    [ -s "$dst/$name.txt" ] && continue
    [ "$(mem_avail)" -lt "$ASR_MINMEM" ] && { log "[asr] 内存不足 ${ASR_MINMEM}MB（转写专用门槛），停"; return 1; }
    run_guarded bash "$ROOT/tools/memguard.sh" "$ASR_MINMEM" bash "$runner" "$f" auto "$name" \
      >"$dst/$name.log" 2>>"$LOG"; rc=$?
    [ "$rc" -eq 90 ] && { log "[asr] 内存跌破 ${FLOOR}MB 被叫停"; return 1; }
    # asr_best 把正文写 papers/log/asr/<名>.txt；拷一份到 dst，stdout 另存 .log
    [ -s "$ROOT/papers/log/asr/$name.txt" ] && cp -f "$ROOT/papers/log/asr/$name.txt" "$dst/$name.txt"
    [ -s "$dst/$name.txt" ] && n=$((n+1))
    out_of_time && { log "[asr] 到时限，转了 $n 个"; TIMEOUT=1; return 0; }
  done < <(find "$src" -maxdepth 2 -type f \( -iname '*.m4a' -o -iname '*.wav' -o -iname '*.mp3' -o -iname '*.amr' \) -print0 2>/dev/null)
  log "[asr] 完成，转写 $n 个"
  return 0
}

# 批量转写录音：源 papers/log/audio/*.wav → papers/log/asr/<同名>.txt（asr_best 自己落盘）
# 已有 txt 就跳过；stdout 落 .log 便于查错；一个接一个，绝不同时开两个吃内存的转写
job_transcribe() {
  local src="${SRC:-$ROOT/papers/log/audio}" dst="${DST:-$ROOT/papers/log/asr}"
  local runner="$ROOT/tools/asr_best.sh"
  [ -x "$runner" ] || { log "[transcribe] 缺 $runner，跳过"; return 1; }
  [ -d "$src" ] || { log "[transcribe] 源目录不存在：$src"; return 1; }
  export ASR_NPU_GATE="$ASR_MINMEM"
  mkdir -p "$dst"
  log "[transcribe] 开始 $src -> $dst"
  local f name out n=0 skip=0 bad=0 t0
  while IFS= read -r -d '' f; do
    name=$(basename "${f%.*}")
    out="$dst/$name.txt"
    if [ -s "$out" ]; then skip=$((skip+1)); continue; fi
    if [ "$(mem_avail)" -lt "$ASR_MINMEM" ]; then log "[transcribe] 内存不足 ${ASR_MINMEM}MB（转写专用门槛），停"; return 1; fi
    t0=$(date +%s)
    log "[transcribe] 转 $name"
    run_guarded bash "$ROOT/tools/memguard.sh" "$ASR_MINMEM" bash "$runner" "$f" auto "$name" \
      >"$dst/$name.log" 2>>"$LOG"; local rc=$?
    if [ "$rc" -eq 90 ]; then log "[transcribe] 内存跌破 ${FLOOR}MB 被叫停，停止"; return 1; fi
    if [ "$rc" -eq 75 ]; then log "[transcribe] 内存闸拦下（75），停止"; return 1; fi
    if [ "$rc" -eq 0 ] && [ -s "$out" ]; then
      n=$((n+1)); log "[transcribe] 好 $name ($(( $(date +%s)-t0 ))s, $(wc -c <"$out") 字节)"
    elif [ -s "$out" ]; then
      n=$((n+1)); log "[transcribe] 好 $name（rc=$rc 但有文本）"
    else
      bad=$((bad+1)); log "[transcribe] 失败 $name rc=$rc，见 $dst/$name.log"
    fi
    out_of_time && { log "[transcribe] 到时限，新转 $n 个"; TIMEOUT=1; return 0; }
  done < <(find "$src" -maxdepth 1 -type f \( -iname '*.wav' -o -iname '*.m4a' -o -iname '*.mp3' -o -iname '*.amr' -o -iname '*.flac' \) -print0 2>/dev/null | sort -z)
  log "[transcribe] 完成：新转 $n 个，跳过已有 $skip 个，失败 $bad 个"
  [ "$bad" -gt 0 ] && return 1
  return 0
}

# 缩略图：/sdcard/Pictures 下 >1MB 的图 → _thumb/ 480 宽，保目录结构，已有跳过，原件只读
job_thumb() {
  local src="${SRC:-/sdcard/Pictures}" dst="${DST:-/sdcard/Pictures/_thumb}"
  [ -d "$src" ] || { log "[thumb] 源目录不存在：$src"; return 1; }
  mkdir -p "$dst" 2>/dev/null || { log "[thumb] 建不了 $dst"; return 1; }
  log "[thumb] 开始 $src -> $dst"
  python3 - "$src" "$dst" "$FLOOR" <<'PY'
import os, sys, io
from PIL import Image
src, dst, floor = sys.argv[1], sys.argv[2], int(sys.argv[3])
EXTS=('.jpg','.jpeg','.png','.webp','.heic','.bmp')
def avail():
    for l in open('/proc/meminfo'):
        if l.startswith('MemAvailable'): return int(l.split()[1])//1024
    return 99999
made=skip=fail=0; saved=0; seen=0
for dp, dn, fn in os.walk(src):
    dn[:] = [d for d in dn if not d.startswith('.') and d not in ('_thumb',)]
    for f in sorted(fn):
        if not f.lower().endswith(EXTS): continue
        p=os.path.join(dp,f)
        try:
            if os.path.getsize(p) <= 1024*1024: continue
        except OSError: continue
        seen+=1
        rel=os.path.relpath(dp, src)
        od=os.path.join(dst, rel) if rel!='.' else dst
        out=os.path.join(od, os.path.splitext(f)[0]+'.jpg')
        if os.path.exists(out):
            skip+=1; continue
        if seen % 25 == 0 and avail() < floor:
            print(f"  内存跌破 {floor}MB，停在 {made} 张", file=sys.stderr); break
        try:
            os.makedirs(od, exist_ok=True)
            with Image.open(p) as im:                      # 按内容判格式：share_*.png 其实是 webp
                im = im.convert('RGB')
                w,h = im.size
                nh = max(1, round(h*480/w))
                im = im.resize((480, nh), Image.LANCZOS)
                im.save(out, 'JPEG', quality=82, optimize=True)
            made+=1
            saved += max(0, os.path.getsize(p) - os.path.getsize(out))
            print(f"  OK {p} -> {out} ({os.path.getsize(out)//1024}KB)", file=sys.stderr, flush=True)
        except Exception as e:
            fail+=1; print(f"  FAIL {p} ({e})", file=sys.stderr, flush=True)
print(f"  候选 {seen} 张，新做 {made}，跳过已有 {skip}，失败 {fail}，约省 {saved//1048576}MB", file=sys.stderr)
sys.exit(1 if fail and not made else 0)
PY
  local rc=$?
  [ $rc -ne 0 ] && { log "[thumb] 有失败项"; return 1; }
  log "[thumb] 完成"
  return 0
}

# ---------- 主循环（串行，一次只一个 job） ----------
log "开工：任务=$JOBS 可用=${AVAIL}MB 充电=$CHG 时限=${HOURS}h dry=$DRY"
IFS=',' read -r -a LIST <<< "$JOBS"
for j in "${LIST[@]}"; do
  case "$j" in
    fingerprint|zipcheck|shrink|asr|transcribe|thumb) ;;
    "" ) continue ;;
    *) echo "未知任务: $j" >&2; rm -rf "$LOCK"; exit 2 ;;
  esac
  if out_of_time; then log "到时限，跳过剩余任务"; TIMEOUT=1; break; fi
  if ! mem_ok; then log "内存跌破 ${FLOOR}MB，跳过剩余任务"; TIMEOUT=1; break; fi
  if [ "$DRY" = 1 ]; then
    log "[dry] 会跑 $j"
    continue
  fi
  T0=$(date +%s%N); MW=$(mktemp)
  ( while :; do awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo >>"$MW"; sleep 1; done ) & SP=$!
  "job_$j"; RC=$?
  kill "$SP" 2>/dev/null; wait "$SP" 2>/dev/null
  SECS=$(awk -v a="$T0" -v b="$(date +%s%N)" 'BEGIN{printf "%.1f",(b-a)/1e9}')
  MINM=$(sort -n "$MW" | head -1); rm -f "$MW"
  printf '%s\t%s\t%s\t%s\n' "$j" "$RC" "$SECS" "${MINM:-0}" >> "$JOBREC"
  log "[$j] 结束 rc=$RC 用时=${SECS}s 期间最低可用内存=${MINM:-?}MB"
  [ "$RC" -ne 0 ] && FAILED=1
done

if [ "$DRY" = 1 ]; then
  log "[dry] 结束（什么都没动）"
  rm -rf "$LOCK"; exit 0
fi
if [ "$TIMEOUT" = 1 ]; then log "收工：到时限"; write_report 66 "到时限"; rm -f "$JOBREC"; exit 66; fi
if [ "$FAILED" = 1 ]; then log "收工：有任务失败"; write_report 65 "有任务失败"; rm -f "$JOBREC"; exit 65; fi
log "收工：全部完成"
write_report 0 "全部完成"; rm -f "$JOBREC"
exit 0
