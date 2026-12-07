#!/usr/bin/env bash
# 安装/卸载脚本的回归测试（只依赖 bash，在临时 HOME 里跑，不碰你的真配置）
#
#   bash tests/scripts-test.sh
#
# 盯住的是两件事：
#   1. 标记块平衡时，原位替换 / 移除/ 幂等；
#   2. 标记块不平衡（有 BEGIN 没 END，或 END 在 BEGIN 之前）时，脚本必须跳过该文件、
#      不删掉用户的其余内容，并以非零退出码报告。

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BEGIN="<!-- secret-guard:begin v1 -->"
END="<!-- secret-guard:end -->"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT

pass=0
fail=0
ok() { printf 'PASS %s\n' "$*"; pass=$((pass + 1)); }
no() { printf 'FAIL %s\n' "$*"; fail=$((fail + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1（期望 $3，实际 $2）"; fi; }

# 一次干净的环境：自建的 HOME/agent 目录，避免碰到本机真实配置
setup() {
	HOME_DIR="$ROOT/home-$1"
	mkdir -p "$HOME_DIR/agent"
	AGENTS="$HOME_DIR/agent/AGENTS.md"
}

install_run() { HOME="$HOME_DIR" PI_AGENT_DIR="$HOME_DIR/agent" bash "$HERE/scripts/install.sh" >/dev/null 2>&1; }
uninstall_run() { HOME="$HOME_DIR" PI_AGENT_DIR="$HOME_DIR/agent" bash "$HERE/scripts/uninstall.sh" >/dev/null 2>&1; }
check_run() { HOME="$HOME_DIR" PI_AGENT_DIR="$HOME_DIR/agent" bash "$HERE/scripts/check.sh" >/dev/null 2>&1; }
count() { grep -cF -- "$2" "$1" 2>/dev/null || true; }
# ── 1. 平衡标记：原位替换，幂等，不重复块 ────────────────────────────────
setup balanced
printf 'top\n%s\nold rule\n%s\ntail\n' "$BEGIN" "$END" >"$AGENTS"
install_run
check "平衡标记：结束后退出 0" "$?" "0"
check "平衡标记：只有一个块" "$(count "$AGENTS" "$BEGIN")" "1"
check "平衡标记：旧块内容被替换" "$(count "$AGENTS" 'old rule')" "0"
check "平衡标记：块外内容保留" "$(count "$AGENTS" 'top')" "1"
install_run
check "重复执行仍只有一个块" "$(count "$AGENTS" "$BEGIN")" "1"

# ── 2. 只有 BEGIN：不许吃掉尾部内容，且要报错 ────────────────────────────
setup unbalanced-begin
printf 'top\n%s\nold rule\nMY IMPORTANT NOTE\n' "$BEGIN" >"$AGENTS"
install_run
code=$?
check "缺 END：退出码非零" "$([ "$code" -ne 0 ] && echo nonzero || echo zero)" "nonzero"
check "缺 END：尾部内容存活" "$(count "$AGENTS" 'MY IMPORTANT NOTE')" "1"
check "缺 END：文件未被追加新块" "$(count "$AGENTS" "$BEGIN")" "1"

# ── 3. END 在 BEGIN 之前：同样跳过 ───────────────────────────────────────
setup reversed
printf 'top\n%s\nmiddle\n%s\ntail\n' "$END" "$BEGIN" >"$AGENTS"
install_run
code=$?
check "标记颠倒：退出码非零" "$([ "$code" -ne 0 ] && echo nonzero || echo zero)" "nonzero"
check "标记颠倒：尾部内容存活" "$(count "$AGENTS" 'middle')" "1"

# ── 4. 卸载：平衡时移除干净，不平衡时不动文件 ────────────────────────────
setup uninstall-balanced
printf 'top\n%s\nrule\n%s\nKEEP-TAIL\n' "$BEGIN" "$END" >"$AGENTS"
uninstall_run
check "卸载（平衡）：退出 0" "$?" "0"
check "卸载（平衡）：块已移除" "$(count "$AGENTS" "$BEGIN")" "0"
check "卸载（平衡）：块外内容保留" "$(count "$AGENTS" 'KEEP-TAIL')" "1"

setup uninstall-unbalanced
printf 'top\n%s\nrule\nMY IMPORTANT NOTE\n' "$BEGIN" >"$AGENTS"
uninstall_run
code=$?
check "卸载（缺 END）：退出码非零" "$([ "$code" -ne 0 ] && echo nonzero || echo zero)" "nonzero"
check "卸载（缺 END）：尾部内容存活" "$(count "$AGENTS" 'MY IMPORTANT NOTE')" "1"

# ── 5. CRLF 的指令文件也能被正确识别（Windows 上编辑器常见）─────────────
setup crlf
printf 'top\r\n%s\r\nrule\r\n%s\r\nKEEP-TAIL\r\n' "$BEGIN" "$END" >"$AGENTS"
install_run
check "CRLF：退出 0" "$?" "0"
check "CRLF：只有一个块" "$(count "$AGENTS" "$BEGIN")" "1"
check "CRLF：块外内容保留" "$(count "$AGENTS" "KEEP-TAIL")" "1"
check_run
check "CRLF：check.sh 也认为一致（不会误报）" "$?" "0"

# ── 结果 ─────────────────────────────────────────────────────────────────
printf '\n共 %d 项，失败 %d 项\n' "$((pass + fail))" "$fail"
[ "$fail" -eq 0 ] && echo "结果: 全部通过" && exit 0
echo "结果: 有失败"
exit 1
