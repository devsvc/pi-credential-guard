# 全局凭据使用规约

适用于本机所有项目。凭据 = 密码、token、API key、私钥、云厂商 credentials、数据库/第三方登录态。

## 铁律

1. **不得提取、打印、复制凭据的值**：`.env`、`.env.*`、`.session`、`auth.json`、`~/.ssh/id_*`、
   `*.pem`、`*.key`、`~/.aws/credentials`、`~/.netrc`、`~/.git-credentials`、`~/.npmrc`、`~/.pypirc`、
   `~/.kube/config`、`~/.docker/config.json`。
2. 需要知道"有哪些配置项"时**只看键名**：`grep -o '^[A-Za-z_]*=' .env`（也可以用 `grep -c`/`grep -q`、
   `cut -d= -f1`、`sed` 把等号之后删掉、`awk -F= '{print $1}'`）。
   禁止 `cat` / `head` / `tail` / `sed -n p` / `awk 1` / `grep ''` / `sort` / `base64` / `strings` 这些文件，
   禁止 `git show`/`git diff`/`git blame`/`git log -p` 把它们从历史里取出来；禁止把整个文件读进上下文。
3. 需要用某个凭据时，让脚本在内部自己读：`set -a; source .env; set +a`，
   命令、代码、测试里只出现 `$VAR` 变量名，绝不出现值。
4. 禁止整份打印环境变量：`env`、`printenv`、裸 `set`、`export -p`、`declare -x`、
   `Get-ChildItem Env:`、`$env:*`、`/proc/<pid>/environ`。要看变量名用 `env | cut -d= -f1`。
5. 禁止把凭据值落盘或以任何形式复制：不要写进文件、提交信息、文档、测试夹具、探针脚本；
   不要 `echo $TOKEN > f`、不要 `| tee`。
6. 凭据一旦进入对话、日志或提交，**视为已泄露**：立刻告知用户并轮换，删掉带凭据的临时文件。
   会话记录（如 `~/.pi/agent/sessions/*.jsonl`、`~/.claude/projects/**`）已经落盘，删文件不算补救。

## 遇到"需要凭据"的任务时的正确姿势

- 探查接口：脚本内部读配置，只把响应结果打印出来；不要写 `curl -d "password=..."`。
- 排查配置问题：比对键名和结构，不比对值。
- 需要人工核对某个值：请用户自己看，agent 不要读。
- 用户把凭据贴进对话时：提醒这已经泄露、建议轮换，并且不要把它复制到别处。
