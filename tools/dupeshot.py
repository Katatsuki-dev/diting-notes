#!/usr/bin/env python3
"""dupeshot.py —— 一键查「同一模型多格式并存」与字节级重复的大文件。

为什么需要它：手机里同一个底模常有 .safetensors(源) / _qnn2.28_8gen1.zip(NPU 部署) /
npuforge 的 mnn 包 三份并存，靠肉眼分不出谁是谁的副本。本脚本按
「名字 + 大小 (+ 可选 md5)」分组，把同模型不同格式的放一组，给出可删候选。

用法:
  python3 tools/dupeshot.py                       # 扫 /sdcard/Download，>=200MB
  python3 tools/dupeshot.py --root /sdcard/Download --root /root/models
  python3 tools/dupeshot.py --min-mb 50 --md5     # 小文件也看，并算 md5（慢）
  python3 tools/dupeshot.py --json > /tmp/dupes.json
  python3 tools/dupeshot.py --delete-list /tmp/del.sh   # 只生成 rm 清单，不执行

判定口径（写进输出，别自己脑补）:
  EXACT   同大小 + 同 md5            → 真副本，删哪份都行
  SAMESIZE 同大小、未算 md5          → 疑似副本，加 --md5 再确认
  FORMAT  同模型名、不同格式/量化     → 同模型多格式并存，保留能直接部署的那份
  UNIQUE  只有一份                   → 不动

退出码: 0 正常 / 2 参数错 / 3 无命中（没有任何 ≥2 份的分组）
"""
import argparse
import hashlib
import json
import os
import re
import sys

MODEL_EXT = {'.safetensors', '.ckpt', '.bin', '.gguf', '.onnx', '.mnn', '.pth',
             '.zip', '.tar', '.gz', '.7z', '.apk', '.pt', '.tflite', '.qnn', '.dlc'}
FORMAT_TOKENS = [
    'fp16', 'fp32', 'bf16', 'int8', 'int4', 'w8a16', 'w4a16', 'w8a8',
    'qnn', 'qnn2', 'qnn228', 'qnn2280', '2.28', '2.28.0',
    '8gen1', '8gen2', '8gen3', '8gen4', '8g1', '8g2', '8g3',
    'q4km', 'q4k', 'q5km', 'q8', 'mnn', 'onnx', 'gguf',
    'sdxl', 'sd15', 'sd21', 'sd3', '512', '768', '1024',
    'quant', 'quantized', 'fixed', 'w8', 'w4', 'npu', 'gpu', 'cpu',
]
ALIASES = [
    ('majicmixrealisticv', 'majicmixv'),
    ('majicmixrealistic', 'majicmix'),
    ('realsr', 'realsr'),
]

sys.setrecursionlimit(4000)


def human(n):
    for u in ('B', 'K', 'M', 'G', 'T'):
        if n < 1024 or u == 'T':
            return f'{n:.0f}{u}' if u in 'BKM' else f'{n:.1f}{u}'
        n /= 1024.0
    return f'{n:.1f}T'


SMALL_MARKERS = {'q4', 'q5', 'q6', 'q8', 'int8', 'int4', 'fp16', 'fp32', 'bf16', 'fp8', 'w8', 'w4'}
MARKERS = [t for t in FORMAT_TOKENS if len(t) >= 3] + sorted(SMALL_MARKERS)
MARKERS.sort(key=len, reverse=True)
# 出现在名字开头也算模型名一部分的（sd15 = Stable Diffusion 1.5 这类）
NAME_PREFIX_OK = {'sd15', 'sd21', 'sd3', 'sdxl'}


def _is_marker(tok):
    if not tok:
        return False
    for m in MARKERS:
        if tok == m or tok.startswith(m):
            return True
    return False


def model_key(path):
    """把「名字 + 格式标记」归一成一个可比较的模型键。

    做法：先按分隔符切词，遇到第一个格式标记词就截断（后面都是格式/量化/芯片代号），
    再对无分隔符的长名字反复剥掉结尾的格式标记，最后套别名表。
    """
    base = os.path.basename(path).lower()
    for e in MODEL_EXT:
        if base.endswith(e):
            base = base[: -len(e)]
            break
    toks = [t for t in re.split(r'[^a-z0-9.]+', base) if t]
    for i, t in enumerate(toks):
        if _is_marker(t) and not (i == 0 and t in NAME_PREFIX_OK):
            if i > 0:
                toks = toks[:i]
            break
    key = ''.join(toks).replace('.', '')
    changed = True
    while changed:
        changed = False
        for m in MARKERS:
            if key.endswith(m) and len(key) > len(m) and key[: -len(m)] not in NAME_PREFIX_OK:
                key = key[: -len(m)]
                changed = True
    for a, b in ALIASES:
        if key.startswith(a):
            key = b + key[len(a):]
    return key or os.path.basename(path).lower()


def head_hash(path, span=8 << 20):
    """只算前 8MB 的 sha256 当指纹，大文件也秒回。"""
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        h.update(f.read(span))
    return h.hexdigest()


def full_md5(path):
    h = hashlib.md5()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(8 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def walk(roots, min_bytes):
    out = []
    seen = set()
    for root in roots:
        if not os.path.isdir(root):
            continue
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames if d not in ('.thumbs', '.git')]
            for fn in filenames:
                p = os.path.join(dirpath, fn)
                try:
                    st = os.stat(p)
                except OSError:
                    continue
                if st.st_size < min_bytes:
                    continue
                ext = os.path.splitext(fn)[1].lower()
                if ext and ext not in MODEL_EXT:
                    continue
                rp = os.path.realpath(p)
                if rp in seen:
                    continue
                seen.add(rp)
                out.append({'path': p, 'size': st.st_size, 'mtime': int(st.st_mtime)})
    return out


def main():
    ap = argparse.ArgumentParser(description='查同模型多格式与重复大文件')
    ap.add_argument('--root', action='append', default=None, help='扫描根，可多次给（默认 /sdcard/Download）')
    ap.add_argument('--min-mb', type=float, default=200.0, help='最小体积 MB（默认 200）')
    ap.add_argument('--md5', action='store_true', help='算全量 md5 确认字节一致（慢，只对同大小组算）')
    ap.add_argument('--json', action='store_true', help='输出 JSON')
    ap.add_argument('--delete-list', metavar='FILE', help='把「可删候选」的 rm -f 行写进 FILE（不执行）')
    a = ap.parse_args()

    roots = a.root or ['/sdcard/Download']
    files = walk(roots, int(a.min_mb * 1024 * 1024))
    if not files:
        print(f'扫描 {roots}：没有 ≥{a.min_mb}MB 的模型类文件', file=sys.stderr)
        return 3

    # 组：同模型键；同时按大小索引找同大小。
    by_key, by_size = {}, {}
    for f in files:
        f['key'] = model_key(f['path'])
        by_key.setdefault(f['key'], []).append(f)
        by_size.setdefault(f['size'], []).append(f)

    for f in files:
        f['verdict'] = 'UNIQUE'
        f['dup_with'] = []

    # FORMAT 组
    for key, group in by_key.items():
        if len(group) < 2:
            continue
        for f in group:
            f['verdict'] = 'FORMAT'
            f['dup_with'] = [g['path'] for g in group if g is not f]

    # 同大小：先标 SAMESIZE，md5 后可升级为 EXACT
    for size, group in by_size.items():
        if len(group) < 2:
            continue
        if a.md5:
            hashes = {}
            for f in group:
                try:
                    hashes[f['path']] = full_md5(f['path'])
                except OSError:
                    hashes[f['path']] = 'ERR'
                f['md5'] = hashes[f['path']]
            for f in group:
                if list(hashes.values()).count(hashes[f['path']]) > 1 and hashes[f['path']] != 'ERR':
                    f['verdict'] = 'EXACT'
                    f['dup_with'] = [g['path'] for g in group
                                     if g is not f and hashes[g['path']] == hashes[f['path']]]
        else:
            for f in group:
                if f['verdict'] == 'UNIQUE':
                    f['verdict'] = 'SAMESIZE'
                    f['dup_with'] = [g['path'] for g in group if g is not f]

    groups = [(k, g) for k, g in by_key.items() if len(g) > 1]
    dup_pairs = sum(1 for f in files if f['verdict'] in ('EXACT', 'SAMESIZE'))
    wasted = 0
    for f in files:
        if f['verdict'] in ('EXACT', 'SAMESIZE'):
            wasted += f['size']  # 除了留一份，其余可回收

    if a.json:
        print(json.dumps({'roots': roots, 'min_mb': a.min_mb, 'files': files,
                          'groups': {k: [x['path'] for x in v] for k, v in by_key.items() if len(v) > 1}},
                         ensure_ascii=False, indent=1))
    else:
        print(f'扫描根: {", ".join(roots)}   阈值: ≥{a.min_mb:.0f}MB   命中 {len(files)} 个文件\n')
        if groups:
            print('== 同模型多格式并存 ==')
            for key, group in sorted(groups, key=lambda kv: -sum(x['size'] for x in kv[1])):
                print(f'[{key}]  共 {len(group)} 份，合计 {human(sum(x["size"] for x in group))}')
                for f in sorted(group, key=lambda x: -x['size']):
                    print(f'    {human(f["size"]):>8}  {f["path"]}')
                print()
        else:
            print('== 同模型多格式并存 ==  无\n')
        exact = [f for f in files if f['verdict'] in ('EXACT', 'SAMESIZE')]
        if exact:
            print('== 同大小（疑似字节级重复，--md5 可确认）==')
            for f in exact:
                print(f'    {human(f["size"]):>8}  [{f["verdict"]}]  {f["path"]}')
                for d in f['dup_with']:
                    print(f'              ↳ 与 {d} 同大小')
            print()
        print('== 汇总 ==')
        print(f'  文件 {len(files)} 个，共 {human(sum(f["size"] for f in files))}')
        print(f'  同模型分组 {len(groups)} 组；同大小/重复 {len(exact)} 个，至少可回收 {human(wasted)}')
        for f in files:
            if f['verdict'] == 'UNIQUE':
                print(f'  UNIQUE  {human(f["size"]):>8}  {f["path"]}')

    if a.delete_list:
        cands = [f for f in files if f['verdict'] in ('EXACT', 'SAMESIZE')]
        # 每个同大小组只保留第一个，其余列删
        keep = set()
        lines = []
        for f in cands:
            if f['size'] in keep:
                lines.append(f"rm -f '{f['path']}'")
            else:
                keep.add(f['size'])
        with open(a.delete_list, 'w', encoding='utf-8') as fh:
            fh.write('#!/bin/sh\n# 由 dupeshot.py 生成，逐条核对后再执行\n')
            fh.write('\n'.join(lines) + ('\n' if lines else '# 无字节级重复\n'))
        os.chmod(a.delete_list, 0o755)
        print(f'\n删除清单已写 {a.delete_list}（{len(lines)} 条，未执行）')

    return 0 if groups else 3


if __name__ == '__main__':
    sys.exit(main())
