# 设计笔记

这份文档记录"为什么规则长这样"，以及一次真实的误拦复盘。改规则前建议先读一遍 —— 几乎每条规则都对应一次具体的误伤，收紧与放宽的边界都是踩出来的。

## 判定模型：三条线索

1. **凭据文件**（`SECRET_FILE_PATTERNS`）：按文件名判断，`.env` / `.env.*` / `.session` / `auth.json` / `id_rsa` / `*.pem` / `*.key` / `.netrc` / `.npmrc` / `.pypirc` / `.git-credentials`、已知会话目录里的 `.jsonl`（`SESSION_DIR`）、`/proc/<pid>/environ`。
2. **凭据值**（`.env` 与 `process.env`）：键名像凭据才把值当凭据 —— `.env` 用宽一点的 `SECRET_KEY`，环境变量用**更严**的 `ENV_SECRET_KEY`（要求凭据词是独立一段，避免 `PWD`、`SSH_AUTH_SOCK`、`KEYBOARD_LAYOUT` 中招）+ 粘连后缀 `ENV_SECRET_KEY_GLUED`（`XXXTOKEN`、`myToken`）。路径型的值不算凭据。
3. **命令形状**：同一个工具调用的输入里，"命令位置上的 dump 类动作" + "凭据操作数" 同时出现才拦（命令位置的判断见下文）。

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

## 几处非显而易见的坑

1. **注释里的 `*/` 会打死整个扩展**。`/proc/*/environ`、`sed 's/=.*//'` 写进块注释会提前结束注释，导致语法错误、扩展整体加载失败 —— 而这种失败在 agent 侧表现为"护栏悄悄不生效"。CI 里有一条 `node --check extensions/secret-guard.ts` 专门盯这个。
2. **脱敏必须发生在写入会话记录之前**。扩展用 `tool_result` 钩子（pi 在把工具结果落盘前调用），所以替换后的 `***` 才是被持久化的内容；只在前端隐藏是没用的。

   补充（确认于 2026-12）：落盘链路是 `_afterToolCall` → `emitToolResult`（扩展钩子）→ `createToolResultMessage`（`role: "toolResult"`，带 `details`）→ `sessionManager.appendMessage` → `_persist` 的 `JSON.stringify(entry)`。也就是说 **`details` 同样会原样进 `session.jsonl`**，所以 `content`/`structuredContent`/`details` 三处都得脱敏；内置 bash 工具的 `details` 只是 `truncation` + `fullOutputPath`，真正的风险在把正文塞进 `details` 的 MCP/扩展工具与错误文本。pi 自带一个 `createRedactor`，但它只用于遥测/诊断载荷，与会话持久化无关。
3. **`npm publish` 返回 0 ≠ 立刻能从 registry 查到**。registry 是异步索引的，npm 自己会提示 “Your package is being processed and may take a few minutes to become available”；发布后立刻查版本端点会 404。回查必须做**有上限的轮询**（`release.yml` 里 20 次 × 15s，直接问 `registry.npmjs.org/<name>/<version>` 绕过 npm 的 packument 缓存），否则 CI 会把一次成功的发布判成失败（2026-12-09 的 1.0.2 就是这样误报的）。

## 有意保留的不对称

- 禅道/GitLab 这类外部系统返回的文本是否做 HTML 转义还原，与此扩展无关，但同理：**本地是权威原文，只还原远端**。
- 单变量引用放行、`printenv VAR` 仍拦：前者是被鼓励的用法，后者语义就是打印，没有必须用的理由。

## 2026-12 补丁：四条边界改动

以下是审查中实测出来的缺陷，都已改成回归用例（`tests/self-test.ts`）。

### `.env.*` 曾经整条泄露

`isSecretOperand` 里有一条"多个点 = 代码属性"的启发式（为了 `card.dataset.key` 这种误报）。但 `.env` 本身就有 1 个点，`.env.production` 是 2 个点、又不带路径分隔符，于是被当成代码属性放行——`cat .env.production`、`cat .env*`、`head -5 .env.local` 全部不拦。

改成：只有"名字不以点开头"的非路径词才当代码属性。点开头的文件一律当文件；通配符则先剥前缀（`*.env`、`**/.env`）再剥尾部（`.env*` → `.env`、`.env.*` → `.env`），再作判定。

### 没加载到凭据值 ≠ 护栏关闭

原来是 `if (values.length === 0) return undefined`——新机器、干净容器、CI 里（没有 `.env`、环境变量里也没有凭据键）整个 `tool_call` 直接返回，连 `read ~/.ssh/id_rsa` 都放行。现在只有依赖"知道值"的两件事（明文入参、输出脱敏）受此影响；路径类与命令类规则无条件执行。`warnedNoSecrets` 保证提示只发一次。

提示文案后来又调过一轮：最初那句“未加载到任何凭据值…确认 .env 是否在 cwd 或上 3 层”会在**每个新会话开头**出现（这个仓库本来就没有 `.env`），读起来像故障。现在分成两种说法、降为 `info`：什么都没找到时说明“放一份 `.env` 就会自动接管”；找到了 `.env` 却没识别出凭据键时，说清“找到了几个、键名不像凭据”——后者才是真正值得看一眼的情形。

### `tee` 是另一条落盘通道

`writesSecretVarToFile` 只认 `>` / `>>`，而 `commandSegments` 按 `|` 切句，所以 `echo $DB_PASSWORD | tee f` 变量与 `tee` 落在两个片段里，两个条件都不成立。新增 `pipesSecretVarToTee`：按 `; && || 换行` 切管道、管道内再按 `|` 切段，只有同一管道里 `tee` 左边的段出现已知凭据变量才拦（`tee /dev/null` 与 `echo hi | tee f` 放行）。

### `.env.example` 不是凭据

`^\.env(\..+)?$` 把 `.env.example` / `.env.sample` / `.env.template` / `.env.dist` 也当凭据文件，于是"照着补一个示例文件""读示例文件看该配哪些键"都被拦。现在这四类后缀在 `read`/`write`/`edit` 上放行（`SAFE_ENV_NAME`）；**打印仍然拦**——保持"不打印 env 文件"这条边界单一，而不是把它变成两条。

### 安装/卸载脚本：标记不平衡就不许动

两个脚本原来只看 `grep -qF BEGIN` 就从 BEGIN 删到 END，缺 END 时会连用户的其余内容一起删。现在先取两端行号（比较前去掉行尾 `\r`，CRLF 文件也能认），要求两端都在且 END 不早于 BEGIN，否则跳过该文件、继续处理其它目标、最后以非零退出码报告。回归在 `tests/scripts-test.sh`（临时 HOME，不碰真配置）。

## 2026-12 第二批：低优先级的四处收紧

### dump 判定改成“跟命令位置走”

原来的实现是“段内前 3 个词里有 `cat|head|…` + 任一个操作数是凭据文件”。它同时造成两类错：误伤（`echo cat .env` 里 `cat` 不在命令位置也被当成打印）和漏检（`docker exec app cat .env` 的命令词在第 4 个词之后，窗口外）。

现在 `commandPosition(words)` 先算出“真正被执行的命令词”：跳过 `VAR=1`、`sudo`/`time`/`nohup`/`xargs`/`env` 这类包装词、`--`，以及 `docker|podman|kubectl exec <容器>` 里的运行时、选项和容器名。只有命令位置上的词才会被当作 dump 命令。副产物：`cat .env >/dev/null`（重定向全指向 `/dev/null`）也被识别为“只是探测存在性”，不再拦。

### 词表扩了，就必须配白名单

`sed`/`awk`/`grep`/`sort` 都被纳入词表后，“只看键名”的正确姿势会被误伤。于是 `showsOnlyKeys` 保留四种写法：grep 的 `-o` 加一个锚定行首的字符类（如 `^[A-Za-z_]*=`）、grep 的 `-c/-l/-q/-L`、sed 删掉等号之后、awk 用 `-F=` 只打第一列。`cut` 干脆不入词表——`cut -d= -f1 .env` 就是文档里推荐的写法。

git 单独判：`show|diff|blame|cat-file|grep` 算内容打印，`log` 只在带 `-p/--patch/-u` 时算；`-c key=value`、`-C <dir>` 这类选项位会先被跳过再找子命令。`isSecretOperand` 同时学会剥 `rev:path` 的 rev，`git show HEAD:.env` 才拦得住。

> 又踩了一次注释坑：白名单的注释里写了 `sed 's/=.*//'` 的原文，`*/` 提前结束块注释——`import` 直接语法错误。现在注释只用文字描述，并在旁边写明为什么不能写原文。`node --check` 居然过了，是 `import` 才报——所以 CI 里那个 parse check 只能当第一道闸。

### 缓存与上界

`.env` 解析结果现在同时包含值（`values`）与凭据键名（`keys`），`knownSecretVariableNames` 不再自己重读文件，而是复用同一份 mtime 缓存；`caches` 变成上限 8 的 LRU（每次命中重新插入，超出淘汰最旧路径）。

### 会话记录只认已知目录

`path.includes("sessions") && endsWith(".jsonl")` 会把项目里恰好叫 `sessions/` 的样例数据也拦掉。现在只认 `~/.pi/agent/sessions/`、`~/.claude/projects/`、`~/.claude/sessions/`、`~/.codex/sessions/`、`~/.config/opencode/sessions/` 这五个目录。

### deny 规则要知道自己加了什么

`uninstall.sh` 以前按“与 `config/claude-deny.json` 取差集”删，用户自己写过的 `Read(.env)` 会被一起删。现在 `install.sh` 把**实际新增**的规则写进 `~/.claude/.secret-guard-deny.json`，卸载只删清单里的；清单缺失时回退旧逻辑并在 stderr 警告。顺带：没有任何新增时不再重写 `settings.json`，也不再生 `.bak-<时间戳>`（以前每次运行都多一份）。

### 跑自检时撞上的另一个坑：`cp` 拒绝覆盖自己

本机是 `--link` 装出来的（扩展是指向仓库的硬链接）。再跑一次不带 `--link` 的 `install.sh` 时，脚本走到 `cp "$SOURCE" "$TARGET"`——而这两个路径是同一个 inode，`cp` 直接以 `same file` 报错，`set -e` 把脚本在第一步就带走，后面的规约块一条都没更新。

现在先判 `-ef`：目标已经是仓库里同一个文件就跳过复制、保留链接（非 `--link` 模式也不把开发用的链接拆成副本）。回归在 `tests/scripts-test.sh` 的 `relink` 组：`--link` 装 → 不带参数重装 → 退出码 0、链接仍是同一文件、规约块也写进去了。
