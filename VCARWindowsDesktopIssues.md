# VCAR Windows Desktop 风险与隐患台账

本文汇总在排查 Octop Windows Desktop（Electron + Portable CPython Sidecar）假死与私有市场接入过程中，全仓审计发现的 Windows 平台特有风险点，按优先级分类以便后续分批治理。

---

## P0：已定位并修复（`fix/OctopDesktopGitBinaryHangUP`）

| 编号 | 位置 | 问题与触发条件 | 状态 |
|---|---|---|---|
| WIN-001 | `src/octop/infra/git/binary.py` (`_probe`) | `subprocess.run([path, "--version"], timeout=5)` 缺 `stdin=DEVNULL` 与 `CREATE_NO_WINDOW`；Windows 下 `Git\cmd\git.exe` wrapper 派生孙进程后若超时，触发 Python 3.12 `subprocess.py:559` 无超时二次 `communicate()` 永久死锁。 | **已修复**（改用 `Popen` + `DEVNULL` + `CREATE_NO_WINDOW` + `taskkill /F /T` + 关闭管道） |
| WIN-002 | `src/octop/api/routers/workspace_git.py` (`_git_target`) | `async def` 路由中直接同步调用 `resolve_git_binary()`，一旦子进程卡顿或死锁，直接冻死整个 uvicorn 主事件循环（含 `/api/health`）。 | **已修复**（改为 `await asyncio.to_thread(...)`） |
| WIN-003 | `src/octop/infra/git/target.py` (`HostGitTarget.run`) | 执行 `git` 子进程缺 `stdin=DEVNULL` 和 `CREATE_NO_WINDOW`，且超时时只 `proc.kill()` 不清理 Windows 孙进程树。 | **已修复** |

---

## P1：高风险（同源隐患，建议尽快治理）

### WIN-004：多处同步 `subprocess.run(..., timeout=...)` 仍存在同款 Windows 管道/进程树死锁风险

在无控制台 Electron sidecar 中，以下调用点同样使用 `subprocess.run(..., capture_output=True, timeout=...)` 且**未传 `stdin=subprocess.DEVNULL`、未传 `CREATE_NO_WINDOW`、超时未杀进程树**：

| 源码位置 | 调用的外部二进制 | 触发时机 | 风险说明 |
|---|---|---|---|
| `src/octop/api/routers/browser/env.py:109` (`_verify_browser_binary`) | Chrome / Chromium (`--version`) | 浏览器安装/校验接口 | Chrome 在 Windows 下常拉起子进程，超时极易触发与 Git 相同的 `subprocess.py:559` 永久死锁；且调用方需确保不在主事件循环同步阻塞 |
| `src/octop/infra/control/mobile/adb.py`（10+ 处）& `probe.py:39` | `adb`、`docker` | 首次启动能力探测 / 移动端控制页 | `adb` 会自动拉起常驻守护进程 `adb server`（继承父进程管道句柄！），若未隔离 `DEVNULL` 和 `CREATE_NO_WINDOW`，极易在 Windows 上挂死管道 |
| `src/octop/infra/utils/docker_env.py:62,82,95` | `docker` | 检查 Docker 沙箱可用性 | Windows Docker Desktop 未启动或卡住时易触发超时与弹窗 |
| `src/octop/infra/utils/runtime_packages.py:91,142` (`OCTOP_UV_BIN`) | `uv` / `pip` | 安装带 `requires` 依赖的插件 | 插件安装时调用 `uv`/`pip`，缺 `DEVNULL` / `CREATE_NO_WINDOW`，可能弹黑框或超时残留子进程 |
| `src/octop/infra/agents/settings/acp_host.py:337` | `powershell` / `pwsh` / ACP CLI | 打开 ACP 设置页检测外部 Agent CLI | 探测 npm/scoop shim 时存在 wrapper 派生孙进程风险 |
| `src/octop/infra/connectors/gateway/cli_install.py:106,425,495` & `cli_runner.py:38` | `npm` / 各类连接器 CLI | 安装或运行 CLI 连接器 | Windows 上 `npm.cmd` 是批处理 wrapper，超时后 `process.kill()` 不会杀掉底层的 `node.exe` |

**建议统一治理方案**：在 `src/octop/infra/utils/` 下沉淀一个极简、跨平台的 `run_subprocess_bounded(...)`（封装 `Popen` + `stdin=DEVNULL` + Windows `CREATE_NO_WINDOW` + 超时 `taskkill /F /T` 清理进程树），逐步替换上述探测类 `subprocess.run`。

---

### WIN-005：Windows 系统代理（SOCKS5）与 Electron / Python 环境变量割裂

- **现象**：
  1. 当用户 Windows 环境变量存在 `ALL_PROXY=socks5://...` 或 `HTTP_PROXY=socks5://...` 且 `NO_PROXY` 为空时，Python 标准库 `urllib.request.urlopen` 访问 `127.0.0.1` 会报 `<urlopen error unknown url type: socks5>`（影响 `infra/market/http.py`、`infra/skills/skillhub_market.py`、`infra/agents/experts/skillhub_market.py`）。
  2. `~/.octop/env` 中的 `NO_PROXY=127.0.0.1,localhost` 仅被 Python sidecar 读取，**Electron 主进程（`Octop.exe`）不会读取 `~/.octop/env`**。
  3. 部分库只认小写 `no_proxy`，需要同时配置 `NO_PROXY` 和 `no_proxy`。
- **建议修复**：
  - 在 `desktop/src/main/supervisor/process-tree.ts` 的 `buildSidecarEnv` 中，自动确保 `NO_PROXY` / `no_proxy` 包含 `127.0.0.1,localhost`；
  - 在 `infra/market/http.py` 与 `skillhub_market.py` 中，目标主机为回环地址（`127.0.0.1`/`localhost`/`::1`）时使用 `urllib.request.ProxyHandler({})` 绕过系统代理。

---

### WIN-006：Electron 启动 Sidecar 时未设置 `windowsHide: true`

- **位置**：`desktop/src/main/supervisor/sidecar.ts:54-60`、`desktop/src/main/supervisor/process-tree.ts:57-63`
- **现象**：`spawn(executable, args, { cwd, env, stdio: ["pipe", "pipe", "pipe"] })` 在 Windows 上未显式传 `windowsHide: true`，当子进程或其派生的控制台程序运行时，系统会为其分配 `conhost.exe`（本次排查在两个假死进程下都观测到了伴生的 `conhost.exe 0x4`）。
- **建议修复**：在 Windows 上给 `spawn` 补上 `windowsHide: true`。

---

## P2：中低风险与体验优化

### WIN-007：非 Git 仓库工作区仍静默触发 `/git/status`

- **位置**：`dashboard/src/pages/Agent/Workspace/components/WorkspaceDrawer.tsx:413`、`src/octop/api/routers/workspace_git.py:71`
- **现象**：用户日常不使用 Git，但打开工作区面板后前端就会静默请求 `/git/status`，后端在检查工作区目录是否存在 `.git` 之前就会先触发外部 `git` 二进制探测。
- **建议**：在 `workspace_git_status` 中，可结合产品需求评估是否在无 `.git` 时延迟探测，或保持现有一键修复后的缓存机制（已移出主事件循环且永不死锁）。

### WIN-008：外部二进制按需调用点统一加固

- **位置**：`src/octop/infra/backup/pg_dump.py`（`pg_dump`/`pg_restore`）、`src/octop/infra/db/sqlite_doctor.py`（`sqlite3`）、`src/octop/infra/utils/ollama_manager.py`（`ollama`）、`src/octop/infra/setup/self_update.py`（`uv`/`pip`）。
- **风险**：仅在用户主动触发对应管理操作时运行，频率较低，但同样建议统一补齐 `stdin=DEVNULL` 和 Windows `CREATE_NO_WINDOW`。

### WIN-009：内置 `skill-manager` 技能脚本未适配私有市场 `SKILL_MARKET_ORIGIN`

- **位置**：`src/octop/infra/agents/builtin_skills/skill-manager/scripts/manage_skills.py:114-125,325,599`
- **现象**：Agent 在对话中自主调用内置 `skill-manager` 搜索/安装技能时，脚本硬编码了 `skillhub.cn` 域名校验并尝试调用外部 `skillhub` CLI，未读取 `SKILL_MARKET_ORIGIN`。
- **建议**：后续如需要在私有市场/离线 Windows Desktop 环境下支持 Agent 对话内自主装技能，需将该脚本改为直连 `SKILL_MARKET_ORIGIN` 的 HTTP API。


## Windows Desktop 安装包制作相关记录

### Windows Desktop 安装包内置默认配置（`default-env.json`）

制作企业内部分发的 Windows Desktop 安装包时，可通过 `vcarbuild/build-windows-desktop.ps1 -DefaultEnvFile <json>`（参考模板 `vcarbuild/default-env.private-market.example.json`）把 `OCTOP_PORTAL_ORIGIN`、`OCTOP_MARKET_REMOTE_ORIGIN`、`SKILL_MARKET_ORIGIN`、`SKILLSET_ORIGIN` 及 `NO_PROXY` 打入 `resources/default-env.json`，安装后开箱即用。

Desktop 端生效优先级（从高到低）：
1. **Desktop Shell 固定键**（`OCTOP_HOME`、`OCTOP_PORT`、`OCTOP_DESKTOP_SHELL` 等，不可被覆盖）
2. **`~/.octop/env`**（后端启动时 `apply_env_file` 覆盖进程环境变量；注意若旧机器 `~/.octop/env` 里手写过 `OCTOP_PORTAL_ORIGIN` 或 `NO_PROXY`，会整体覆盖对应键，请在其中保留内网市场域名）
3. **宿主系统/用户环境变量**（包括显式设为空字符串，例如 `OCTOP_PORTAL_ORIGIN=""` 关闭远程目录）
4. **安装包内置 `resources/default-env.json`**（其中 `NO_PROXY` 会与宿主已有值去重合并）
5. **公网默认值**（`https://octop.cloud` / `https://download.octop.cloud` / `https://api.skillhub.cn`）