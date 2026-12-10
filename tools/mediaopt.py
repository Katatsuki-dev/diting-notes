#!/usr/bin/env python3
"""mediaopt.py —— 媒体库整理一体工具（图片/视频）：盘点、查重、WebP 副本、索引。

为什么要它：手机 224G 里塞了几千张图/视频，想腾空间又怕删错。本工具只在**读**的一侧动手，
所有产物都是新文件（papers/*.md、/sdcard/Pictures/_opt/），原件一律不动。

子命令
  inventory  盘点：目录/文件数/总量/年月分布/最大十个
  dupes      查重候选：同尺寸+同大小 → 精确类；dHash 汉明距离 → 近似类。只报不删
  webp       对 >N MB 的 JPEG/PNG 生成 WebP 副本到 /sdcard/Pictures/_opt/（保留目录结构）
  index      每张图一行：路径、尺寸、时间、一句话标签（本地启发式，不联网）

用法示例
  python3 tools/mediaopt.py inventory --out papers/媒体库-盘点.md
  python3 tools/mediaopt.py dupes     --out papers/媒体库-重复候选.md
  python3 tools/mediaopt.py webp      --min-mb 2 --dry
  python3 tools/mediaopt.py webp      --min-mb 2 --batch 300
  python3 tools/mediaopt.py index     --out papers/媒体库-索引.md

硬规矩（写进代码，不靠自觉）
  * EXCLUDE 前缀里的东西连**遍历都不进**（受保护目录）
  * 每批 ≤BATCH(300) 个文件，批间 gc，避免把 LOW_MEMORY 的引擎带走
  * 任何删除动作都不存在；webp 只写新文件，`_opt` 已存在则跳过
  * 退出码：0 正常 / 2 参数错 / 3 无命中 / 4 部分失败（详见 stderr 汇总）
"""
import argparse
import gc
import hashlib
import os
import sys
import time
from collections import Counter, defaultdict

IMG_EXT = {'.jpg', '.jpeg', '.png', '.webp', '.bmp', '.gif', '.heic', '.heif', '.dng', '.tif', '.tiff', '.avif'}
VID_EXT = {'.mp4', '.mov', '.mkv', '.avi', '.3gp', '.webm', '.m4v', '.ts', '.flv', '.wmv'}
DEFAULT_ROOTS = ['/sdcard/DCIM', '/sdcard/Pictures', '/sdcard/Download']
# 绝对不碰：受保护的留档目录（前缀匹配，连同子项都不遍历）
EXCLUDE = [
    '/sdcard/Download/DSH-Go/_归档/2026-12-06/留档-不要删',
    '/sdcard/DSH-Go/_归档/2026-12-06/留档-不要删',
    # 产出目录自身，避免自己扫自己
    '/sdcard/Pictures/_opt',
    '/sdcard/Pictures/_thumb',
]
BATCH = 300


def human(n):
    n = float(n)
    for u in ('B', 'KB', 'MB', 'GB', 'TB'):
        if n < 1024 or u == 'TB':
            return f"{n:.1f}{u}" if u != 'B' else f"{int(n)}B"
        n /= 1024.0


def excluded(path):
    return any(path == e or path.startswith(e + '/') for e in EXCLUDE)


def scan(roots):
    """流式遍历，返回 [(path, size, mtime)]。跳过受保护目录与符号链接。"""
    out = []
    for root in roots:
        if not os.path.isdir(root) or excluded(root):
            continue
        stack = [root]
        while stack:
            d = stack.pop()
            try:
                it = os.scandir(d)
            except OSError as e:
                print(f"[warn] 读不了 {d}: {e}", file=sys.stderr)
                continue
            with it:
                for ent in it:
                    p = ent.path
                    if excluded(p):
                        continue
                    try:
                        if ent.is_dir(follow_symlinks=False):
                            stack.append(p)
                        elif ent.is_file(follow_symlinks=False):
                            st = ent.stat(follow_symlinks=False)
                            out.append((p, st.st_size, st.st_mtime))
                    except OSError:
                        continue
    return out


def kind(path):
    e = os.path.splitext(path)[1].lower()
    if e in IMG_EXT:
        return 'image'
    if e in VID_EXT:
        return 'video'
    return 'other'


def ym(ts):
    return time.strftime('%Y-%m', time.localtime(ts))


# ---------------------------------------------------------------- inventory
def cmd_inventory(a):
    files = scan(a.root or DEFAULT_ROOTS)
    lines, warn = [], []
    per_root = defaultdict(lambda: {'n': 0, 'img': 0, 'vid': 0, 'other': 0, 'bytes': 0})
    months = defaultdict(lambda: {'n': 0, 'bytes': 0})
    for p, sz, mt in files:
        k = kind(p)
        r = next((r for r in (a.root or DEFAULT_ROOTS) if p.startswith(r + '/')), '?')
        d = per_root[r]
        d['n'] += 1
        d[{'image': 'img', 'video': 'vid'}.get(k, 'other')] += 1
        d['bytes'] += sz
        m = months[ym(mt)]
        m['n'] += 1
        m['bytes'] += sz

    total_n = len(files)
    total_b = sum(s for _, s, _ in files)
    img_n = sum(1 for p, _, _ in files if kind(p) == 'image')
    vid_n = sum(1 for p, _, _ in files if kind(p) == 'video')

    lines.append("# 媒体库盘点\n")
    lines.append(f"生成时间：{time.strftime('%Y-%m-%d %H:%M')}　扫描根：{', '.join(a.root or DEFAULT_ROOTS)}\n")
    lines.append(f"**合计 {total_n} 个文件 / {human(total_b)}（其中图片 {img_n}、视频 {vid_n}）**\n")
    lines.append("> 只统计文件，不含目录；`_归档/2026-12-06/留档-不要删/` 与产出目录 `_opt`/`_thumb` 已整体跳过。\n")

    lines.append("## 一、按目录\n")
    lines.append("| 目录 | 文件数 | 图片 | 视频 | 其它 | 总大小 |")
    lines.append("|---|---:|---:|---:|---:|---:|")
    for r, d in sorted(per_root.items(), key=lambda kv: -kv[1]['bytes']):
        lines.append(f"| `{r}` | {d['n']} | {d['img']} | {d['vid']} | {d['other']} | {human(d['bytes'])} |")

    lines.append("\n## 二、按年月分布\n")
    lines.append("| 年月 | 文件数 | 总大小 |")
    lines.append("|---|---:|---:|")
    for m in sorted(months):
        lines.append(f"| {m} | {months[m]['n']} | {human(months[m]['bytes'])} |")

    lines.append("\n## 三、最大的十个文件\n")
    lines.append("| # | 文件 | 大小 | 时间 |")
    lines.append("|---:|---|---:|---|")
    for i, (p, sz, mt) in enumerate(sorted(files, key=lambda t: -t[1])[:10], 1):
        lines.append(f"| {i} | `{p}` | {human(sz)} | {time.strftime('%Y-%m-%d', time.localtime(mt))} |")

    # 扩展名分布，方便看"谁在吃空间"
    ext = Counter()
    extb = Counter()
    for p, sz, _ in files:
        e = os.path.splitext(p)[1].lower() or '(无)'
        ext[e] += 1
        extb[e] += sz
    lines.append("\n## 四、按扩展名（前 15）\n")
    lines.append("| 扩展名 | 文件数 | 总大小 |")
    lines.append("|---|---:|---:|")
    for e, _ in extb.most_common(15):
        lines.append(f"| `{e}` | {ext[e]} | {human(extb[e])} |")

    body = '\n'.join(lines) + '\n'
    if a.out:
        os.makedirs(os.path.dirname(a.out), exist_ok=True)
        with open(a.out, 'w', encoding='utf-8') as f:
            f.write(body)
        print(f"[inventory] {total_n} 个文件 / {human(total_b)} → {a.out}")
    else:
        print(body)
    return 0


# ---------------------------------------------------------------- dupes
def dhash(path, size=8):
    from PIL import Image
    im = Image.open(path)
    im.draft('L', (256, 256))
    im = im.convert('L').resize((size + 1, size), Image.LANCZOS)
    px = list(im.getdata())
    v = 0
    w = size + 1
    for y in range(size):
        row = px[y * w:(y + 1) * w]
        for x in range(size):
            v = (v << 1) | (1 if row[x] > row[x + 1] else 0)
    return v


def ham(a, b):
    return bin(a ^ b).count('1')


def md5(path, limit=None):
    h = hashlib.md5()
    with open(path, 'rb') as f:
        while True:
            b = f.read(1 << 20)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def cmd_dupes(a):
    files = scan(a.root or DEFAULT_ROOTS)
    imgs = [(p, s, m) for p, s, m in files if kind(p) == 'image' and s >= 64 * 1024]
    lines = []
    lines.append("# 媒体库重复候选（只报，不删）\n")
    lines.append(f"生成时间：{time.strftime('%Y-%m-%d %H:%M')}　候选池：{len(imgs)} 张图（≥64KB）\n")

    # 第一层：同大小分组（同尺寸无法不打开文件即得，先按大小收窄）
    by_size = defaultdict(list)
    for p, s, m in imgs:
        by_size[s].append(p)
    size_groups = {k: v for k, v in by_size.items() if len(v) > 1}

    # 第二层：对同大小组算 md5，确认是否字节级相同
    exact = []
    partial_fail = 0
    for s, group in sorted(size_groups.items(), key=lambda kv: -kv[0]):
        hs = defaultdict(list)
        for p in group:
            try:
                hs[md5(p)].append(p)
            except OSError:
                partial_fail += 1
        for h, ps in hs.items():
            if len(ps) > 1:
                exact.append((s, h, sorted(ps)))

    # 第三层：dHash 近似（对所有图分批，<BATCH 一批算完就 gc）
    hashes = []
    from PIL import Image
    fails = 0
    for i in range(0, len(imgs), BATCH):
        chunk = imgs[i:i + BATCH]
        for p, s, m in chunk:
            try:
                im = Image.open(p)
                w, h = im.size
                im.close()
                hashes.append((p, s, m, w, h, dhash(p)))
            except Exception:
                fails += 1
        gc.collect()
        print(f"[dupes] 指纹 {min(i+BATCH, len(imgs))}/{len(imgs)}", file=sys.stderr)

    # 按 (w,h) 分桶再比汉明距离，避免 O(n^2) 全比
    buckets = defaultdict(list)
    for rec in hashes:
        buckets[(rec[3], rec[4])].append(rec)
    near = []
    seen_pairs = set()
    for key, recs in buckets.items():
        if len(recs) < 2:
            continue
        for i in range(len(recs)):
            for j in range(i + 1, len(recs)):
                d = ham(recs[i][5], recs[j][5])
                if d <= a.hamming:
                    a1, a2 = recs[i][0], recs[j][0]
                    if (a1, a2) in seen_pairs:
                        continue
                    seen_pairs.add((a1, a2))
                    near.append((d, recs[i], recs[j]))

    exact_paths = {p for _, _, ps in exact for p in ps}
    near = [t for t in near if not (t[1][0] in exact_paths and t[2][0] in exact_paths)]

    lines.append("## 一、字节级完全相同（同大小 + 同 md5）\n")
    if not exact:
        lines.append("无。\n")
    else:
        wasted = sum(s * (len(ps) - 1) for s, _, ps in exact)
        lines.append(f"共 {len(exact)} 组，冗余副本 {sum(len(ps)-1 for _,_,ps in exact)} 个，"
                     f"若只留一份可省 **{human(wasted)}**。\n")
        lines.append("| 组 | 大小 | 份数 | 路径 |")
        lines.append("|---:|---:|---:|---|")
        for i, (s, h, ps) in enumerate(sorted(exact, key=lambda t: -t[0]), 1):
            lines.append(f"| {i} | {human(s)} | {len(ps)} | " + '<br>'.join(f"`{p}`" for p in ps) + " |")

    lines.append(f"\n## 二、近似重复（同宽高 + dHash 汉明 ≤ {a.hamming}）\n")
    if not near:
        lines.append("无。\n")
    else:
        near.sort(key=lambda t: t[0])
        lines.append(f"共 {len(near)} 对。**这类不一定是废图**（连拍、同一场景不同角度、缩图与原图都会命中），只作候选。\n")
        lines.append("| 判据 | 距离 | A | B | 大小 A/B |")
        lines.append("|---|---:|---|---|---|")
        for d, r1, r2 in near[:a.top]:
            lines.append(f"| {r1[3]}x{r1[4]} | {d} | `{r1[0]}` | `{r2[0]}` | {human(r1[1])}/{human(r2[1])} |")

    lines.append("\n## 三、口径说明\n")
    lines.append("- 精确组 = 同大小 + 同 md5，删任一份内容都一致；但**本工具不删**，要动请人工确认。")
    lines.append("- 近似组按 `(宽,高)` 分桶再比 dHash，跨尺寸的缩放副本不会进这一节（会漏，这是取舍）。")
    lines.append(f"- 本次指纹阶段失败 {fails} 张（损坏/不支持的格式），md5 阶段失败 {partial_fail} 个。")

    body = '\n'.join(lines) + '\n'
    if a.out:
        os.makedirs(os.path.dirname(a.out), exist_ok=True)
        with open(a.out, 'w', encoding='utf-8') as f:
            f.write(body)
        print(f"[dupes] 精确 {len(exact)} 组 / 近似 {len(near)} 对 → {a.out}")
    else:
        print(body)
    return 0 if (exact or near) else 3


# ---------------------------------------------------------------- webp
def cmd_webp(a):
    from PIL import Image
    Image.MAX_IMAGE_PIXELS = None
    files = scan(a.root or DEFAULT_ROOTS)
    # 回收站(.globalTrash)里的文件已被删、只等清理，给它们做副本纯属浪费，
    # 所以 webp 这一侧单独跳过（盘点那侧仍然统计，因为它确实占空间）。
    cand = [(p, s) for p, s, _ in files
            if kind(p) == 'image' and os.path.splitext(p)[1].lower() in ('.jpg', '.jpeg', '.png')
            and s >= a.min_mb * 1024 * 1024
            and '/.globalTrash/' not in p]
    cand.sort(key=lambda t: -t[1])
    if a.limit:
        cand = cand[:a.limit]
    print(f"[webp] 候选 {len(cand)} 张（≥{a.min_mb}MB 的 JPEG/PNG）")

    out_root = a.out_root
    tot_in = tot_out = 0
    done = skip = fail = 0
    psnr_samples = []
    t0 = time.time()
    for i in range(0, len(cand), a.batch):
        chunk = cand[i:i + a.batch]
        for p, s in chunk:
            rel = p.lstrip('/')
            dst = os.path.join(out_root, rel)
            dst = os.path.splitext(dst)[0] + '.webp'
            tot_in += s
            if os.path.exists(dst) and os.path.getsize(dst) > 0 and not a.force:
                skip += 1
                tot_out += os.path.getsize(dst)
                continue
            if a.dry:
                done += 1
                continue
            try:
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                im = Image.open(p)
                im.load()
                q = a.quality
                im.save(dst, 'WEBP', quality=q, method=4)
                osz = os.path.getsize(dst)
                tot_out += osz
                done += 1
                if len(psnr_samples) < a.psnr_n:
                    psnr_samples.append((p, dst, im.size))
                im.close()
                del im
            except Exception as e:
                fail += 1
                print(f"[webp] 失败 {p}: {e}", file=sys.stderr)
        gc.collect()
        print(f"[webp] {min(i+a.batch, len(cand))}/{len(cand)}  省 {human(tot_in-tot_out)}  "
              f"({time.time()-t0:.0f}s)", file=sys.stderr)

    # 抽样算 PSNR（同尺寸逐像素）
    psnr_txt = []
    if psnr_samples and not a.dry:
        import math
        for src, dst, size in psnr_samples:
            try:
                A = Image.open(src).convert('RGB')
                B = Image.open(dst).convert('RGB')
                if A.size != B.size:
                    B = B.resize(A.size, Image.LANCZOS)
                pa, pb = A.tobytes(), B.tobytes()
                n = min(len(pa), len(pb))
                se = 0
                for k in range(n):
                    d = pa[k] - pb[k]
                    se += d * d
                mse = se / n
                ps = 99.0 if mse == 0 else 10 * math.log10(255.0 * 255.0 / mse)
                psnr_txt.append(f"| `{os.path.basename(src)}` | {size[0]}x{size[1]} | "
                                f"{human(os.path.getsize(src))} | {human(os.path.getsize(dst))} | {ps:.2f} dB |")
                A.close(); B.close()
            except Exception as e:
                psnr_txt.append(f"| `{os.path.basename(src)}` | - | - | - | 计算失败 {e} |")

    saved = tot_in - tot_out
    print(f"[webp] 完成：新生成 {done}，已存在跳过 {skip}，失败 {fail}；"
          f"输入 {human(tot_in)} → 输出 {human(tot_out)}，省 {human(saved)}"
          f"（{(saved/tot_in*100 if tot_in else 0):.1f}%）")
    if psnr_txt:
        print("[webp] PSNR 抽样：")
        for t in psnr_txt:
            print("  " + t)
    if a.report:
        with open(a.report, 'w', encoding='utf-8') as f:
            f.write("# WebP 副本统计\n\n")
            f.write(f"时间：{time.strftime('%Y-%m-%d %H:%M')}　质量 {a.quality}　门槛 ≥{a.min_mb}MB\n\n")
            f.write(f"- 候选 {len(cand)} 张，新生成 {done}，跳过 {skip}，失败 {fail}\n")
            f.write(f"- 合计 {human(tot_in)} → {human(tot_out)}，省 **{human(saved)}**"
                    f"（{(saved/tot_in*100 if tot_in else 0):.1f}%）\n")
            f.write(f"- 输出目录 `{out_root}`（原件未动）\n\n")
            if psnr_txt:
                f.write("| 抽样 | 尺寸 | 原图 | WebP | PSNR |\n|---|---|---:|---:|---:|\n")
                f.write('\n'.join(psnr_txt) + '\n')
        print(f"[webp] 报告 → {a.report}")
    return 0 if fail == 0 else 4


# ---------------------------------------------------------------- index
def label_for(path, w, h):
    """本地启发式标签：来源目录 + 画幅 + 明暗/饱和度，不联网、不猜内容。"""
    from PIL import Image
    im = Image.open(path)
    im.draft('RGB', (64, 64))
    sm = im.convert('RGB').resize((32, 32), Image.BILINEAR)
    px = list(sm.getdata())
    lum = [0.299 * r + 0.587 * g + 0.114 * b for r, g, b in px]
    avg = sum(lum) / len(lum)
    mx = sum(max(p) for p in px) / len(px)
    mn = sum(min(p) for p in px) / len(px)
    sat = 0 if mx == 0 else (mx - mn) / mx
    # 主色
    r = sum(p[0] for p in px) / len(px)
    g = sum(p[1] for p in px) / len(px)
    b = sum(p[2] for p in px) / len(px)
    if r >= g and r >= b:
        hue = '偏红'
    elif g >= r and g >= b:
        hue = '偏绿'
    else:
        hue = '偏蓝'
    tone = '暗' if avg < 70 else ('亮' if avg > 180 else '中等亮度')
    col = '低饱和' if sat < 0.15 else ('高饱和' if sat > 0.5 else '彩色')
    ar = w / h if h else 0
    shape = '竖图' if ar < 0.9 else ('方图' if ar <= 1.1 else ('横图' if ar < 2 else '全景/长条'))
    src = '其它'
    for k, v in (('/DCIM/Camera', '相机原片'), ('/Screenshots', '截屏'), ('/ScreenRecorder', '录屏'),
                 ('/Pictures/LocalDream', '本地出图'), ('/Pictures/douyin', '抖音图文'),
                 ('/Pictures/SRtest', '超分测试'), ('/Pictures/Nightmare', '出图实验'),
                 ('/Pictures/dragImgs', '拖入图'), ('/DCIM/RealSR', '超分结果'),
                 ('/DCIM/captured_media', '抓取媒体'), ('/Download', '下载')):
        if k in path:
            src = v
            break
    im.close()
    return f"{src}·{shape}·{tone}{col}{hue}"


def cmd_index(a):
    files = scan(a.root or DEFAULT_ROOTS)
    imgs = sorted([(p, s, m) for p, s, m in files if kind(p) == 'image'], key=lambda t: t[2], reverse=True)
    if a.limit:
        imgs = imgs[:a.limit]
    from PIL import Image
    Image.MAX_IMAGE_PIXELS = None
    rows, fails = [], 0
    for i in range(0, len(imgs), a.batch):
        for p, s, m in imgs[i:i + a.batch]:
            try:
                im = Image.open(p)
                w, h = im.size
                im.close()
                tag = label_for(p, w, h) if a.tags else ''
                rows.append((p, w, h, m, s, tag))
            except Exception:
                fails += 1
        gc.collect()
        print(f"[index] {min(i+a.batch, len(imgs))}/{len(imgs)}", file=sys.stderr)

    # 顶部导航：按目录/标签汇总，2292 行的表直接翻会瞎
    from collections import Counter
    bydir, bytag, bysize = Counter(), Counter(), Counter()
    nbytes = Counter()
    for p_, w_, h_, m_, s_, tag_ in rows:
        d = os.path.dirname(p_)
        bydir[d] += 1
        nbytes[d] += s_
        bytag[tag_.split('·')[0] if tag_ else '?'] += 1
        bysize['≥2MB' if s_ >= 2 << 20 else ('≥500KB' if s_ >= 500 << 10 else '<500KB')] += 1

    lines = ["# 媒体库索引\n",
             f"生成时间：{time.strftime('%Y-%m-%d %H:%M')}　共 {len(rows)} 张图"
             f"（按修改时间倒序），全程本地计算，未联网。\n",
             "> 标签 = 来源目录 · 画幅 · 明暗/饱和/主色。它是**画面统计**不是语义识别——"
             "本机没有离线视觉模型去认\"这是猫还是山\"，别把标签当内容描述用。\n",
             "## 一、按来源（前 20，按张数）\n",
             "| 目录 | 张数 | 总大小 |", "|---|---:|---:|"]
    for d, c in bydir.most_common(20):
        lines.append(f"| `{d}` | {c} | {human(nbytes[d])} |")
    lines.append("\n## 二、按标签前缀与大小分布\n")
    lines.append("| 来源类别 | 张数 |")
    lines.append("|---|---:|")
    for k, c in bytag.most_common():
        lines.append(f"| {k} | {c} |")
    lines.append("\n| 大小档 | 张数 |")
    lines.append("|---|---:|")
    for k in ('≥2MB', '≥500KB', '<500KB'):
        if bysize[k]:
            lines.append(f"| {k} | {bysize[k]} |")
    lines.append("\n## 三、逐张明细\n")
    lines.append("| 时间 | 尺寸 | 大小 | 标签 | 路径 |")
    lines.append("|---|---|---:|---|---|")
    for p, w, h, mt, s, tag in rows:
        lines.append(f"| {time.strftime('%Y-%m-%d %H:%M', time.localtime(mt))} | {w}x{h} | {human(s)} | {tag} | `{p}` |")
    if fails:
        lines.append(f"\n> 打不开 {fails} 张（HEIC/损坏/非图片后缀）。")
    body = '\n'.join(lines) + '\n'
    if a.out:
        os.makedirs(os.path.dirname(a.out), exist_ok=True)
        with open(a.out, 'w', encoding='utf-8') as f:
            f.write(body)
        print(f"[index] {len(rows)} 行 → {a.out}")
    else:
        print(body)
    return 0


def main():
    ap = argparse.ArgumentParser(description="媒体库整理：盘点/查重/WebP 副本/索引")
    sub = ap.add_subparsers(dest='cmd', required=True)

    def common(p):
        p.add_argument('--root', action='append', help='扫描根，可多次；默认 DCIM/Pictures/Download')
        p.add_argument('--batch', type=int, default=BATCH, help=f'每批文件数（默认 {BATCH}）')

    p1 = sub.add_parser('inventory'); common(p1); p1.add_argument('--out')
    p2 = sub.add_parser('dupes'); common(p2)
    p2.add_argument('--out'); p2.add_argument('--hamming', type=int, default=4); p2.add_argument('--top', type=int, default=200)
    p3 = sub.add_parser('webp'); common(p3)
    p3.add_argument('--min-mb', type=float, default=2.0); p3.add_argument('--quality', type=int, default=82)
    p3.add_argument('--out-root', default='/sdcard/Pictures/_opt'); p3.add_argument('--limit', type=int, default=0)
    p3.add_argument('--dry', action='store_true'); p3.add_argument('--force', action='store_true')
    p3.add_argument('--psnr-n', type=int, default=5); p3.add_argument('--report')
    p4 = sub.add_parser('index'); common(p4)
    p4.add_argument('--out'); p4.add_argument('--limit', type=int, default=0)
    p4.add_argument('--tags', action='store_true', default=True); p4.add_argument('--no-tags', dest='tags', action='store_false')

    a = ap.parse_args()
    if getattr(a, 'batch', BATCH) > BATCH:
        print(f"[warn] batch 被夹到 {BATCH}（内存硬规矩）", file=sys.stderr)
        a.batch = BATCH
    return {'inventory': cmd_inventory, 'dupes': cmd_dupes, 'webp': cmd_webp, 'index': cmd_index}[a.cmd](a)


if __name__ == '__main__':
    sys.exit(main())
