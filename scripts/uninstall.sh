#!/usr/bin/env bash
# secret-guard 卸载脚本（只撤掉本包装的东西，不动你其它配置）
#
# 用法：
#   bash scripts/uninstall.sh
#   PI_AGENT_DIR=/path/to/agent-dir bash scripts/uninstall.sh
#   SECRET_GUARD_EXTRA_TARGETS="$HOME/.other/AGENTS.md" bash scripts/uninstall.sh
#
# 做三件事：
#   1. 删除 <agent-dir>/extensions/secret-guard.ts（若有 .bak-* 备份，恢复最新一个）
#   2. 从各 agent 全局指令文件里删除带标记的规约块；文件因此变空则删除该文件
#   3. 从 ~/.claude/settings.json 里精确移除本包写入的 deny 规则（其余配置原样保留）

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AGENT_DIR="${PI_AGENT_DIR:-$HOME/.pi/agent}"
STAMP="$(date +%Y%m%d-%H%M%S)"
BEGIN="<!-- secret-guard:begin v1 -->"
END="<!-- secret-guard:end -->"

say() { printf '%s\n' "$*"; }
warn() { printf '警告: %s\n' "$*" >&2; }

# 标记块的行号：BEGIN 行、END 行（0 表示没有），CRLF 视为同一种行。
marker_lines() {
	awk -v b="$BEGIN" -v e="$END" '
		{ line = $0; sub(/\r$/, "", line) }
		line == b && !b1 { b1 = NR }
		line == e && !e1 { e1 = NR }
		END { printf "%d %d\n", b1 + 0, e1 + 0 }
	' "$1"
}

# 标记块能否安全移除：两端都在，且 END 在 BEGIN 之后——否则会把文件尾当成我们的块删掉。
block_removable() {
	read -r b_line e_line <<<"$(marker_lines "$1")"
	[ "$b_line" -gt 0 ] && [ "$e_line" -gt 0 ] && [ "$e_line" -ge "$b_line" ]
}

SKIPPED=0

# ── 运行时自检：WSL 的 $HOME 与 Windows agent 读的不是同一地方 ──
if [ -n "${WSL_DISTRO_NAME:-}" ] || grep -qi microsoft /proc/version 2>/dev/null; then
	warn "当前是 WSL 的 bash（不是 Git Bash/MSYS）；若当初是装到 Windows 的 home，这里什么也找不到。"
	warn "正确做法：& \"C:\\Program Files\\Git\\bin\\bash.exe\" \"<本包>\\scripts\\uninstall.sh\""
	if [ "${SECRET_GUARD_ALLOW_WSL:-0}" != "1" ]; then
		warn "已中止。确实要从 WSL 里卸载请设 SECRET_GUARD_ALLOW_WSL=1"
		exit 1
	fi
fi
say "运行环境: $(uname -s) | HOME=$HOME | agent 目录=$AGENT_DIR"

say "本包只删除带标记的内容；没有标记的旧版规约请手工处理（见 README「卸载」）。"

# ── 1. 扩展 ────────────────────────────────────────────────────────────────
TARGET="$AGENT_DIR/extensions/secret-guard.ts"
if [ -f "$TARGET" ]; then
	rm -f "$TARGET"
	say "🗑  已删除扩展: $TARGET"
	# 恢复最近一次安装前的备份（如果存在）
	LATEST_BAK="$(ls -1t "$TARGET".bak-* 2>/dev/null | head -1 || true)"
	if [ -n "$LATEST_BAK" ]; then
		cp "$LATEST_BAK" "$TARGET"
		say "↩️  已恢复备份: $(basename "$LATEST_BAK") → secret-guard.ts"
	fi
else
	say "ℹ️  扩展不存在，跳过: $TARGET"
fi

# ── 2. 规约块 ──────────────────────────────────────────────────────────────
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
	[ -f "$f" ] || continue
	if ! grep -qF "$BEGIN" "$f"; then
		if grep -qF "# 全局凭据使用规约" "$f"; then
			warn "$f 里有不带标记的旧版规约，未自动删除"
		fi
		continue
	fi
	if ! block_removable "$f"; then
		warn "$f 里有开始标记但结束标记缺失或顺序颠倒，已跳过、未改动该文件（避免误删你的内容）"
		SKIPPED=$((SKIPPED + 1))
		continue
	fi
	TMP="$(mktemp)"
	awk -v b="$BEGIN" -v e="$END" '
		{ line = $0; sub(/\r$/, "", line) }
		line == b { skip = 1; next }
		line == e { skip = 0; next }
		!skip { print }
	' "$f" >"$TMP"
	mv "$TMP" "$f"
	# 只剩空白就删掉文件，避免留下空壳
	if ! grep -q '[^[:space:]]' "$f"; then
		rm -f "$f"
		say "🗑  已删除空文件: $f"
	else
		say "🗑  已移除规约块: $f"
	fi
done

if [ "$SKIPPED" -gt 0 ]; then
	warn "有 $SKIPPED 个指令文件因标记不平衡被跳过（未移除规约）；修复标记后重跑本脚本即可"
	exit 1
fi

# ── 3. Claude Code deny 规则 ──────────────────────────────────────────────
# 只删清单里记录的、当初确实是本包加进去的规则；清单缺失时回退到“与片段取差集”并警告。
CLAUDE_SETTINGS="$HOME/.claude/settings.json"
CLAUDE_MANIFEST="$HOME/.claude/.secret-guard-deny.json"
if [ -f "$CLAUDE_SETTINGS" ] && command -v node >/dev/null 2>&1; then
	node - "$CLAUDE_SETTINGS" "$CLAUDE_MANIFEST" "$HERE/config/claude-deny.json" "$STAMP" <<'NODE'
const fs = require("node:fs");
const [settingsPath, manifestPath, fragmentPath, stamp] = process.argv.slice(2);
const fragment = JSON.parse(fs.readFileSync(fragmentPath, "utf8"));
const raw = fs.readFileSync(settingsPath, "utf8");
let settings;
try {
	settings = JSON.parse(raw);
} catch (error) {
	console.error(`警告: ${settingsPath} 不是合法 JSON，未修改（${error.message}）`);
	process.exit(0);
}

let ours = null;
if (fs.existsSync(manifestPath)) {
	try {
		const parsed = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
		if (Array.isArray(parsed.deny)) ours = new Set(parsed.deny.filter((rule) => typeof rule === "string"));
	} catch {
		/* 清单坏了，走下面的回退分支 */
	}
}
if (!ours) {
	ours = new Set(fragment.permissions.deny);
	console.error(
		"警告: 没找到 deny 清单（.secret-guard-deny.json），回退为与 config/claude-deny.json 取差集；" +
			"若其中有你自己写的同名规则，它们也会被删掉，请事后检查",
	);
}

const deny = Array.isArray(settings.permissions?.deny) ? settings.permissions.deny : [];
const kept = deny.filter((rule) => !ours.has(rule));
const removed = deny.length - kept.length;
if (removed === 0) {
	if (fs.existsSync(manifestPath)) fs.rmSync(manifestPath);
	console.log("ℹ️  Claude Code deny: 没有本包写入的规则，跳过");
	process.exit(0);
}
fs.writeFileSync(`${settingsPath}.bak-${stamp}`, `${raw}\n`);
settings.permissions.deny = kept;
fs.writeFileSync(settingsPath, `${JSON.stringify(settings, null, 2)}\n`);
fs.rmSync(manifestPath, { force: true });
console.log(`🗑  Claude Code deny: 移除 ${removed} 条，剩余 ${kept.length} 条`);
NODE
else
	say "ℹ️  未发现 $CLAUDE_SETTINGS 或没有 node，跳过 deny 规则清理"
fi

cat <<'DONE'

────────────────────────────────────────────
卸载完成。记得重启 pi / ThinkRail 等 agent，扩展才会从进程里消失。
带 .bak-<时间戳> 的备份没有被删除，确认无误后可自行清理。
────────────────────────────────────────────
DONE
