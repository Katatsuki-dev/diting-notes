# 在骁龙 8 Gen 1 的 NPU 上跑通 Qwen3-0.6B（未 root，adb 直跑）

> 设备：Redmi K50 至尊版（SM8475 / Snapdragon 8 Gen 1，Hexagon v69，VTCM 8 MB），Android 15 / HyperOS，**未 root、未刷机**。
> 结论先行：**官方支持列表里没有这颗芯片，但它确实能跑**，速度接近同芯片参考机。
> 实测日期：2026-12-11。

## 一、结果（4 次真出字，全部 rc=0）

| 指标 | 本机实测 | 公开参考机（同芯片） |
|---|---|---|
| 生成速率 | **22.0 – 27.3 tok/s** | 31.3 tok/s |
| 首字延迟 TTFT | **101 – 211 ms** | 107 ms |
| 模型加载 | **5.35 – 6.50 s** | 4.4 s |
| 进程 RSS | 575 – 979 MB | — |
| 峰值瞬时内存（含 HTP 侧上下文） | **约 1.9 – 2.0 GB** | — |
| 温度 | CPU 55–60 °C，机身 35–38 °C，未降频 | — |

**唯一真正的门槛是加载期那 6 秒要吃近 2 GB 内存**（不是进程 RSS，而是 HTP 侧上下文）。
在一台总内存 12 GB、但后台引擎只靠 3 GB 余量活着的手机上，这一段必须加内存闸，否则会把系统里的常驻服务一起拖死。

## 二、最小步骤

1. **准备 QNN/QAIRT 运行时**（Qualcomm AI Runtime，社区包即可），推到设备：
   ```
   adb push qairt /data/local/tmp/qairt
   ```
   确认 `lib/libQnnHtp.so`、`bin/qnn-net-run` 在位。
2. **拿模型产物**：社区仓库 `avisre/snapdragon-npu-llm`（其 `DEVICE_SUPPORT.md` 把 SM8475 列入支持矩阵），下载对应 0.6B 的 QNN 上下文产物（约 900 MB 级）。
3. **推到设备并跑**：
   ```
   adb push <model_dir> /data/local/tmp/npu-llm/
   adb shell "cd /data/local/tmp/npu-llm && LD_LIBRARY_PATH=/data/local/tmp/qairt/lib ./runner -p '用一句话介绍自己'"
   ```
4. **加内存闸**（关键）：起跑前 `MemAvailable ≥ 3200 MB`，跑中每 1–2 秒采样，跌破 1800 MB 立即整组终止。

## 三、踩过的四个坑

1. **`eval_mode` 用错会直接崩**：非 0 模式在某些产物上段错误；用默认 0。
2. **魔数（magic）告警不等于失败**：产物版本与运行时小版本不一致时会告警，但仍能出字 —— 别急着换包。
3. **adb 会吞中文提示词**：`adb shell` 传中文参数可能被 shell 层吃掉，先把 prompt 写进文件，`-f prompt.txt` 或 `printf` 重定向。
4. **不要相信"支持列表"的否定结论**：同一颗芯片在不同 VTCM 配置/驱动版本下表现不同；跑不通时先看 `qnn-platform-validator` 与本机驱动版本，再决定是"版本不匹配"还是"真的不支持"。

## 四、内存闸的实现（可直接抄）

```bash
# 起跑前
avail=$(awk '/MemAvailable/{printf "%d",$2/1024}' /proc/meminfo)
[ "$avail" -ge 3200 ] || { echo "内存不足，退出"; exit 64; }

# 跑中守卫：独立进程组，每秒采样，跌破就整组杀
setsid bash -c 'exec ./runner -p "..."' & PG=$!
while kill -0 $PG 2>/dev/null; do
  cur=$(awk '/MemAvailable/{printf "%d",$2/1024}' /proc/meminfo)
  [ "$cur" -lt 1800 ] && { kill -TERM -$PG; echo "内存跌破 1800MB，已停"; exit 65; }
  sleep 1
done
```

## 五、回滚

```bash
adb shell "rm -rf /data/local/tmp/npu-llm"
rm -rf /sdcard/Download/npu-llm
adb shell "ps -A | grep -Ei 'qnn|llama'"   # 应为空
```

## 六、一句话总结

**"官方说不支持"通常指的是"官方不为这档做适配"，不等于"硬件做不到"。**
但代价是真实的：**加载期 2 GB 瞬时占用**，在没有 root、内存紧张的机器上，必须自己造闸，否则跑一次可能带走一整套常驻服务。
