#!/usr/bin/env bash
# secret-guard 安装脚本（幂等，可重复执行；重复执行是"替换"而不是"追加"）
#
# 用法：
#   bash scripts/install.sh
#   bash scripts/install.sh --link                       # 安装副本做成指向仓库的链接（开发用）
#   PI_AGENT_DIR=/path/to/agent-dir bash scripts/install.sh
#   SECRET_GUARD_EXTRA_TARGETS="$HOME/.other/AGENTS.md" bash scripts/install.sh
#
# 做三件事：
#   1. 扩展 → <agent-dir>/extensions/secret-guard.ts（已有不同版本先备份）
#      --link 时改为软链接（无权限则硬链接），改仓库即生效，不用重跑
#   2. 规约 → 各 agent 的全局指令文件，写入带标记的块，重复执行只替换该块
#   3. deny → 合并进 ~/.claude/settings.json（保留已有配置、自动去重、改前备份）
#
# 卸载：bash scripts/uninstall.sh

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AGENT_DIR="${PI_AGENT_DIR:-$HOME/.pi/agent}"
STAMP="$(date +%Y%m%d-%H%M%S)"
BEGIN="<!-- secret-guard:begin v1 -->"
END="<!-- secret-guard:end -->"

say() { printf '%s\n' "$*"; }
warn() { printf '警告: %s\n' "$*" >&2; }

# 标记块的行号：BEGIN 行、END 行（0 表示没有）。CRLF 当成同一种行处理，
# 否则在 Windows 上编辑过的指令文件会被误判成“没有标记”。
marker_lines() {
	awk -v b="$BEGIN" -v e="$END" '
		{ line = $0; sub(/\r$/, "", line) }
		line == b && !b1 { b1 = NR }
		line == e && !e1 { e1 = NR }
		END { printf "%d %d\n", b1 + 0, e1 + 0 }
	' "$1"
}

# 标记块能否安全原地替换：两端都在，且 END 在 BEGIN 之后。
# 只看 BEGIN 就动手（并删到文件尾）会让“有 BEGIN 没 END”的用户文件丢掉后半截。
block_replaceable() {
	read -r b_line e_line <<<"$(marker_lines "$1")"
	[ "$b_line" -gt 0 ] && [ "$e_line" -gt 0 ] && [ "$e_line" -ge "$b_line" ]
}

SKIPPED=0

# ── 运行时自检：Windows 上的 bash 可能是 WSL 而不是 Git Bash ──────────────
# WSL 的 $HOME 是 /home/<user>，装进去的文件 Windows 上的 agent 读不到。
if [ -n "${WSL_DISTRO_NAME:-}" ] || grep -qi microsoft /proc/version 2>/dev/null; then
	warn "当前是 WSL 的 bash（不是 Git Bash/MSYS），把文件写到 /home/<user> 下 Windows 上的 agent 读不到。"
	warn "正确做法：在 PowerShell 里执行"
	warn '  & "C:\Program Files\Git\bin\bash.exe" "<本包>\scripts\install.sh"'
	warn "或者显式指定 Windows 的 home：HOME=/mnt/c/Users/<你> bash scripts/install.sh"
	if [ "${SECRET_GUARD_ALLOW_WSL:-0}" != "1" ]; then
		warn "已中止。确实要装在 WSL 里请设 SECRET_GUARD_ALLOW_WSL=1"
		exit 1
	fi
	warn "已按 SECRET_GUARD_ALLOW_WSL=1 继续，目标目录：$AGENT_DIR"
fi
say "运行环境: $(uname -s) | HOME=$HOME | agent 目录=$AGENT_DIR"

# 规约块：配置文件本体 + 首尾标记，标记让"重复安装"变成"替换"
BLOCK="$(mktemp)"
trap 'rm -f "$BLOCK"' EXIT
{ printf '%s\n' "$BEGIN"; cat "$HERE/config/global-rules.md"; printf '%s\n' "$END"; } >"$BLOCK"

# 默认目标：各 agent 的全局指令文件（文件不存在会自动创建）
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

# ── 1. 扩展 ────────────────────────────────────────────────────────────────
mkdir -p "$AGENT_DIR/extensions"
TARGET="$AGENT_DIR/extensions/secret-guard.ts"
SOURCE="$HERE/extensions/secret-guard.ts"

# --link：把安装副本做成指向仓库的链接（开发时用，改仓库即生效）
LINK_MODE=0
case " ${SECRET_GUARD_LINK:-} ${*:-} " in
	*" --link "* | *" 1 "*) LINK_MODE=1 ;;
esac

if [ "$LINK_MODE" = "1" ]; then
	# 已有链接且指向同一个源，直接跳过
	if [ -e "$TARGET" ] && [ "$TARGET" -ef "$SOURCE" ]; then
		if [ -L "$TARGET" ] || [ "$(ls -i "$TARGET" 2>/dev/null | cut -d' ' -f1)" = "$(ls -i "$SOURCE" 2>/dev/null | cut -d' ' -f1)" ]; then
			say "✅ 扩展已链向仓库（未变）: $TARGET -> $SOURCE"
		else
			say "✅ 扩展: $TARGET"
		fi
		LINK_DONE=1
	fi
	if [ "${LINK_DONE:-0}" != "1" ]; then
		# 备份旧的实物文件（内容已相同的副本不必再备份；链接本身不备份）
		if [ -f "$TARGET" ] && [ ! -L "$TARGET" ] && ! cmp -s "$SOURCE" "$TARGET"; then
			cp "$TARGET" "$TARGET.bak-$STAMP"
			say "ℹ️  旧副本已备份为 $(basename "$TARGET").bak-$STAMP"
		fi
		rm -f "$TARGET"
		# 注意：MSYS/Git Bash 的 `ln -s` 在无权限时不会报错，而是**复制一份**。
		# 所以不能只看返回值，必须用 `-ef`（同一个文件）确认链接真的建成了。
		LINK_KIND=""
		if ln -s "$SOURCE" "$TARGET" 2>/dev/null && [ "$TARGET" -ef "$SOURCE" ]; then
			LINK_KIND="软链接"
		else
			rm -f "$TARGET"
			if ln "$SOURCE" "$TARGET" 2>/dev/null && [ "$TARGET" -ef "$SOURCE" ]; then
				LINK_KIND="硬链接"
			fi
		fi
		if [ -n "$LINK_KIND" ]; then
			say "✅ 扩展（$LINK_KIND，改仓库即生效）: $TARGET -> $SOURCE"
		else
			rm -f "$TARGET"
			warn "创建链接失败，改为复制（改仓库后需重跑本脚本）"
			cp "$SOURCE" "$TARGET"
			say "✅ 扩展: $TARGET"
		fi
	fi
else
	if [ "$TARGET" -ef "$SOURCE" ]; then
		# 之前用 --link 装过：目标就是仓库里的同一个文件，再 cp 会被 cp 拒绝（"same file"）
		# 并以非零退出码把整个安装脚本带走。这里直接跳过，链接保持不动。
		say "✅ 扩展已是本仓库的同一文件（链接），跳过复制: $TARGET"
	else
		if [ -f "$TARGET" ] && ! cmp -s "$SOURCE" "$TARGET"; then
			cp "$TARGET" "$TARGET.bak-$STAMP"
			warn "已存在不同的 secret-guard.ts，旧文件备份为 $(basename "$TARGET").bak-$STAMP"
		fi
		cp "$SOURCE" "$TARGET"
		say "✅ 扩展: $TARGET"
	fi
fi

# ── 2. 规约块 ──────────────────────────────────────────────────────────────
for f in "${TARGETS[@]}"; do
	mkdir -p "$(dirname "$f")"
	if [ -f "$f" ] && grep -qF "$BEGIN" "$f"; then
		if ! block_replaceable "$f"; then
			warn "$f 里有开始标记但结束标记缺失或顺序颠倒，已跳过、未改动该文件；把两个标记补全后重跑本脚本"
			SKIPPED=$((SKIPPED + 1))
			continue
		fi
		# 替换已有的块（升级路径）：删除 BEGIN..END 之间的内容再插入新块
		TMP="$(mktemp)"
		awk -v b="$BEGIN" -v e="$END" -v blk="$BLOCK" '
			{ line = $0; sub(/\r$/, "", line) }
			line == b { while ((getline blkLine < blk) > 0) print blkLine; skip = 1; next }
			line == e { skip = 0; next }
			!skip { print }
		' "$f" >"$TMP"
		mv "$TMP" "$f"
		say "↻ 规约块已更新: $f"
	elif [ -f "$f" ] && grep -qF "# 全局凭据使用规约" "$f"; then
		# 旧版安装（无标记）—— 不重复写入，交给用户决定
		warn "$f 里有不带标记的旧规约，已跳过；删掉那一节后重跑可升级为带标记版本"
	else
		if [ -f "$f" ] && [ -s "$f" ]; then printf '\n' >>"$f"; fi
		cat "$BLOCK" >>"$f"
		say "✅ 规约已写入: $f"
	fi
done

if [ "$SKIPPED" -gt 0 ]; then
	warn "有 $SKIPPED 个指令文件因标记不平衡被跳过（未写入规约）；修复标记后重跑本脚本即可"
	exit 1
fi

# ── 3. Claude Code deny 规则（合并）───────────────────────────────────────
# 清单文件记录“本包到底往 deny 里加过哪些规则”，卸载时只删这些：
# 否则用户自己写的 Read(.env) 会被当成本包的规则一起删掉。
CLAUDE_SETTINGS="$HOME/.claude/settings.json"
CLAUDE_MANIFEST="$HOME/.claude/.secret-guard-deny.json"
if [ ! -d "$HOME/.claude" ]; then
	say "ℹ️  未发现 ~/.claude，跳过 Claude Code deny 规则"
elif ! command -v node >/dev/null 2>&1; then
	warn "没有 node，跳过 deny 规则合并；可手动把 config/claude-deny.json 合进 $CLAUDE_SETTINGS"
else
	node - "$CLAUDE_SETTINGS" "$CLAUDE_MANIFEST" "$HERE/config/claude-deny.json" "$STAMP" <<'NODE'
const fs = require("node:fs");
const { dirname } = require("node:path");
const [settingsPath, manifestPath, fragmentPath, stamp] = process.argv.slice(2);
const fragment = JSON.parse(fs.readFileSync(fragmentPath, "utf8"));
let settings = {};
let raw = "";
if (fs.existsSync(settingsPath)) {
	raw = fs.readFileSync(settingsPath, "utf8").trim();
	if (raw) {
		try {
			settings = JSON.parse(raw);
		} catch (error) {
			console.error(`警告: ${settingsPath} 不是合法 JSON，未修改（${error.message}）`);
			process.exit(0);
		}
	}
}
/* 之前装过就沿用旧清单，避免把历史新增的规则“忘”成用户的 */
let manifest = { version: 1, deny: [] };
if (fs.existsSync(manifestPath)) {
	try {
		const parsed = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
		if (Array.isArray(parsed.deny)) manifest.deny = parsed.deny.filter((rule) => typeof rule === "string");
	} catch {
		/* 清单坏了就当没有，下面按本包的片段重建 */
	}
}
settings.permissions = settings.permissions ?? {};
const deny = Array.isArray(settings.permissions.deny) ? settings.permissions.deny : [];
const missing = fragment.permissions.deny.filter((rule) => !deny.includes(rule));
const nextDeny = [...deny, ...missing];
const nextManifest = [...new Set([...manifest.deny, ...missing])];
const manifestSame =
	nextManifest.length === manifest.deny.length && nextManifest.every((rule, index) => rule === manifest.deny[index]);
const settingsSame = missing.length === 0 && nextDeny.length === deny.length;

if (settingsSame) {
	if (!manifestSame || !fs.existsSync(manifestPath)) {
		fs.writeFileSync(manifestPath, `${JSON.stringify({ version: 1, deny: nextManifest }, null, 2)}\n`);
	}
	console.log(`ℹ️  Claude Code deny: 已是最新（共 ${deny.length} 条），未改动 ${settingsPath}`);
	process.exit(0);
}

if (raw) fs.writeFileSync(`${settingsPath}.bak-${stamp}`, `${raw}\n`);
settings.permissions.deny = nextDeny;
fs.mkdirSync(dirname(settingsPath), { recursive: true });
fs.writeFileSync(settingsPath, `${JSON.stringify(settings, null, 2)}\n`);
fs.writeFileSync(manifestPath, `${JSON.stringify({ version: 1, deny: nextManifest }, null, 2)}\n`);
console.log(`✅ Claude Code deny: 新增 ${missing.length} 条，共 ${nextDeny.length} 条（清单记录 ${nextManifest.length} 条）`);
NODE
fi

# ── 4. 后续步骤 ────────────────────────────────────────────────────────────
cat <<'DONE'

────────────────────────────────────────────
安装完成。接下来必须手工做的：

1) 重启 pi / ThinkRail / Codex / opencode（扩展只在进程启动时加载），
   新会话里执行 /secret-guard，确认它是"生效中"并报出凭据值数量。
2) 自检（不依赖任何项目，自己造临时 fixture）：
   node --experimental-strip-types <本包>/tests/self-test.ts
3) 各项目自己准备 .env；扩展会在"当前目录向上 3 层"内查找 .env。
4) 已泄露过的凭据不会因为装了护栏变安全 —— 该轮换的仍然要轮换。
5) Windows 上确认刚才是 Git Bash 而不是 WSL：输出的路径应是 /c/Users/... 而不是 /mnt/c/...
────────────────────────────────────────────
DONE
