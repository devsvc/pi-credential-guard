# 设计笔记

这份文档记录"为什么规则长这样"，以及一次真实的误拦复盘。改规则前建议先读一遍 —— 几乎每条规则都对应一次具体的误伤，收紧与放宽的边界都是踩出来的。

## 判定模型：三条线索

1. **凭据文件**（`SECRET_FILE_PATTERNS`）：按文件名判断，`.env` / `.env.*` / `.session` / `auth.json` / `id_rsa` / `*.pem` / `*.key` / `.netrc` / `.npmrc` / `.pypirc` / `.git-credentials`、pi 的 `sessions/**`、`/proc/<pid>/environ`。
2. **凭据值**（`.env` 与 `process.env`）：键名像凭据才把值当凭据 —— `.env` 用宽一点的 `SECRET_KEY`，环境变量用**更严**的 `ENV_SECRET_KEY`（要求凭据词是独立一段，避免 `PWD`、`SSH_AUTH_SOCK`、`KEYBOARD_LAYOUT` 中招）+ 粘连后缀 `ENV_SECRET_KEY_GLUED`（`XXXTOKEN`、`myToken`）。路径型的值不算凭据。
3. **命令形状**：同一个工具调用的输入里，"dump 类动作" + "凭据操作数" 同时出现才拦。

## 为什么按"命令分段"判，而不是正则扫全文

早期的实现是"命令里出现 `cat|head|…` + 命令里出现 `.env`"就拦。这条在真实日志里 100% 误拦：

```
git status --ignored --short | head -20; find . -iname '*.env' -o -iname '*.pem'
git diff 4635b4d..HEAD          # HEAD 被当成 head 命令
```

所以先按 `; && || |` 换行**切句**，然后要求：dump 命令后面跟着的操作数**就是**凭据文件（`looksLikeDumpOfSecretFile`）。这样跨片段不再误判，`cat .env`、`head -5 ./.env`、`cat *.env`、`cd /tmp && cat .env` 仍然被拦。

操作数还要像文件（`isSecretOperand`）：排除代码表达式（含 `()[]{}'"$`）、排除 `card.dataset.key` 这类多点属性；`*.env` / `**/.env` 先还原通配前缀再判断。

## 为什么 `env` / `set` 要求"整句"

`(^|;|&&)\s*set\s*($|;)` 这种写法会命中脚本代码里的 `; set(os.listdir('.'))`。现在只在**去掉 `sudo`/`command` 前缀后整句就是** `env` / `set` 时才算打印全部：

| 放行 | 拦截 |
|---|---|
| `env VAR=1 cmd`、`env \| cut -d= -f1`、`set -e`、`set -a`、`$env:VAR`（单变量） | `env`、`env \| grep X`、`set`、`printenv`、`printenv VAR`、`sudo printenv`、`powershell -Command "Get-ChildItem Env:"` |

`$env:VAR` 单变量引用必须放行 —— 它就是 PowerShell 的 `$VAR`，是被鼓励的写法，值靠输出脱敏兜底。`Get-ChildItem Env:` 只在真的在调 `powershell`/`pwsh` 时才算（否则脚本里恰好写了这个字符串也会被拦）。

## 为什么落盘判断要"已知变量"

早期是"`$X` 看起来像凭据 + 命令里出现 `>`"就拦，结果被 `${key.isCtrlPressed}` 加 `2>&1` 打穿（Perl/Kotlin 代码里的变量名 `key`）。现在要求：

1. `$X` 的 `X` 出现在**已知凭据变量名**集合里（`.env` 的凭据键 + `process.env` 的凭据键）；
2. 确实是**写文件**的重定向：排除 `2>&1`、`&>`、`/dev/null`。

## 一次真实的误拦复盘（2026-12）

扫本机 21 个会话日志（40 MB），筛出"真的被拦下"的调用（`isError=true` 且结果就是拦截理由），共 **18 次 —— 全部是误拦，零真拦截**：

| 规则 | 次数 | 命中的是什么 |
|---|---|---|
| 整份打印环境变量 | 7 | `$env:PUBLIC`（单变量）、`$env:JAVA_HOME='…'`（赋值）、`py -3 -c "…; set(…)"` |
| 整份打印凭据文件 | 4 | `git status \| head -20` 后接 `find '*.env'`、`git diff …HEAD`、`card.dataset.key` |
| 凭据变量重定向落盘 | 3 | `${key.isCtrlPressed}` + `2>&1` |
| 明文进参数 / 读凭据文件 | 0 | — |

据此做了上述四处收紧，并把每一条都写成了 `tests/self-test.ts` 的回归用例。收紧后用新规则**回放这 18 条命令：0 条仍被拦**。

> 方法论：先用日志定位"哪条正则命中了什么"，再动规则；不要凭感觉改。回放脚本思路 —— 从会话 JSONL 里取出被拦调用的参数，用新版规则函数重判。

## 两处非显而易见的坑

1. **注释里的 `*/` 会打死整个扩展**。`/proc/*/environ`、`sed 's/=.*//'` 写进块注释会提前结束注释，导致语法错误、扩展整体加载失败 —— 而这种失败在 agent 侧表现为"护栏悄悄不生效"。CI 里有一条 `node --check extensions/secret-guard.ts` 专门盯这个。
2. **脱敏必须发生在写入会话记录之前**。扩展用 `tool_result` 钩子（pi 在把工具结果落盘前调用），所以替换后的 `***` 才是被持久化的内容；只在前端隐藏是没用的。

## 有意保留的不对称

- 禅道/GitLab 这类外部系统返回的文本是否做 HTML 转义还原，与此扩展无关，但同理：**本地是权威原文，只还原远端**。
- 单变量引用放行、`printenv VAR` 仍拦：前者是被鼓励的用法，后者语义就是打印，没有必须用的理由。
