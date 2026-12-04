# OkamiBox Deployer（PC 部署器 · 独立仓库）

> 这是 **OkamiBox 的 PC 端部署器**独立仓库，只放"装机/回滚/卸载"这一套东西。
> 主程序源码在另一个仓库：[Okami-ds/OkamiBox](https://github.com/Okami-ds/OkamiBox)

## 这是什么

在 Windows 上双击一个 exe，把 OkamiBox 安装到 DJI Action 5 Pro（高通 QCS8550、aarch64、glibc 2.35、root adb）上，并提供回滚/卸载。

| 能力 | 入口 |
|---|---|
| 图形界面（WPF） | `dist\OkamiBoxDeployer.exe`（双击，无黑框） |
| 命令行 | `deploy\OkamiBox-Deploy.ps1`、`tools\install.ps1` / `rollback.ps1` / `uninstall.ps1` |
| 自检 | `deploy\selftest\run-selftest.ps1`（用 `fake-adb.ps1` 模拟设备，不连真机也能跑） |

## 环境要求

- Windows 10 / 11（自带 .NET Framework 4.x 与 Windows PowerShell 5.1）
- 一台能用 **adb** 连接的相机（USB 调试已授权）
- **不需要** .NET SDK / Node / Python；`dist\OkamiBoxDeployer.exe` 是 6 KB 原生启动器，只依赖系统自带的 .NET Framework

## 快速开始

1. 把相机用 USB 连上电脑，`adb devices` 能看到设备；
2. 双击 `dist\OkamiBoxDeployer.exe`；
3. 在界面里选设备 → 安装（会依次做：预检 → 推送 payload → chmod → 校验 → 起服务）；
4. 想退回原厂：界面里点"回滚"，或用 `tools\rollback.ps1`。

命令行等价用法：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\install.ps1 -Serial <设备序列号>
```

## 目录结构

```
deploy/
  OkamiBox-Deploy.ps1        # 命令行部署入口
  OkamiBoxDeployer.cmd       # 双击备用入口（会闪一下黑框）
  manifest.json              # 唯一清单：装哪些文件、装到哪、权限多少
  gen/generate.ps1           # 由 manifest.json 生成 install-manifest.g.ps1
  lib/common.ps1             # 公共函数（路径解析、adb 封装、故障对象）
  ui/Deployer.ps1            # WPF 界面（50 KB）
  ui/main.xaml / theme*.xaml # 界面布局与主题
  device/*.sh                # 设备端执行脚本（apply / rollback / uninstall / lib）
  selftest/                  # fake-adb + 自检
  launcher/DeployerLauncher.cs  # dist\OkamiBoxDeployer.exe 的源码
  fonts/ config/             # 随包字体与默认配置
tools/
  install.ps1 rollback.ps1 uninstall.ps1 enable-okbox-command.ps1
build/
  okamibox okamid okhelp     # 打包进仓库的构建产物（= 本仓库能装的版本）
  BUILD_ID build-info.txt
dist/
  OkamiBoxDeployer.exe       # 6 KB 启动器：无窗口拉起 deploy\ui\Deployer.ps1
```

## 关于 `build/` 里的二进制

本仓库**自带一份可安装的构建产物**，所以不 clone 主仓库也能直接装机。

想换版本：把主仓库 `tools\build.ps1` 产出的 `build\okamibox`、`okamid`、`okhelp` 覆盖进来，更新 `BUILD_ID`，提交即可。

## 重建启动器 exe（可选）

系统自带 `csc.exe` 即可，无需 SDK：

```powershell
& "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe" `
  /nologo /target:winexe /platform:anycpu /optimize+ `
  /r:System.Windows.Forms.dll `
  /out:dist\OkamiBoxDeployer.exe deploy\launcher\DeployerLauncher.cs
```

## 与主仓库的边界

| 仓库 | 放什么 |
|---|---|
| **OkamiBox**（主仓库） | 源码（`src/`）、构建（`tools\build.ps1`）、文档（`docs/`）、辅助工具 okhelp（`tools/okhelp/`） |
| **OkamiBox-Deployer**（本仓库） | 只放"装机这一套"：`deploy/` + `tools\install|rollback|uninstall` + 可装二进制 |

主仓库里的 `deploy/` 仍然是权威源；本仓库是它的一份**可独立分发的快照**（加上了 `build/` 载荷和启动器）。两边同步方式：主仓库改动 `deploy/` 后，把目录覆盖过来提交。

## 许可

与主仓库保持一致；仅供个人设备调试使用，刷机/改系统有风险，请先备份。
