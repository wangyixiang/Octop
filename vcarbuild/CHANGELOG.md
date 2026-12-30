# VCARSYSTEM 企业版构建变更记录

版本号格式：`<上游 Octop 版本>-<vcarbuild/BUILD_VERSION>`（例如 `1.0.3-vc.8`）。
上游版本由根目录 `pyproject.toml` 决定；每次发企业版只需递增 `vcarbuild/BUILD_VERSION` 并在本文件顶部追加一节。

## 1.0.3-vc.8 (2026-12-29)

基于上游 Octop `1.0.3` 累计的企业定制改动：

- **构建版本标识**：新增 `vcarbuild/BUILD_VERSION`、`vcarbuild/CHANGELOG.md` 与桌面壳 `buildTag` 透传，在侧边栏徽标、关于弹窗、启动页、日志及安装包文件名统一显示 `1.0.3-vc.8`（`vcarbuild/build-windows-desktop.ps1`、`desktop/src/main/app-version.ts`、`desktop/src/main/index.ts`）。
- **预置对话模型提供商**：新增 `VCARSYSTEM` 预置提供商（排在列表首位，复用 Magpie 协议，固定地址 `https://vcarollmgw.vcarsystem.com/v1`，配 VCARSYSTEM 图标）（`src/octop/infra/agents/providers/presets.py`、`dashboard/src/assets/providers/`）。
- **品牌视觉替换**：替换浅色/深色横版 Logo、启动页 Logo 与 3 张吉祥物图像（`dashboard/public/`、`src/octop/dashboard/`、`desktop/src/renderer/src/assets/`）。
- **默认关闭桌面端更新**：关闭 Electron 桌面壳的自动更新检查与安装升级，防止用户误升级到官方公网版本（`desktop/src/main/index.ts`）。
- **私有市场默认环境配置**：新增 `vcarbuild/default-env.private-market.json` 并在打包脚本中支持通过 `-DefaultEnvFile` 注入 `resources/default-env.json`。
- **Windows 桌面安装包与 Collector 集成**：新增一键构建脚本 `vcarbuild/build-windows-desktop.ps1`，支持打包内置 `octop-collector`。
- **Windows 稳定性修复**：修复 Windows 下 `stdin` 阻塞死锁与 `git` 子进程死锁问题。
