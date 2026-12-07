/**
 * secret-guard — 阻止本地凭据（.env / .session / auth.json …）进入对话上下文
 *
 * 背景：模型为了“知道有哪些配置项”直接 cat .env，把密码打进上下文，又把它抄进了临时脚本。
 * 这类错误靠自觉不成立，所以用两道机器护栏：
 *
 *   1. tool_call  —— 拦在发生之前
 *      · 参数里出现 .env 或系统环境变量中的凭据明文（把密码抄进命令 / 写进文件）
 *      · read 直接读凭据文件（.env / .session / auth.json / ~/.ssh/id_* / /proc/<pid>/environ …）
 *      · bash 用 cat/head/base64 之类把凭据文件整份打出来（.env* / .env.production 同样算）
 *      · bash 把整个环境整份打出来（env / printenv / set / Get-ChildItem Env: …）
 *      · bash 把已知凭据变量重定向 / tee 到文件（把值落盘）
 *
 *      路径类与命令类这四条不依赖“知道值”，所以即使一个凭据值都没加载到也照常生效；
 *      只有“明文入参”与下面的输出脱敏需要知道值。
 *
 *   2. tool_result —— 兜住所有没想到的路径
 *      把凭据值从任何工具输出里替换成 ***（git log -p、cat 日志、异常栈……）
 *
 * 凭据来源有两处：项目及上级目录的 .env，以及 pi 进程自己的 process.env。
 * 只把“像凭据的键”当凭据：
 *   · .env   ：键名含 pass/pwd/secret/token/key/credential/private/auth
 *   · 环境变量：键名里凭据词必须是一个完整段（ZENTAO_PASSWORD ✓，PWD/SSH_AUTH_SOCK ✗）
 * 路径型的值（/tmp/… 、C:\…）不当凭据，否则正常输出会被打得满目疮痍。
 * 示例/模板类 .env（.env.example / .env.sample / .env.template / .env.dist）只有键名：读写放行，打印仍拦。
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { existsSync, readFileSync, statSync } from "node:fs";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";

/** 视为凭据文件的文件名（大小写不敏感） */
const SECRET_FILE_PATTERNS = [
	/^\.env(\..+)?$/i,
	/^\.session$/i,
	/^auth\.json$/i,
	/^id_(rsa|dsa|ecdsa|ed25519)$/i,
	/\.(pem|key|p12|pfx|jks|keystore)$/i,
	/^\.netrc$/i,
	/^\.npmrc$/i,
	/^\.pypirc$/i,
	/^\.git-credentials$/i,
	/^credentials$/i,
];

/**
 * 单个词是否“会把文件整份吐出来”的命令。
 * 是否真的打出了凭据文件由 looksLikeDumpOfSecretFile() 按“同一个命令片段里的操作数”判断，
 * 单看命令里出现过 head/cat 就拦会把 `git status | head -20` 也拦住。
 */
const DUMP_COMMAND_WORD = /^(cat|bat|batcat|less|more|head|tail|strings|xxd|od|base64|nl|dd|tac|type|get-content)$/i;

/**
 * 示例/模板类 .env 按约定只有键名、没有值：读写放行。
 * 打印（cat/head…）仍按凭据文件处理，保持“不打印 env 文件”这条边界单一。
 */
const SAFE_ENV_NAME = /^\.env\.(example|sample|template|dist)$/i;

/** 命令分段：; && || | 换行 都算新的一句（引号/heredoc 里的内容会被一并切开，所以后面只看操作数） */
const SEGMENT_SEPARATOR = /;|&&|\|\||\||\r?\n/;

/** 一条管道：; && || 换行 分开，管道内再用 | 分段（tee 判据要看“同一管道里它左边有什么”） */
const PIPELINE_SEPARATOR = /;|&&|\|\||\r?\n/;

/** .env 里键名像凭据的才当凭据（值本身是否“像随机串”不做启发式判断） */
const SECRET_KEY = /(pass|passwd|pwd|secret|token|key|credential|private|auth)/i;

/**
 * 环境变量的键名判定：凭据词必须是一个独立的段（用 _ 或首尾分隔），避免误伤。
 * ZENTAO_PASSWORD / OPENAI_API_KEY / AWS_SECRET_ACCESS_KEY 命中；
 * PWD、SSH_AUTH_SOCK、KEYBOARD_LAYOUT、LESSKEY 都不命中。
 * PWD/OLDPWD 故意列进来：它们的值是路径，会被 looksLikePath 拦下，而 DB_PWD 这类真密码要能中。
 */
const ENV_SECRET_KEY = /(^|_)(PASS|PASSWD|PASSWORD|PASSWORT|PWD|SECRET|TOKEN|CREDENTIAL|CREDENTIALS|KEY|PRIVATE_KEY|ACCESS_KEY|API_KEY|LICENSE_KEY)(_|$)/i;

/**
 * 没有分隔符的粘连写法也要认：XXXTOKEN、myToken、awsSecretKey、apiKey、csrftoken。
 * 只对明确的凭据词做后缀匹配，不收裸 KEY（MONKEY / LESSKEY 会中），靠 path 过滤排不掉误伤。
 */
const ENV_SECRET_KEY_GLUED = /(token|secret|passwd|password|credential|credentials|apikey|accesskey|privatekey|secretkey)$/i;

/** 环境变量名是否应当作凭据 */
function isEnvSecretKey(key: string): boolean {
	return ENV_SECRET_KEY.test(key) || ENV_SECRET_KEY_GLUED.test(key);
}

/**
 * “已知凭据变量名”集合（大写）：.env 里的凭据键 + process.env 里的凭据键。
 * 用于判断 `echo $X > f` 里的 $X 是否真的是一个凭据，而不是代码里恰好叫 key/token 的变量。
 */
function knownSecretVariableNames(cwd: unknown): Set<string> {
	const names = new Set<string>();
	const base = typeof cwd === "string" && cwd.length > 0 ? cwd : process.cwd();
	try {
		for (const path of envFileCandidates(base)) {
			if (!existsSync(path)) continue;
			for (const line of readFileSync(path, "utf8").split(/\r?\n/)) {
				const match = /^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=/.exec(line.trim());
				if (match && SECRET_KEY.test(match[1])) names.add(match[1].toUpperCase());
			}
		}
	} catch {
		/* 读不到就当没有 */
	}
	for (const key of Object.keys(process.env)) {
		if (isEnvSecretKey(key)) names.add(key.toUpperCase());
	}
	return names;
}

/** 把整个环境整份打出来的命令（由 dumpsEnvironment() 按分段判定，不再用宽泛正则） */

/** 太短的值不脱敏，否则正常输出会被大面积误伤 */
const MIN_SECRET_LEN = 6;

/** 常见占位值，不算凭据 */
const PLACEHOLDER_VALUES = new Set([
	"true",
	"false",
	"null",
	"undefined",
	"yes",
	"no",
	"on",
	"off",
	"enable",
	"disable",
	"default",
	"changeme",
	"change-me",
	"your-password",
	"your_password",
	"localhost",
]);

const REDACTED = "***";

/* ──────────────────────────── 读取 .env ──────────────────────────── */

type Cache = { path: string; mtimeMs: number; values: string[] };

const caches = new Map<string, Cache>();

/** “未加载到任何凭据值”只提示一次，避免每条工具调用都弹窗 */
let warnedNoSecrets = false;

/** 从 cwd 向上找 .env（最多 4 层），项目根目录常常不是 cwd */
function envFileCandidates(cwd: string): string[] {
	const files: string[] = [];
	let dir = resolve(cwd);
	for (let i = 0; i < 4; i++) {
		files.push(join(dir, ".env"));
		const parent = dirname(dir);
		if (parent === dir) break;
		dir = parent;
	}
	return files;
}

function parseEnvFile(path: string): string[] {
	const values: string[] = [];
	let text: string;
	try {
		text = readFileSync(path, "utf8");
	} catch {
		return values;
	}
	for (const rawLine of text.split(/\r?\n/)) {
		const line = rawLine.trim();
		if (!line || line.startsWith("#")) continue;
		const match = /^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$/.exec(line);
		if (!match) continue;
		if (!SECRET_KEY.test(match[1])) continue;
		let value = match[2].trim();
		if (
			(value.length >= 2 && value.startsWith('"') && value.endsWith('"')) ||
			(value.length >= 2 && value.startsWith("'") && value.endsWith("'"))
		) {
			value = value.slice(1, -1);
		} else {
			value = value.replace(/\s+#.*$/, "");
		}
		if (value.length < MIN_SECRET_LEN) continue;
		if (PLACEHOLDER_VALUES.has(value.toLowerCase())) continue;
		if (!values.includes(value)) values.push(value);
	}
	return values;
}

/** 路径型的值不是凭据（SSH_AUTH_SOCK、KEY_PATH 之类） */
function looksLikePath(value: string): boolean {
	return value.startsWith("/") || value.startsWith("./") || value.startsWith("~/") || value.startsWith("\\\\") || /^[A-Za-z]:[\\/]/.test(value);
}

/** 从 pi 进程的环境变量里挑出凭据值 */
function processEnvSecrets(): string[] {
	const values: string[] = [];
	for (const [key, value] of Object.entries(process.env)) {
		if (!value || !isEnvSecretKey(key)) continue;
		if (value.length < MIN_SECRET_LEN) continue;
		if (PLACEHOLDER_VALUES.has(value.toLowerCase())) continue;
		if (looksLikePath(value)) continue;
		if (!values.includes(value)) values.push(value);
	}
	return values;
}

/** 返回当前应视为凭据的全部值：.env + 系统环境变量（.env 变化后自动刷新；任何异常都不让调用方崩掉） */
function secretValues(cwd: unknown): string[] {
	const collected = envFileSecrets(cwd);
	for (const value of processEnvSecrets()) if (!collected.includes(value)) collected.push(value);
	// 长值优先替换，避免短值是长值子串时的漏网
	return collected.sort((a, b) => b.length - a.length);
}

/** .env 里的凭据值 */
function envFileSecrets(cwd: unknown): string[] {
	const base = typeof cwd === "string" && cwd.length > 0 ? cwd : process.cwd();
	const collected: string[] = [];
	let files: string[];
	try {
		files = envFileCandidates(base);
	} catch {
		return collected;
	}
	for (const path of files) {
		if (!existsSync(path)) continue;
		let mtimeMs = 0;
		try {
			mtimeMs = statSync(path).mtimeMs;
		} catch {
			continue;
		}
		const cached = caches.get(path);
		const values = cached && cached.mtimeMs === mtimeMs ? cached.values : parseEnvFile(path);
		caches.set(path, { path, mtimeMs, values });
		for (const value of values) if (!collected.includes(value)) collected.push(value);
	}
	return collected;
}

/* ──────────────────────────── 判断 ──────────────────────────── */

function isSecretPath(path: string): boolean {
	if (/\/proc\/(self|\d+)\/environ\b/.test(path)) return true;
	const name = basename(path);
	if (!SECRET_FILE_PATTERNS.some((pattern) => pattern.test(name))) {
		// pi 的会话记录（*.jsonl）里可能含有已被写进去的凭据
		const normalized = path.replace(/\\/g, "/").toLowerCase();
		return normalized.endsWith(".jsonl") && normalized.includes("sessions");
	}
	return true;
}

/**
 * 判断一个词是否真的在指凭据文件（作为命令的操作数时）。
 * 排除两类误伤：`card.dataset.key` 这种代码属性（多个点、名字也不以点开头）、`${key}` 这种表达式。
 * 反过来，`.env.production` 虽然也有多个点，但它是点开头的文件，不能当代码属性放过。
 */
function isSecretOperand(token: string): boolean {
	/* 通配还原：*.env / **\/.env / .env* / .env.* 都当成 .env 一类的凭据文件 */
	const forms = new Set([token, token.replace(/^\*+\./, ".").replace(/^\*+\//, "")]);
	for (const form of [...forms]) forms.add(form.replace(/\*+$/, "").replace(/\.$/, ""));
	for (const form of forms) {
		if (form.length === 0 || !isSecretPath(form)) continue;
		const name = basename(form);
		/* 代码表达式（${key}、f(key)、arr[key]）不当文件 */
		if (/[()[\]{}'"$]/.test(name)) continue;
		/* 代码里的 a.b.key：多个点、不像路径、名字也不以点开头 */
		const hasSeparator = /[\\/]/.test(token) || token.startsWith("*");
		if (!hasSeparator && !name.startsWith(".") && (name.match(/\./g) ?? []).length > 1) continue;
		return true;
	}
	return false;
}

/** 把命令切成一句一句（; && || | 换行） */
function commandSegments(command: string): string[] {
	return command
		.split(SEGMENT_SEPARATOR)
		.map((segment) => segment.trim())
		.filter(Boolean);
}

/** 一句命令里的词（引号当分隔符，足够用于看操作数） */
function segmentWords(segment: string): string[] {
	return segment.split(/[\s"'`]+/).filter(Boolean);
}

/**
 * 是否在“把凭据文件整份打印”。
 * 要求：同一个命令片段里，dump 命令后面跟着一个真正的凭据文件操作数。
 * 这样 `git status --ignored | head -20; find . -iname '*.env'` 不再误拦。
 */
function looksLikeDumpOfSecretFile(command: string): boolean {
	for (const segment of commandSegments(command)) {
		const words = segmentWords(segment);
		for (let i = 0; i < words.length && i < 3; i++) {
			if (!DUMP_COMMAND_WORD.test(words[i])) continue;
			for (let j = i + 1; j < words.length; j++) {
				if (isSecretOperand(words[j])) return true;
			}
			break;
		}
	}
	return false;
}

/**
 * 是否在把整个环境变量列表打出来。
 * 只看“一句话”的首词，单变量引用（POSIX `$VAR`、PowerShell `$env:VAR`）不算。
 * 例外：`env | cut -d= -f1`、`awk -F=`、或者用 sed 只保留等号前那半截 —— 都是只取变量名的正确做法，放行。
 */
function dumpsEnvironment(command: string): boolean {
	if (/\/proc\/(self|\d+)\/environ/.test(command)) return true;
	const segments = commandSegments(command);
	for (let i = 0; i < segments.length; i++) {
		/* 去掉 sudo / command 前缀，`sudo printenv` 也算；同时保留原文用于“整句就是 env/set”的判定 */
		const raw = segments[i].replace(/^(sudo|command)\s+/i, "").trim();
		if (raw.length === 0) continue;

		/* 整句就是 env / set：才是“打印全部”。引号里的 'env'（脚本里的字符串）不算 */
		if (raw === "env") {
			const next = (segments[i + 1] ?? "").trim();
			/* 只取变量名的正确做法，放行 */
			if (/^(cut\s+-d\s*=\s*-f\s*1|sed\b.*s\/=.*$|awk\s+-F\s*=)/i.test(next)) continue;
			return true;
		}
		if (/^env\s/i.test(raw)) continue; // `env VAR=1 cmd` 是设置变量后执行，不算打印
		if (raw === "set") return true;
		if (/^set\s+-/i.test(raw)) continue; // set -e / set -a 等开关
		if (/^(export\s+-p|declare\s+-x)$/i.test(raw)) return true;
		if (/^printenv(\s|$)/i.test(raw)) return true;
		/* PowerShell 的两个 “列出全部环境变量”：只在真的在调 powershell 时才算
		 * （否则脚本里恰好写了这两个字符串也会被拦） */
		const isPowerShell = /^(powershell|pwsh|powershell\.exe|pwsh\.exe)\b/i.test(raw);
		if (isPowerShell && /(get-childitem|gci|ls|dir)\s+"?env:/i.test(raw)) return true;
		if (isPowerShell && /\[environment\]::getenvironmentvariables/i.test(raw)) return true;
	}
	return false;
}

/** 命令里是否把某个“已知凭据变量”的输出重定向到了文件（把值落盘） */
function writesSecretVarToFile(command: string, knownSecrets: Set<string>): boolean {
	if (knownSecrets.size === 0) return false;
	for (const segment of commandSegments(command)) {
		/* 真正的文件重定向：排除 2>&1、&>  这类合并到描述符的写法 */
		const targets = [...segment.matchAll(/(?:^|[^0-9&])>>?\s*([^\s;|&)]+)/g)]
			.map((m) => m[1])
			.filter((target) => target !== "/dev/null");
		if (targets.length === 0) continue;
		for (const match of segment.matchAll(/\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?/g)) {
			if (knownSecrets.has(match[1].toUpperCase())) return true;
		}
	}
	return false;
}

/**
 * 命令是否把“已知凭据变量”的输出通过 tee 写进文件（`echo $X | tee f`）。
 * 只对同一管道里 tee 左边的段负责：`echo hi | tee f` 放行，`tee /dev/null` 也放行。
 */
function pipesSecretVarToTee(command: string, knownSecrets: Set<string>): boolean {
	if (knownSecrets.size === 0) return false;
	for (const pipeline of command.split(PIPELINE_SEPARATOR)) {
		const stages = pipeline.split("|");
		for (let i = 1; i < stages.length; i++) {
			const tee = /(?:^|\s)tee\s+(?:--?[a-zA-Z-]+\s+)*([^\s;|&)]+)/.exec(stages[i].trim());
			if (!tee || tee[1] === "/dev/null") continue;
			for (const stage of stages.slice(0, i)) {
				for (const match of stage.matchAll(/\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?/g)) {
					if (knownSecrets.has(match[1].toUpperCase())) return true;
				}
			}
		}
	}
	return false;
}

/** 收集一次工具调用的所有字符串参数（命令、写入内容、edit 的 old/newText…） */
function collectText(value: unknown, out: string[] = [], depth = 0): string[] {
	if (depth > 6 || value == null) return out;
	if (typeof value === "string") {
		out.push(value);
		return out;
	}
	if (Array.isArray(value)) {
		for (const item of value) collectText(item, out, depth + 1);
		return out;
	}
	if (typeof value === "object") {
		for (const item of Object.values(value as Record<string, unknown>)) collectText(item, out, depth + 1);
	}
	return out;
}

function redactText(text: string, values: string[]): string {
	let result = text;
	for (const value of values) {
		if (result.includes(value)) result = result.split(value).join(REDACTED);
	}
	return result;
}

function redactDeep(value: unknown, values: string[], depth = 0): unknown {
	if (depth > 8 || value == null) return value;
	if (typeof value === "string") return redactText(value, values);
	if (Array.isArray(value)) return value.map((item) => redactDeep(item, values, depth + 1));
	if (typeof value === "object") {
		const out: Record<string, unknown> = {};
		for (const [key, item] of Object.entries(value as Record<string, unknown>)) out[key] = redactDeep(item, values, depth + 1);
		return out;
	}
	return value;
}

/* ──────────────────────────── 扩展 ──────────────────────────── */

export default function (pi: ExtensionAPI) {
	pi.on("tool_call", async (event, ctx) => {
		/* 路径类与命令类规则不依赖“知道值”，所以不能因为 values 为空就整体返回 */
		const values = secretValues(ctx.cwd);
		if (values.length === 0 && !warnedNoSecrets) {
			warnedNoSecrets = true;
			if (ctx.hasUI)
				ctx.ui.notify(
					"secret-guard 未加载到任何凭据值：路径类与命令类规则仍在生效，但输出脱敏与“明文入参”检测不会触发。" +
						"确认项目的 .env 在当前目录或上 3 层，或环境变量里存在凭据键。",
					"warning",
				);
		}

		const input = (event.input ?? {}) as Record<string, unknown>;
		const path = typeof input.path === "string" ? input.path : undefined;
		const command = typeof input.command === "string" ? input.command : undefined;

		/* 1) 凭据明文出现在参数里——把密码抄进命令 / 写进脚本，就是上次事故的直接原因 */
		if (values.length > 0) {
			const haystack = collectText(input).join("\n");
			const leaked = values.find((value) => haystack.includes(value));
			if (leaked) {
				const reason =
					"工具参数里出现了 .env / 环境变量中的凭据明文，已阻止。正确做法：让脚本自己读取配置" +
					"（`set -a; source .env; set +a` 之后只在命令里写 $ZENTAO_PASSWORD 之类的变量名），" +
					"不要把值抄进命令、脚本或任何文件。";
				if (ctx.hasUI) ctx.ui.notify("secret-guard 拦截：参数含凭据明文", "warning");
				return { block: true, reason };
			}
		}

		/* 2) 直接读取凭据文件（示例/模板类 .env 除外：按约定它们只有键名） */
		if (
			path &&
			isSecretPath(path) &&
			!SAFE_ENV_NAME.test(basename(path)) &&
			(event.toolName === "read" || event.toolName === "grep" || event.toolName === "edit" || event.toolName === "write")
		) {
			const name = basename(path);
			const reason =
				`${name} 存放凭据，禁止整体读取或改写。只看有哪些配置项：` +
				"`grep -o '^[A-Za-z_]*=' " + name + "`；需要用到值就在脚本里 source，不要读出来。";
			if (ctx.hasUI) ctx.ui.notify(`secret-guard 拦截：读取 ${name}`, "warning");
			return { block: true, reason };
		}

		/* 3) cat/head/base64 … 把凭据文件整份打出来（要求同一句里的操作数就是凭据文件） */
		if (command && looksLikeDumpOfSecretFile(command)) {
			const reason =
				"命令会用 cat/head 之类把凭据文件整份打印出来，已阻止。看键名用 " +
				"`grep -o '^[A-Za-z_]*=' .env`；取值请在脚本内 source，不要打印。";
			if (ctx.hasUI) ctx.ui.notify("secret-guard 拦截：整份打印凭据文件", "warning");
			return { block: true, reason };
		}

		/* 4) 把系统环境变量整份打出来（env / printenv / 裸 set / Env: …） */
		if (command && dumpsEnvironment(command)) {
			const reason =
				"命令会把整个环境变量列表打出来，其中可能有凭据，已阻止。用 `env | cut -d= -f1` 只取变量名；" +
				"需要值就让脚本在内部读取，不要打印。";
			if (ctx.hasUI) ctx.ui.notify("secret-guard 拦截：打印环境变量", "warning");
			return { block: true, reason };
		}

		/* 5) 把“已知凭据变量”的值重定向/tee 进文件——相当于把值落盘再说 */
		if (command) {
			const knownSecrets = knownSecretVariableNames(ctx.cwd);
			const spills = writesSecretVarToFile(command, knownSecrets) || pipesSecretVarToTee(command, knownSecrets);
			if (spills) {
				const reason =
					"命令把凭据变量的输出重定向/tee 到了文件，已阻止。" +
					"凭据只应在脚本内部使用，不要落盘或以任何形式打印。";
				if (ctx.hasUI) ctx.ui.notify("secret-guard 拦截：凭据变量输出落到文件", "warning");
				return { block: true, reason };
			}
		}

		return undefined;
	});

	pi.on("tool_result", async (event, ctx) => {
		const values = secretValues(ctx.cwd);
		if (values.length === 0) return undefined;

		/* 兜底：任何工具输出里的凭据值都替换掉（工具结果在写入会话记录之前就会经过这里） */
		let changed = false;
		const content = (event.content ?? []).map((part) => {
			if (!part || part.type !== "text" || typeof part.text !== "string") return part;
			const text = redactText(part.text, values);
			if (text === part.text) return part;
			changed = true;
			return { ...part, text };
		});
		if (!changed) return undefined;

		if (ctx.hasUI) ctx.ui.notify("secret-guard 已脱敏：工具输出含凭据值", "warning");
		return {
			content,
			details: event.details,
			structuredContent: redactDeep(event.structuredContent, values),
		};
	});

	pi.registerCommand("secret-guard", {
		description: "查看 secret-guard 的凭据来源（不显示值）",
		handler: async (_args, ctx) => {
			const files = envFileCandidates(ctx.cwd).filter((path) => existsSync(path));
			const fromEnv = processEnvSecrets();
			const values = secretValues(ctx.cwd);
			const lines = files.map((path) => {
				const resolved = isAbsolute(path) ? path : resolve(path);
				return `.env ${resolved}（${caches.get(resolved)?.values.length ?? 0} 个凭据值）`;
			});
			if (files.length === 0) lines.push("未找到 .env（当前目录及上 3 层）");
			lines.push(`系统环境变量：${fromEnv.length} 个凭据值`);
			if (values.length === 0)
				lines.push(
					"⚠️ 未加载到任何凭据值：路径类与命令类规则仍生效，但输出脱敏与“明文入参”检测不会触发。",
				);
			ctx.ui.notify(`secret-guard 生效中，共 ${values.length} 个凭据值：\n${lines.join("\n")}`, "info");
		},
	});
}

/* 供自检与诊断使用（不影响扩展行为）：把规则暴露出来，便于回答“这次拦截是哪条命中的” */
export const __internals = {
	SECRET_FILE_PATTERNS,
	SAFE_ENV_NAME,
	DUMP_COMMAND_WORD,
	ENV_SECRET_KEY,
	ENV_SECRET_KEY_GLUED,
	isSecretPath,
	isSecretOperand,
	pipesSecretVarToTee,
	looksLikeDumpOfSecretFile,
	dumpsEnvironment,
	writesSecretVarToFile,
	knownSecretVariableNames,
	isEnvSecretKey,
};
