#!/usr/bin/env bash
# cleaner.sh —— 清理者（白名单模式）
#
# 设计原则（用户 2026-12-11 定的）：
#   **白名单优先**。桌面上装的第三方应用会一直增加，白名单数量却是稳定的；
#   所以默认逻辑不是"列黑名单去杀"，而是"**除白名单之外，第三方后台全部清掉**"。
#   系统应用（pm -3 之外的）一律不碰，除非它在黑名单里被显式点名。
#
# 用法：
#   bash tools/cleaner.sh                 # 白名单模式，清一遍（静默）
#   bash tools/cleaner.sh --quiet         # 同上，无输出（给定时器用）
#   bash tools/cleaner.sh --dry           # 只列清单，不杀
#   bash tools/cleaner.sh --mode black    # 老的黑名单模式（只杀名单里的）
#   bash tools/cleaner.sh --list-white    # 看白名单
#
# 文件：
#   /root/papers/白名单.txt   每行一个包名；# 开头是注释
#   /root/papers/清理名单.txt 黑名单（--mode black 用；白名单模式下作为"额外必杀"）
#   /root/papers/清理节拍.txt 定时器间隔（秒），由门户线程读取
set -uo pipefail
ADB=(adb -s 127.0.0.1:5555 shell)
WHITE=/root/papers/白名单.txt
BLACK=/root/papers/清理名单.txt
MODE=white; DRY=0; QUIET=0
for a in "$@"; do
  case "$a" in
    --dry) DRY=1 ;;
    --quiet) QUIET=1 ;;
    --mode) shift; MODE="${1:-white}" ;;
    --mode=*) MODE="${a#*=}" ;;
    --list-white) sed 's/#.*//' "$WHITE" | grep -v '^$'; exit 0 ;;
  esac
done
say(){ [ "$QUIET" = 1 ] || echo "$@"; }

# 永远不碰的硬白名单（写死在代码里，防止误删文件把系统搞坏）
HARD=" system_server surfaceflinger init zygote adbd sh bash su magisk
 com.android.systemui com.android.phone com.android.settings com.android.bluetooth
 com.android.providers.media.module com.android.providers.contacts com.android.providers.telephony
 com.android.permissioncontroller com.android.shell com.android.externalstorage
 com.miui.securitycenter com.miui.powerkeeper com.miui.home com.miui.contentcatcher
 com.miui.notification com.miui.packageinstaller com.miui.guardprovider com.miui.permcenter
 com.sohu.inputmethod.sogou com.baidu.input com.iflytek.inputmethod com.google.android.inputmethod.latin
 io.github.ccch1mneyyy.dsh_app com.dsh.fileshare com.yg.camshot com.termux
 "

in_list(){ # $1=包名 $2=文件
  [ -f "$2" ] || return 1
  sed 's/#.*//' "$2" | tr -d ' \t\r' | grep -qx "$1"
}

if ! "${ADB[@]}" true >/dev/null 2>&1; then
  adb connect 127.0.0.1:5555 >/dev/null 2>&1 || true
fi

# 当前有进程的第三方包
running=$("${ADB[@]}" "ps -A -o NAME" 2>/dev/null | tr -d '\r' | grep -E '^[a-z]' | sed 's/:.*//' | sort -u)
third=$("${ADB[@]}" "pm list packages -3" 2>/dev/null | tr -d '\r' | sed 's/^package://' | sort -u)

killed=0; kept=0
for pkg in $third; do
  case "$HARD" in *" $pkg "*) continue;; esac
  printf '%s\n' "$running" | grep -qx "$pkg" || continue      # 没在跑就跳过（不打扰）
  if [ "$MODE" = white ]; then
    if in_list "$pkg" "$WHITE"; then kept=$((kept+1)); continue; fi
    if in_list "$pkg" "$BLACK"; then :; fi                    # 黑名单在白名单模式下等价于"必杀"
  else
    in_list "$pkg" "$BLACK" || continue
  fi
  if [ "$DRY" = 1 ]; then say "会杀: $pkg"; else
    "${ADB[@]}" "am force-stop $pkg" >/dev/null 2>&1 && killed=$((killed+1))
  fi
done

# 黑名单里的系统应用（白名单模式也执行，因为它可能不在 pm -3 里）
if [ -f "$BLACK" ]; then
  while read -r pkg; do
    pkg=$(echo "${pkg%%#*}" | tr -d ' \t\r'); [ -z "$pkg" ] && continue
    case "$HARD" in *" $pkg "*) continue;; esac
    printf '%s\n' "$running" | grep -qx "$pkg" || continue
    if [ "$DRY" = 1 ]; then say "会杀(名单): $pkg"; else
      "${ADB[@]}" "am force-stop $pkg" >/dev/null 2>&1 && killed=$((killed+1))
    fi
  done < <(grep -v '^\s*$' "$BLACK")
fi

[ "$QUIET" = 1 ] || echo "清理者[$MODE]：清掉 ${killed} 个，白名单保留 ${kept} 个在跑"
exit 0
