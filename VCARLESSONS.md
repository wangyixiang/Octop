# VCAR Engineering Lessons Learned

记录在 Octop（尤其是 Windows Desktop 版）实战排查与架构演进中踩过的关键工程教训，供后续开发与 Code Review 强制对照。

---

## Lesson 1：Windows Desktop Sidecar 永久假死（`subprocess.run` 超时二次 `communicate()` 死锁）

- **关联分支**：`fix/OctopDesktopGitBinaryHangUP`
- **日期**：2026-12-15
- **影响面**：Octop Windows Desktop 1.0.3b12，运行几分钟后即使静止在主页，后端也会彻底假死，连 `/api/health` 超时无响应，前端全页卡骨架屏并最终报 `fetch failed`。

### 1. 现象与现场定位

1. Electron 前端所有 `/api/*` 请求超时，但 `Octop.exe` 自身未卡死；直接绕过代理请求 sidecar 的 `GET http://127.0.0.1:<port>/api/health`（纯内存 `async def`）同样无限超时，sidecar `python.exe` CPU 停在 0%。
2. 使用 `uvx py-spy dump --pid <sidecar_pid>` 抓取到 `MainThread`（uvicorn 主事件循环）的死锁堆栈：
   ```text
   workspace_git_status (octop/api/routers/workspace_git.py:188)
     -> _git_target (octop/api/routers/workspace_git.py:71)
     -> resolve_git_binary (octop/infra/git/binary.py:122)
     -> _probe (octop/infra/git/binary.py:43)
     -> run (subprocess.py:559)
     -> Popen.communicate (subprocess.py:1209)
     -> Popen._communicate (subprocess.py:1628) -> Thread.join()
   ```
3. 同时在系统中抓到僵死的孤儿孙进程与控制台宿主：
   - 孤儿进程：`D:\Git2512\ucrt64\bin\git.exe --version`（其父进程 `D:\Git2512\cmd\git.exe` 已被 `kill()` 死亡，但它仍存活并持续占用继承来的 stdout/stderr 管道句柄）；
   - 伴生进程：`conhost.exe \??\C:\WINDOWS\system32\conhost.exe 0x4`。

### 2. 三重根因叠加

1. **Python 标准库在 Windows 上的 `subprocess.run(..., timeout=N)` 死锁陷阱**（`Lib/subprocess.py:551-559`）：
   - 当子进程超时时，Python 只执行 `process.kill()` 杀掉**直接子进程**（例如 44KB 的 `Git\cmd\git.exe` wrapper），**不会杀死它派生出来的孙进程**（4.4MB 的 `ucrt64\bin\git.exe`）。
   - 紧接着在 Windows 分支上，Python 会再次调用**不带 timeout 的 `process.communicate()`**（第 559 行）等待 `_readerthread` 读完 stdout/stderr。只要孙进程仍持有管道句柄不退出，`stdout_thread.join(None)` 就会**永久阻塞**。
2. **缺少 `stdin=subprocess.DEVNULL` 与 `creationflags=subprocess.CREATE_NO_WINDOW`**：
   - Electron sidecar 启动了 `octop-stdin-shutdown` 线程持续阻塞读 `sys.stdin`（用来感知壳子退出）。子进程不设 `stdin=DEVNULL` 会继承这份 `stdin` 管道；Windows 上不设 `CREATE_NO_WINDOW` 会拉起 `conhost.exe`，更容易造成控制台/管道继承卡死。
3. **在 `async def` 路由中直接同步执行子进程**：
   - `workspace_git.py:_git_target()` 是 `async def`，直接同步调用了 `resolve_git_binary()`，没有通过 `await asyncio.to_thread(...)` 卸载到线程池。结果一旦 `_probe` 卡死，整个 uvicorn `MainThread` 事件循环被一起拖死，连 `/api/health` 都无法调度。

### 3. 修复方案

1. `src/octop/infra/git/binary.py`：
   - `_probe()` 显式传 `stdin=subprocess.DEVNULL` 和 Windows `creationflags=subprocess.CREATE_NO_WINDOW`；
   - 改用 `subprocess.Popen` 显式管理超时：超时后在 Windows 上用 `taskkill /F /T /PID <pid>` 杀掉整个进程树，显式关闭 `stdout`/`stderr` 管道并用有界 `wait(timeout=1)` 回收，**绝不执行无超时的二次 `communicate()`**；
   - `_cache` 增加 `threading.Lock`，支持并发 `to_thread` 安全调用。
2. `src/octop/infra/git/target.py`：
   - `HostGitTarget.run()` 补齐 `stdin=asyncio.subprocess.DEVNULL`、`creationflags=subprocess.CREATE_NO_WINDOW`，并在超时时清理整个 Windows 进程树且使用有界 `wait_for(proc.wait(), timeout=2.0)`。
3. `src/octop/api/routers/workspace_git.py`：
   - `_git_target()` 改为 `await asyncio.to_thread(resolve_git_binary, _configured_git(server))`。

### 4. 工程硬规则（后续必须遵守）

- **规则 1**：在 `async def` 路由/协程中，**严禁**直接同步调用 `subprocess.run` / `Popen` 或任何可能触发子进程的探测函数，必须使用 `asyncio.create_subprocess_exec` 或 `await asyncio.to_thread(...)`。
- **规则 2**：Windows 下启动任何非交互式子进程（探测 `--version`、执行 CLI 工具等），**必须**显式传入 `stdin=subprocess.DEVNULL`（或 `asyncio.subprocess.DEVNULL`）与 `creationflags=subprocess.CREATE_NO_WINDOW`。
- **规则 3**：在 Windows 上对可能存在 wrapper/shim（如 `Git\cmd\git.exe`、`.cmd`/`.bat`、Scoop/npm shim）的外部命令设置超时时，**不要依赖 `subprocess.run(..., timeout=...)` 的默认回收**；必须使用 `Popen` + 超时后 `taskkill /F /T /PID` 杀进程树并关闭管道，避免陷入 `subprocess.py:559` 永久死锁。
- **规则 4**：排查 Python 后端假死时，优先测试纯内存 `/api/health` 是否超时；若 `/api/health` 超时且 CPU=0%，立即用 `uvx py-spy dump --pid <pid>` 抓主线程堆栈，几秒即可定位确切阻塞行，不要盲猜。

---

## Lesson 2：Windows 系统 SOCKS5 代理导致 `127.0.0.1` 请求失败

- **日期**：2026-12-15
- **场景**：Windows 机器开启了全局环境变量代理（`ALL_PROXY=socks5://127.0.0.1:21080`、`HTTP_PROXY=socks5://...`、`NO_PROXY` 为空），Octop 访问本机私有市场 `http://127.0.0.1:9000` 时：
  - Python 标准库 `urllib.request.urlopen` 报错：`<urlopen error unknown url type: socks5>`；
  - `httpx` 默认 `trust_env=True` 时报错：`ImportError: Using SOCKS proxy, but the 'socksio' package is not installed`。

### 教训与规范

1. 在 Windows 本机联调/使用 `~/.octop/env` 对接本机服务时，务必同时配置大小写回环白名单：
   ```ini
   NO_PROXY=127.0.0.1,localhost
   no_proxy=127.0.0.1,localhost
   ```
2. 面向 `127.0.0.1` / `localhost` 的 CLI 工具或内部 HTTP 客户端，默认应对回环地址禁用代理（如 `httpx.Client(trust_env=False)`），避免受宿主机代理环境变量干扰。
