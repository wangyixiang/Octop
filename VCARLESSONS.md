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

---

## Lesson 3：Windows Desktop 首次创建专家即整进程假死（stdin 阻塞读 + UCRT fd 锁 + loader lock）

- **日期**：2026-12-16
- **影响面**：Octop Windows Desktop 1.0.3b12；sidecar 启动后**首次创建专家**（触发进程内第一次 `import numpy`）时整个后端冻结：`/api/health` 与所有 API 超时，前端（如「个性化 / 技能」页）一直停在骨架屏，sidecar 进程 CPU=0%。
- **关联代码**：`src/octop/launch.py`（`_start_stdin_shutdown_watcher`）、`src/octop/infra/utils/subprocess_io_win.py`、`tests/unit/test_launch_deferred.py`

### 1. 现象与现场定位

1. sidecar PID 7340 监听 64429/54734：TCP 能连上但永远无响应（连 `/api/health` 都超时）；`octop.log` 最后一条停在 `18:31:50` 的 `langchain_openai` 警告，前一行正是 `Agent 9PVRSK: seeded expert template 'general-assistant'`；进程总 CPU 增量 0。
2. `py-spy dump` 两个关键线程：
   - `MainThread`（asyncio 事件循环）：`Condition.wait → Event.wait → Thread.start (threading.py:999)` ← `anyio.run_sync_in_worker_thread` ← FastAPI `solve_dependencies`（同步依赖 `get_server` 走线程池）——主线程在等新 anyio worker 线程的 `_started` 事件；
   - `asyncio_0`（`asyncio.to_thread` 的 executor 线程）：`HarnessAgentManager.create_agent → HarnessAgent._build_graph → deepagents.create_deep_agent → append_prompt_caching_middleware → _create_bedrock_prompt_caching_middleware → import langchain_aws → langchain_aws.embeddings.bedrock:7 → import numpy → numpy/_core/multiarray.py:11 → ExtensionFileLoader.create_module` 永久卡住。
3. 用 dbghelp `StackWalk64` 对两个线程做 native 栈展开（关键证据）：
   - 导入线程 7428：
     ```text
     ntdll!ZwWaitForAlertByThreadId
     ntdll!RtlSleepConditionVariableCS
     ucrtbase!_fstat64 (0x9c650→0x2a810，锁等待在内部 0x2adb4)
     libscipy_openblas64_...dll 静态初始化 (DllMainCRTStartup → static init 0x12d22ee → 0x12b6470 → 0x12c1f50)
     ntdll loader (LdrLoadDll)
     KERNELBASE!LoadLibraryExW+0xff
     python312!_imp.create_dynamic → importlib
     ```
   - `octop-stdin-shutdown` 线程 5488：`KERNELBASE!ReadFile` ← ucrtbase `_read`（0x7b70：0x7c00 拿 fd 0 lowio 锁 → 0x7c1e `_read_nolock` → 0x7c43 解锁，永远到不了）← `_Py_read`。

### 2. 四层根因叠加

1. **Electron 壳运行期一直开着 stdin 管道**：`desktop/src/main/supervisor/process-tree.ts:31-32` 设置 `OCTOP_SHELL_SHUTDOWN_STDIN=1`，`sidecar.ts:57` 以 `stdio: ["pipe","pipe","pipe"]` 启动 sidecar；仅 `stop()` 时才 `child.stdin?.end()`（`sidecar.ts:134`）。Windows 上 `signalTree` 的 `SIGTERM` 不做事（taskkill 不带 `/F` 无法通知无控制台 Python），stdin EOF 是 Windows 唯一优雅退出通道。
2. **Octop 的 stdin 监视线程把 fd 0 长期锁死**：`launch.py:_start_stdin_shutdown_watcher` 起 `octop-stdin-shutdown` daemon 线程做 `buf.read(1)`。Windows 上 Python buffered read 走 UCRT `_read`，**阻塞在 ReadFile 期间持续持有 fd 0 的 lowio 锁**；UCRT `_fstat64(0)` 需要同一把锁 → 永久等待。
   - **注意**：直接改用 Win32 `ReadFile` 绕开 UCRT 锁**也无效**：UCRT `_fstat64` 对 pipe 句柄会调用 `PeekNamedPipe`，而同一 pipe 句柄上挂着同步 `ReadFile` 时，`PeekNamedPipe` 会在 `ntdll!ZwFsControlFile` 阻塞（已实测）。必须消除“长时间挂起的同步读”本身。
3. **numpy 的 OpenBLAS DLL 在静态初始化时探测 stdin**：首次创建专家 → `deepagents` 无条件 `import langchain_aws` → `import numpy` → 加载 `numpy.libs/libscipy_openblas64_...dll`（MinGW-w64/winpthreads 构建）。其 DLL 静态初始化（MinGW CRT stdio 缓冲初始化，依次探测 fd 0/1/2）会调用 `_fstat64(0, ...)` → 撞上 fd 0 锁/挂起读 → 卡死。
4. **Windows loader lock 放大到整进程**：上述 import 发生在 `LoadLibraryExW` 内部 → 该线程持有 loader lock。此时事件循环处理请求（FastAPI 同步依赖）需要 `Thread.start()` 新线程；新线程在 `LdrInitializeThunk` 做 `DLL_THREAD_ATTACH` 同样要 loader lock → 永远卡住 → `_started` 永不置位 → 主线程永远等 → uvicorn 事件循环冻结 → 所有 API 超时 → 前端骨架屏。
   - 此时 **GIL 其实已释放**（CPython 3.12 `_PyImport_FindSharedFuncptrWindows` 在 `LoadLibraryExW` 外 `Py_BEGIN_ALLOW_THREADS`；py-spy 里各线程 `owns_gil=False`）。这不是“C 扩展持 GIL 的竞态”，而是确定性的锁顺序死锁。

### 2.5 为何看似“概率发生”（为什么部分干净机器未触发）

该问题**不是随机概率事件，而是确定性条件触发**——必要条件是 **`octop-stdin-shutdown` 线程抢在进程内第一次 `import numpy`（加载 OpenBLAS DLL）之前锁死 fd 0**。不同机器/操作路径是否命中，取决于以下差异：

1. **启动时序差（老机器重启免疫，首启新机最易中招）**：`launch.py` 先执行 `await srv.start()` → `AgentManager.boot()`（`agents/manager.py:812-818`）自动启动库中已有专家，全部结束后才在第 299 行启动 `_start_stdin_shutdown_watcher`。
   - **已配好模型且已有专家的机器重启时**：`boot()` 阶段就会 `_start_agent` → 提前完成 `import numpy` 与 OpenBLAS `DllMain` 静态初始化（进程生命周期仅执行一次）；随后再启动 stdin watcher 不会再触发卡死。
   - **全新干净机器（走完首启向导配好模型、未重启即建专家）**：`srv.start()` 阶段无运行中专家，`numpy` 尚未导入；watcher 先锁死 fd 0，随后用户在页面首次创建专家才触发第一次 `import numpy` → **100% 死锁**。
2. **同样是干净机器，未触发的常见原因**：
   - **操作顺序 / 中途重启**：配完模型或建完初始记录后若重启过一次客户端，重启后即落入第 1 点的安全路径；若尚未配置 LLM Provider 就建专家，`manager.py:4577` 检测到 `shared_factory is None` 会提前返回，不会进入 `_build_graph()` / `import numpy`。
   - **其他路径提前导入了 `numpy`**：若启动期（watcher 启动前）任何模块（如本地知识库 Embedding/OCR 检测或插件）先执行了 `import numpy`，OpenBLAS DLL 已完成静态初始化，后续建专家不再卡死。
   - **打包依赖差异**：不同构建版本若未包含 `langchain_aws` 或 `numpy` wheel 未使用会探测 fd 0 的 MinGW-w64 OpenBLAS 构建，不会触发 `_fstat64(0)`。
   - **启动方式差异**：仅 Electron Desktop 壳子启动 sidecar 时同时设置 `OCTOP_SHELL_SHUTDOWN_STDIN=1` 且 `stdio: ["pipe", ...]`（`process-tree.ts:32`）；命令行直接 `octop run` 不启 watcher，不会触发。

### 3. 复现与验证

- 最小复现（同一 sidecar runtime）：子进程保持 stdin 管道开着，起线程 `sys.stdin.buffer.read(1)`，再 `import numpy` → 必挂（py-spy 栈与线上一致）；没有监听线程的对照进程 0.2s 成功。直读 Win32 `ReadFile` 的变体同样挂（`PeekNamedPipe → ZwFsControlFile`）。
- 修复后同一场景：stdin 管道保持打开时 `import numpy` 0.12s 成功；关闭 stdin 后约 0.4s 内触发 EOF 回调并正常退出（rc=0）。

### 4. 修复方案

- `src/octop/launch.py`：Windows 分支不再阻塞读 stdin，改为每 0.25s 用 `PeekNamedPipe` 轮询（`stop_event.wait(0.25)`，停止时立即醒来）；pipe 对端关闭（EOF）或句柄不可用时触发原有 `on_eof` 优雅退出流程；非 pipe 的 stdin 不启动 watcher；POSIX 分支保持原阻塞读不变。
- `src/octop/infra/utils/subprocess_io_win.py`：新增 `stdin_pipe_closed_windows(stream) -> bool | None`：
  - 先用 `GetFileType` 确认是 `FILE_TYPE_PIPE`（否则返回 `None`）；
  - 用 `PeekNamedPipe` 探测（不发起任何 pending 同步 I/O）；若管道缓冲区已有未读字节（`avail > 0`），先非阻塞排空已缓冲字节再复查 `PeekNamedPipe`（避免写端先写数据再关闭时 `PeekNamedPipe` 持续返回 `True` 而漏检 EOF），最终返回 `False`（仍打开）/`True`（对端关闭或句柄失效，含 `ERROR_BROKEN_PIPE=109` / `ERROR_PIPE_NOT_CONNECTED=233`）。
- `tests/unit/test_launch_deferred.py`：新增 Windows-only 回归测试 `test_stdin_shutdown_watcher_leaves_no_pending_read_on_windows`：watcher 运行时从另一个线程调用 `os.fstat(r_file.fileno())`（UCRT `_fstat64`）与 `stdin_pipe_closed_windows` 必须立即返回（若退回阻塞读会卡住失败），并覆盖“写端先写字节再关闭”“启动前已关闭”“非 pipe 流不启 watcher”边界场景。

### 5. 工程硬规则（后续必须遵守）

- **规则 1**：Windows 上**禁止**在后台线程里对 sidecar 的 stdin（及任何会被其他代码 stat/peek 的 pipe）做长期阻塞读（`buf.read(1)`、`ReadFile`）。监听关闭应使用 `PeekNamedPipe` 轮询或事件驱动，确保进程生命周期内**不留下 pending 同步 I/O**；同时保留现有 `child.stdin.end()` 的 EOF 退出协议，不要禁用 watcher（Windows `signalTree` 没有其他优雅退出手段）。
- **规则 2**：不要把“改用 Win32 `ReadFile` 直读 stdin”当作 UCRT fd 锁的修法——UCRT `_fstat64(pipe)` 内部会 `PeekNamedPipe`，同句柄挂起同步读仍会让它在 `ZwFsControlFile` 阻塞。必须消除 pending 读本身。
- **规则 3**：排查 Windows Desktop 假死时，按以下顺序取证，不要靠猜：
  1. 测 `/api/health` 是否超时 + 进程 CPU 是否 0%；
  2. `uvx py-spy dump --pid <sidecar_pid>` 看主线程与卡住的 executor 线程（是否停在 `_imp.create_dynamic` / `Thread.start`）；
  3. 若栈显示在 `LoadLibraryExW` 里，做 native 栈展开/线程探测确认等待点（常见为 UCRT `_fstat64`/`PeekNamedPipe`/`RtlSleepConditionVariableCS`），并注意 `owns_gil=False` 时**不要**误判为 GIL 被 C 初始化持有。
- **规则 4**：Windows 上任何会在 DLL 静态初始化里调用 `_fstat64(0/1/2)`/`_isatty` 的第三方原生库（MinGW-w64 CRT、OpenBLAS 的 `libscipy_openblas64_*.dll` 等）都可能与长期占用 stdin 的线程互相卡死；相关 watcher 的测试必须覆盖“watcher 运行时其他线程能无阻塞地 peek/fstat stdin 且 import 原生扩展不挂”，不能只测“写端关闭能触发退出”。
- **规则 5**：`deepagents` 每次建 agent 图都会无条件 `import langchain_aws`（进而 `import numpy`），调用链上任何新引入的“后台线程阻塞 I/O”都可能把它变成整进程死锁；新增后台阻塞 I/O 线程时按 Windows 管道/CRT 语义做专项评审。
