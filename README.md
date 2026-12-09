# pi-credential-guard

**让凭据进不了 agent 的上下文。**

> npm 包名：`pi-credential-guard`；GitHub 仓库：`devsvc/pi-credential-guard`。扩展文件、`/secret-guard` 命令、规约标记块与 deny 清单都沿用原名 `secret-guard`（改名会打断已装好的机器）。

一个 [pi](https://github.com/earendil-works/pi) 扩展 + 一组各 agent 通用的使用规约。起因很具体：让 agent 帮忙调接口时，它为了"看看有哪些配置项"，直接 `cat .env` 把密码打进对话，又抄进了临时脚本 —— 这类手滑靠自觉防不住，于是改成机器强制。

装上以后：

- `cat .env`、`sed -n p .env`、`sort .env`、`grep '' .env`、`git show HEAD:.env`、`read .env` 会被**拦下**，并给出"只看键名"的替代做法；
- `env`、`printenv`、裸 `set`、`export -p`、`Get-ChildItem Env:` 这类**整份打印环境变量**会被拦；
- 工具参数里出现 `.env` 或环境变量里的**凭据明文**（抄进命令、写进文件）会被拦；
- 把凭据变量**重定向/tee 落到文件**会被拦（`echo $DB_PASSWORD > f`、`… | tee -a log`）；
- 任何工具输出里出现的凭据值会被**脱敏成 `***`**（在写入会话记录之前完成）。

同时它刻意**不挡**正确姿势：`set -a; source .env; set +a`、`$VAR` / `$env:VAR` 单变量引用、`grep -o '^[A-Za-z_]*=' .env`、`grep -q/-c .env`、`cut -d= -f1 .env`、`env | cut -d= -f1`、`set -e`、`env VAR=1 cmd`、`cat .env >/dev/null`、`.env.example` / `.env.sample` / `.env.template` / `.env.dist` 的读写。

## 它保护什么

**凭据文件**（读取、`cat`/`head`/`tail`/`sed`/`awk`/`grep`/`sort`/`base64`/`strings` 整份打印、`git show`/`git diff`/`git blame`/`git log -p`、写入都拦）：
`.env`、`.env.*`（示例/模板类例外，见下）、`.session`、`auth.json`、`id_rsa`/`id_ed25519`、`*.pem`/`*.key`/`*.p12`、`.netrc`、`.npmrc`、`.pypirc`、`.git-credentials`、`/proc/<pid>/environ`。

**“整份打印”的前提**：打印命令必须出现在**命令位置**——段首，或者 `sudo`/`time`/`nohup`/`xargs`/`env VAR=1`/`docker exec <容器>`/`kubectl exec <pod>` 这类包装词之后；而且命令自己不能已经只输出键名（`grep -o '^[A-Za-z_]*='` 这类白名单写法），重定向全指向 `/dev/null` 的段也不算。

**会话记录**：只拦已知目录里的 `.jsonl`——`~/.pi/agent/sessions/**`、`~/.claude/projects/**`、`~/.claude/sessions/**`、`~/.codex/sessions/**`、`~/.config/opencode/sessions/**`；项目里其它 `sessions/*.jsonl` 当普通文件。

**示例文件例外**：`.env.example` / `.env.sample` / `.env.template` / `.env.dist` 按约定只有键名没有值，`read`/`write`/`edit` 放行；`cat .env.example` 这类**打印仍然拦**——"不打印 env 文件"这条边界保持单一。

**环境变量**：键名里凭据词是独立一段（`FOO_PASSWORD`、`OPENAI_API_KEY`、`AWS_SECRET_ACCESS_KEY`）或粘连/驼峰结尾（`XXXTOKEN`、`myToken`、`awsSecretKey`）。

**输出脱敏**：`.env` 与 `process.env` 里的凭据值出现在任何工具输出里都变成 `***`（`content`、`structuredContent`、**`details`** 三处都处理）。因为挂在 pi 的工具分发层，`bash`/`read`/`write` 之外的 MCP 工具、扩展工具的调用同样经过它。

`details` 为什么必须一起脱敏：pi 会把工具结果的 `details` 原样写进会话记录（`createToolResultMessage` → `sessionManager.appendMessage` → `JSON.stringify(entry)` 追加到 `session.jsonl`），而在那之前唯一的钩子就是本扩展。内置 bash 工具的 `details` 只有 `truncation` 与 `fullOutputPath` 这类元数据，所以现实风险来自把正文塞进 `details` 的 MCP/扩展工具与错误信息。

## 安装

### 方式一：装到本机（推荐，同时覆盖 pi 与 ThinkRail）

```bash
git clone git@github.com:devsvc/pi-credential-guard.git ~/pi-credential-guard
bash ~/pi-credential-guard/scripts/install.sh
# 重启 pi / ThinkRail 后生效，新会话里执行 /secret-guard 验证
```

`install.sh` 做三件事，可重复执行（第二次是**替换**而不是追加）。改动某个指令文件前会先确认它的 `<!-- secret-guard:begin v1 -->` 与 `<!-- secret-guard:end -->` 都在且顺序正确；缺一个就**跳过该文件并报错退出**（退出码非零），不会把标记之后的内容当成自己的块删掉。

| 步骤 | 目标 | 行为 |
|---|---|---|
| 扩展 | `${PI_AGENT_DIR:-~/.pi/agent}/extensions/secret-guard.ts` | 复制（或 `--link` 建链接）；已有不同版本先备份 `.bak-<时间戳>` |
| 规约 | `~/.pi/agent/AGENTS.md`、`~/.codex/AGENTS.md`、`~/.config/opencode/AGENTS.md`、`~/.claude/CLAUDE.md` | 以 `<!-- secret-guard:begin v1 -->` … `<!-- secret-guard:end -->` 包裹写入，已有该块则原位替换 |
| deny | `~/.claude/settings.json` + `~/.claude/.secret-guard-deny.json` | 只合并 `permissions.deny`：保留已有键与规则、去重、改前备份；实际新增的规则记在旁边的清单里，无变化时不重写也不备份 |

参数：`PI_AGENT_DIR=<agent 目录>`、`SECRET_GUARD_EXTRA_TARGETS="<额外的指令文件>"`、`install.sh --link`（把安装副本做成指向仓库的链接，改仓库即生效）。

> **开发时用 `--link`**：仓库是唯一真实副本，避免"改了一份、装的是另一份"。
> 实现细节（踩过的坑）：
> - Windows 上软链接需要开发者模式/管理员，而 Git Bash 的 `ln -s` 在没权限时**不报错、直接复制一份**，所以脚本用 `-ef`（同一个文件）确认链接真的建成，失败则改用硬链接（同盘、无需权限）。
> - 硬链接会在"整份替换文件"的保存方式下失效（`sed -i`、某些编辑器的原子保存会新建 inode）。`npm run check` 能发现这种情况，重跑 `npm run link` 即修复。
> - 已用 `--link` 装过的机器再跑不带 `--link` 的 `install.sh` 不会把链接拆成副本：目标已经是仓库里同一个文件时直接跳过复制（否则 `cp` 会以 "same file" 报错并把整个脚本带走）。
>
> ```bash
> npm run link    # = bash scripts/install.sh --link
> npm run check   # 一致 / 已断开 / 未安装
> npm test        # 125 项自检
> npm run test:scripts   # 38 项安装/卸载脚本回归
> ```

### 方式二：作为 pi 包

```bash
# npm（公开包）
pi install npm:pi-credential-guard
# 或者直接从 git 装（打 tag 的版本）
pi install git:git@github.com:devsvc/pi-credential-guard.git@v1.0.0
```

包只装扩展；**规约与 Claude Code 的 deny 仍需运行 `scripts/install.sh`**（那是给其它 agent 用的，不属于 pi 包能力）。

### Windows 注意

`bash` 在 Windows 上可能解析到 `C:\Windows\System32\bash.exe`（WSL 启动器）。此时 `$HOME` 是 `/home/<user>`，文件会装进 WSL 的 home，Windows 上的 agent 读不到，而且不会报错。判据只有一条：输出的路径是 `/c/Users/...`（Git Bash ✅）还是 `/mnt/c/...`（WSL ❌）。任何 PATH 下都确定可用的写法：

```powershell
& "C:\Program Files\Git\bin\bash.exe" "C:\path\to\pi-credential-guard\scripts\install.sh"
```

脚本已内置运行时自检：检测到 WSL 会直接中止并给出正确命令（确实要装在 WSL 里才设 `SECRET_GUARD_ALLOW_WSL=1`）。

## 验证

```bash
npm test              # node --experimental-strip-types tests/self-test.ts（跨平台）
npm run test:scripts  # bash tests/scripts-test.sh（需 bash；临时 HOME，不碰真配置）
npm run check         # bash scripts/check.sh，判断本机安装是否与仓库一致
shellcheck --severity=warning scripts/*.sh tests/scripts-test.sh   # 可选，CI 在 ubuntu 上跑这一步
```

`tests/self-test.ts` 完全自包含：在临时目录造一份**合成**的 `.env`/`.env.example`/`.session`/环境变量（不是任何真实凭据），断言 125 项行为（放行正确姿势、各类拦截、输出脱敏、零凭据值时仍拦截、以及"不误伤"），跑完自动清理。不读你的项目，也不依赖 cwd。

`tests/scripts-test.sh` 专盯安装/卸载脚本：标记块平衡时原位替换、缺 END 或标记颠倒时**跳过并不改动文件**且退出码非零、CRLF 也能识别；deny 规则方面验证"只删自己加的"（用户同名规则保留）、无变化重跑不新增备份、清单缺失时回退差集并警告。只在 bash 下跑：CI 里 ubuntu 每次推送都跑，macOS（BSD 工具链差异）每日定时跑（`.github/workflows/test-macos.yml`）——免费额度的 macOS runner 经常抢不到机器，放在 push 路径上会制造假红灯。

装好后在 agent 里还可以用 `/secret-guard` 查看它加载了几个凭据值、来自哪些文件（不显示值）；一个都没加载到时它会把"脱敏与明文检测不会触发"直接写出来。

## 已知边界

护栏挡的是"手滑与顺手"，不是"故意绕过"：

- 识别靠启发式：**文件名像凭据**、或**变量名里凭据词成段/成后缀**。`ZENTAO_XXX=密码` 这种名字认不出，把密码另存成 `notes.txt` 也认不出。
- **路径类与命令类规则不依赖"知道值"**：即使没找到任何 `.env`、环境变量里也没有凭据键，`read .env`、`cat .env`、`env` 照样拦；但"明文入参检测"与"输出脱敏"需要知道值。这种情形下每个会话开头会给**一条 info 提示**（不是告警）说明"本轮不会把输出里的凭据值替换成 `***`"，具体原因分两种：没有 `.env`；或找到了 `.env` 但里面没有像凭据的键名。`/secret-guard` 随时可查详情。
- 值短于 6 字符、或等于 `true`/`false`/`changeme` 之类占位值时不脱敏（避免大面积误伤）。
- 单变量引用（`$VAR`、`$env:VAR`）放行 —— 那是被鼓励的用法，值靠输出脱敏兜底。
- “整份打印”看的是命令位置：引号/heredoc 里嵌套的命令不解析（`sh -c "cat .env"`、`bash -lc 'cat .env'` 不会被拦）；自定义包装脚本同此。
- 只把 `show|diff|blame|cat-file|grep` 与带 `-p` 的 `git log` 当 git 的内容打印；`git stash show -p .env` 这类更深的形式没覆盖。
- **已经泄露过的凭据不会因为装了护栏变安全**：该轮换的仍然要轮换（会话记录已经落盘，删文件不算补救）。

收紧/放宽都集中在 `extensions/secret-guard.ts` 顶部常量：`SECRET_FILE_PATTERNS`、`SAFE_ENV_NAME`、`SESSION_DIR`、`DUMP_COMMAND_WORD`、`COMMAND_WRAPPER`、`CONTAINER_CLI`、`SECRET_KEY`、`ENV_SECRET_KEY`、`ENV_SECRET_KEY_GLUED`、`MIN_SECRET_LEN`、`PLACEHOLDER_VALUES`、`CACHE_LIMIT`。

## 文档

- [`docs/design-notes.md`](docs/design-notes.md) —— 规则如何判定、为什么这样切、以及一次真实的误拦复盘（18 次历史拦截全是误拦，据此收紧的四处）。
- [`config/global-rules.md`](config/global-rules.md) —— 随扩展一起分发的凭据使用规约（可单独拷进任何项目的 `AGENTS.md`）。

## 卸载

```bash
bash scripts/uninstall.sh
```

删扩展（若有 `.bak` 则恢复）、删各指令文件里的标记块（文件因此变空则删除）、按 `~/.claude/.secret-guard-deny.json` 清单移除**本包实际新增**的 deny 规则（清单缺失时回退到与 `config/claude-deny.json` 取差集，并在 stderr 警告）。与安装同理：标记不平衡的文件会被跳过并以非零退出码报告。卸载后同样需要重启 agent。

## 发布（维护者）

打 tag 时 CI 自动发布到 npmjs（`.github/workflows/release.yml`）。认证用 npm 的 **Trusted Publishing（OIDC）**：仓库里不存任何长期 token，发布时由 GitHub 向 npm 申请短期凭证，并自动生成 provenance 存证。

**首次发布只能手动**（npm 要求包先存在，才能给包配 Trusted Publisher）：

```bash
npm login --registry https://registry.npmjs.org/   # 本机默认 registry 是内网 Verdaccio，必须显式指定
npm publish                                        # publishConfig 已固定 npmjs + public
```

然后到 npmjs 上配可信发布：包的 **Settings → Trusted Publisher → GitHub Actions**，
填 Owner `devsvc`、Repository `pi-credential-guard`、Workflow filename `release.yml`，Environment 留空。

以后发版：

```bash
npm version patch       # 或 minor / major：改 package.json、提交、打 tag
git push --follow-tags  # tag 推送触发 release.yml
```

工作流依次：校验 tag 与 `package.json` 版本一致 → 跑自检与脚本测试 → 用 `npm publish --provenance` 发布。
版本已存在时直接报错退出，不会覆盖。想只验证流程不真正发布，在 Actions 里 **Run workflow** 并勾上 `dry-run`。

## License

[MIT](LICENSE)
