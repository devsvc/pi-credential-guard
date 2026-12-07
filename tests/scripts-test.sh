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

# ── 6. deny 规则：只删自己加的、无变化不写（发现 14）─────────────────────
setup deny
mkdir -p "$HOME_DIR/.claude"
SETTINGS="$HOME_DIR/.claude/settings.json"
MANIFEST="$HOME_DIR/.claude/.secret-guard-deny.json"
printf '{"permissions":{"deny":["Bash(my own rule)","Read(.env)"]}}\n' >"$SETTINGS"
deny_count() {
	node -e 'const fs=require("fs");const [p,r]=process.argv.slice(1);const s=JSON.parse(fs.readFileSync(p,"utf8"));process.stdout.write(String((s.permissions?.deny??[]).filter((x)=>x===r).length))' "$SETTINGS" "$1"
}
manifest_has() {
	node -e 'const fs=require("fs");const [p,r]=process.argv.slice(1);if(!fs.existsSync(p)){process.stdout.write("missing");process.exit(0)}const m=JSON.parse(fs.readFileSync(p,"utf8"));process.stdout.write((m.deny??[]).includes(r)?"yes":"no")' "$MANIFEST" "$1"
}
backups() {
	local count=0 file
	for file in "$HOME_DIR/.claude/settings.json.bak-"*; do
		[ -e "$file" ] && count=$((count + 1))
	done
	printf '%s\n' "$count"
}

install_run
check "deny：install 退出 0" "$?" "0"
check "deny：清单已写出" "$([ -f "$MANIFEST" ] && echo yes || echo no)" "yes"
check "deny：用户已有的 Read(.env) 不记入清单" "$(manifest_has 'Read(.env)')" "no"
check "deny：本包新增的规则记入清单" "$(manifest_has 'Bash(printenv*)')" "yes"
check "deny：Read(.env) 没有重复" "$(deny_count 'Read(.env)')" "1"
check "deny：用户的其它规则保留" "$(deny_count 'Bash(my own rule)')" "1"

before_backups="$(backups)"
sleep 1
install_run
check "deny：无变化重跑不新增备份" "$(backups)" "$before_backups"

uninstall_run
check "deny：卸载退出 0" "$?" "0"
check "deny：用户原本就有的 Read(.env) 仍在" "$(deny_count 'Read(.env)')" "1"
check "deny：用户自己的规则仍在" "$(deny_count 'Bash(my own rule)')" "1"
check "deny：本包新增的规则已移除" "$(deny_count 'Bash(printenv*)')" "0"
check "deny：清单已清理" "$([ -f "$MANIFEST" ] && echo yes || echo no)" "no"

# 清单缺失：回退到差集，但必须警告
setup deny-fallback
mkdir -p "$HOME_DIR/.claude"
SETTINGS="$HOME_DIR/.claude/settings.json"
MANIFEST="$HOME_DIR/.claude/.secret-guard-deny.json"
printf '{"permissions":{"deny":["Bash(my own rule)","Read(.env)"]}}\n' >"$SETTINGS"
install_run
rm -f "$MANIFEST"
uninstall_err="$(HOME="$HOME_DIR" PI_AGENT_DIR="$HOME_DIR/agent" bash "$HERE/scripts/uninstall.sh" 2>&1 >/dev/null)"
check "deny（无清单）：回退时明确警告" "$(printf '%s' "$uninstall_err" | grep -c 'deny 清单')" "1"
check "deny（无清单）：差集规则被删（旧行为）" "$(deny_count 'Read(.env)')" "0"

# ── 7. --link 装过之后，不带 --link 重装不能因“同一个文件”失败 ──────────
setup relink
EXT="$HOME_DIR/agent/extensions/secret-guard.ts"
HOME="$HOME_DIR" PI_AGENT_DIR="$HOME_DIR/agent" bash "$HERE/scripts/install.sh" --link >/dev/null 2>&1
check "link 安装：退出 0" "$?" "0"
check "link 安装：扩展与仓库是同一文件" "$([ "$EXT" -ef "$HERE/extensions/secret-guard.ts" ] && echo same || echo diff)" "same"
install_run
check "覆盖安装（不带 --link）：退出 0" "$?" "0"
check "覆盖安装：链接没有被拆成副本" "$([ "$EXT" -ef "$HERE/extensions/secret-guard.ts" ] && echo same || echo diff)" "same"
check "覆盖安装：规约也写进去了" "$(count "$AGENTS" "$BEGIN")" "1"

# ── 结果 ─────────────────────────────────────────────────────────────────
printf '\n共 %d 项，失败 %d 项\n' "$((pass + fail))" "$fail"
[ "$fail" -eq 0 ] && echo "结果: 全部通过" && exit 0
echo "结果: 有失败"
exit 1
