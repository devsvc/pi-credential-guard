#!/usr/bin/env bash
# secret-guard 状态检查：判断某台机器上的安装是否与**当前这个包**一致
#
#   bash scripts/check.sh            # 一致则退出码 0，有差异则 1
#   PI_AGENT_DIR=... bash scripts/check.sh
#   SECRET_GUARD_EXTRA_TARGETS="..." bash scripts/check.sh
#
# 用途：包更新后（改了扩展或规约），用它确认"这台机器还要不要重跑 install.sh"。

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AGENT_DIR="${PI_AGENT_DIR:-$HOME/.pi/agent}"
BEGIN="<!-- secret-guard:begin v1 -->"
END="<!-- secret-guard:end -->"

say() { printf '%s\n' "$*"; }
issues=0
problem() { say "  ❌ $*"; issues=$((issues + 1)); }
ok() { say "  ✅ $*"; }

if [ -n "${WSL_DISTRO_NAME:-}" ] || grep -qi microsoft /proc/version 2>/dev/null; then
	say "警告: 当前是 WSL 的 bash，检查的是 Linux 的 home；Windows 上的安装请用 Git Bash 再跑一次。"
fi
say "运行环境: $(uname -s) | HOME=$HOME | agent 目录=$AGENT_DIR"
say "仓库版本: 扩展 $(wc -c <"$HERE/extensions/secret-guard.ts") 字节，规约 $(wc -l <"$HERE/config/global-rules.md") 行"

# 期望的规约块
EXPECTED="$(mktemp)"
trap 'rm -f "$EXPECTED"' EXIT
{ printf '%s\n' "$BEGIN"; cat "$HERE/config/global-rules.md"; printf '%s\n' "$END"; } >"$EXPECTED"

# ── 扩展 ──────────────────────────────────────────────────────────────────
say ""
say "扩展"
EXT="$AGENT_DIR/extensions/secret-guard.ts"
if [ ! -f "$EXT" ]; then
	problem "未安装：$EXT（运行 scripts/install.sh）"
elif [ "$EXT" -ef "$HERE/extensions/secret-guard.ts" ]; then
	ok "已链接到本仓库（同一文件）：$EXT"
elif cmp -s "$HERE/extensions/secret-guard.ts" "$EXT"; then
	ok "与仓库内容一致（副本）：$EXT"
else
	problem "与仓库不同：$EXT（运行 scripts/install.sh 更新，旧文件会自动备份）"
fi

# ── 规约块 ────────────────────────────────────────────────────────────────
say ""
say "规约块"
TARGETS=(
	"$AGENT_DIR/AGENTS.md"
	"$HOME/.codex/AGENTS.md"
	"$HOME/.config/opencode/AGENTS.md"
	"$HOME/.claude/CLAUDE.md"
)
if [ -n "${SECRET_GUARD_EXTRA_TARGETS:-}" ]; then
	# shellcheck disable=SC2206
	TARGETS+=($SECRET_GUARD_EXTRA_TARGETS)
fi
for f in "${TARGETS[@]}"; do
	if [ ! -f "$f" ]; then
		problem "缺失：$f"
		continue
	fi
	if ! grep -qF "$BEGIN" "$f"; then
		if grep -qF "# 全局凭据使用规约" "$f"; then
			problem "旧版无标记规约：$f（删掉那一节后重跑 install.sh 升级）"
		else
			problem "未写入规约：$f"
		fi
		continue
	fi
	ACTUAL="$(mktemp)"
	# 行尾 \r 一律去掉再比较：否则 CRLF 保存过的指令文件会被误报成“块内容与包内不同”
	awk -v b="$BEGIN" -v e="$END" '
		{ line = $0; sub(/\r$/, "", line) }
		line == b { keep = 1 }
		keep { print line }
		line == e { keep = 0 }
	' "$f" >"$ACTUAL"
	if cmp -s "$EXPECTED" "$ACTUAL"; then
		ok "与包内一致：$f"
	else
		problem "块内容与包内不同：$f（重跑 install.sh 会原位替换）"
	fi
	rm -f "$ACTUAL"
done

# ── Claude Code deny 规则 ─────────────────────────────────────────────────
say ""
say "Claude Code deny"
CLAUDE_SETTINGS="$HOME/.claude/settings.json"
if [ ! -f "$CLAUDE_SETTINGS" ]; then
	say "  ℹ️  没有 $CLAUDE_SETTINGS，跳过"
elif ! command -v node >/dev/null 2>&1; then
	say "  ℹ️  没有 node，跳过（可手工比对 config/claude-deny.json）"
else
	node - "$CLAUDE_SETTINGS" "$HERE/config/claude-deny.json" <<'NODE'
const fs = require("node:fs");
const [settingsPath, fragmentPath] = process.argv.slice(2);
const want = JSON.parse(fs.readFileSync(fragmentPath, "utf8")).permissions.deny;
let have = [];
try {
	have = JSON.parse(fs.readFileSync(settingsPath, "utf8")).permissions?.deny ?? [];
} catch (error) {
	console.log(`  ❌ ${settingsPath} 不是合法 JSON：${error.message}`);
	process.exit(1);
}
const missing = want.filter((rule) => !have.includes(rule));
if (missing.length === 0) {
	console.log(`  ✅ 规则齐全（共 ${have.length} 条）`);
	process.exit(0);
}
console.log(`  ❌ 缺 ${missing.length} 条（运行 install.sh 补齐）：${missing.slice(0, 3).join(", ")}${missing.length > 3 ? " …" : ""}`);
process.exit(1);
NODE
	if [ $? -ne 0 ]; then issues=$((issues + 1)); fi
fi

# ── 结果 ──────────────────────────────────────────────────────────────────
say ""
if [ "$issues" -eq 0 ]; then
	say "结论: 与当前包一致，不需要重跑 install.sh。"
	exit 0
fi
say "结论: 有 $issues 处不一致 —— 运行 scripts/install.sh（幂等）即可对齐。"
exit 1
