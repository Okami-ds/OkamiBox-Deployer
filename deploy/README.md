# 部署器（deploy/）说明与真机验证清单

> 归属：svcdeploy（部署与发布）。代码真相源：`deploy/manifest.json`。
> 文档真相源是 `docs/40-DEPLOY.md`（architect）；本文件是**执行手册**，与 docs 冲突时以 docs 为准并请提 issue 给 architect。

---

## 0. 三十秒版

```powershell
# PC（Windows 10/11 自带 PowerShell 5.1，不需要装任何运行时）
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1        # 交叉编译 -> build\okamibox build\okamid build\BUILD_ID
powershell -NoProfile -ExecutionPolicy Bypass -File tools\install.ps1 -DryRun   # 预检，不写设备
powershell -NoProfile -ExecutionPolicy Bypass -File tools\install.ps1           # 安装
powershell -NoProfile -ExecutionPolicy Bypass -File tools\rollback.ps1          # 回滚到上一版
powershell -NoProfile -ExecutionPolicy Bypass -File tools\uninstall.ps1         # 卸载（-Purge 连备份一起删）
powershell -NoProfile -ExecutionPolicy Bypass -File tools\package.ps1           # 打 dist\OKBOX-<date>-<seq>.zip

# 图形界面（WPF，零安装；详见 §10）
deploy\OKBOXDeployer.cmd                                                # 双击即可
powershell -NoProfile -STA -ExecutionPolicy Bypass -File deploy\ui\Deployer.ps1   # 或显式启动
```

设备侧目录（**不是** `/blackbox/upgrade/`，那是 DJI OTA 槽）：

```
/blackbox/okamibox/
├── current -> versions/<seq>     # 原子切换点（symlink）
├── versions/<seq>/               # 每个版本的完整快照（含 _abs/ 下的 unit、conf 快照）
├── backup/<prevSeq>/             # 升级时自动生成的上一个版本恢复点
├── upgrade/staging/              # adb push 的暂存区（每次安装先清空，幂等）
├── state/{seq,last_good_seq,status.json,status.env,intent.journal,deploy.journal}
├── log/{okamibox.log,deploy.log}
├── VERSION                       # product/build_id/seq/manifest_sha256/installed_at/installer
└── deploy/                       # 设备侧脚本（apply/rollback/uninstall/lib/落点表）
```

---

## 1. 单一清单源（BRIEF §6.1）

**改文件、改目标路径、改权限，只改 `deploy/manifest.json` 一处。**

```
deploy/manifest.json                      ← 唯一清单源（人改这里）
        │  deploy/gen/generate.ps1        ← 生成器（幂等；内容不变不落盘）
        ├─-> deploy/gen/generated/install-manifest.g.ps1   ← PC 侧落点表（install/rollback 读）
        └─-> deploy/gen/generated/install-manifest.g.sh    ← 设备侧落点表（随包推到设备）
```

- 两个生成物文件头都写「自动生成，勿手改」+ 清单 sha256。
- `generate.ps1 -Check` 校验"生成物 == 清单"，不一致非零退出（CI/构建闸门）。
- `tools\install.ps1`、`tools\build.ps1` 启动时会自动 `-Check` 并在需要时重新生成；如果加载到的生成物 sha256 与清单不一致，**直接失败**而不是继续装。
- 设备侧 `deploy-apply.sh` 强制要求 staging 里有 `deploy/install-manifest.sh`，缺失即失败（不在 sh 里再抄一份文件表）。

验证「改一处就够」：`deploy\selftest\run-selftest.ps1` 的 `SEL-02`——它复制清单、只改一个 `dst`、重新生成，然后断言生成物里出现新路径且不再出现旧路径。

---

## 2. 安装流程（`tools/install.ps1`）

| # | 步骤 | 失败退出码 | 失败时会告诉你 |
|---|---|---|---|
| 1 | `manifest` 清单校验 + 生成落点表 | 3 | 哪一项不合规（`schema`/`mode`/禁止前缀/重复 id…） |
| 2 | `source` 本地源文件：存在性/非空/ELF aarch64/脚本 shebang/LF/跨层契约断言 | 5 | 哪个文件、期望什么、实际什么 |
| 3 | `adb` adb 可用 + 设备在线（`device` 状态） | 4 | 看到了哪些 serial、状态是什么 |
| 4 | `device` 型号白名单（AC204）+ 必需命令探针 | 4 | 实际型号、缺哪个命令 |
| 5 | `space` 剩余空间（载荷×2 + 安全余量） | 4 | 剩余多少、需要多少 |
| 6 | `writable` 安装根可写（mkdir + `test -w` + touch 探针） | 4 | 只读挂载还是权限 |
| 7 | `staging` 本地组装 payload + 生成 `PAYLOAD.md5`/`BUILD_ID` | 5 | 组装时内容变化（复制损坏） |
| 8 | `push` 逐文件 `adb push` | 6 | 哪个文件、设备侧路径、adb 原始输出尾部 |
| 9 | `verify` **逐个** `chmod` -> `stat -c %a` 回读 -> `md5sum` 回读比对 | 7 | 哪个文件、期望权限/md5、实际值 |
| 10 | `switch` 设备侧 `deploy-apply.sh`：备份上一版 -> 原子切换 -> 落 abs 文件 -> 写 VERSION/seq -> 自检 | 8 | 设备侧 `OK-ERR/OK-EXPECT/OK-ACTUAL` 原始行 |

要点：

- **`adb push` 丢可执行位**是设备上的已知事实（BRIEF §1）。所以每个文件都 `chmod` + **回读**，回读不一致即失败，绝不"设了就当成功"。
- `stat -c %a` 不可用时 `lib.sh` 会退到解析 `ls -ld`，**读不到就失败**（不允许"读不到当通过"）。
- 安装**不自动启动 UI**（避免安装到一半抢屏）。需要时 `adb shell systemctl start okamibox.service`，或 `-Start`。
- 安装完成后 `deploy-apply.sh` 会尝试把 `okhelp`、`okamibox` 链到 `/usr/local/bin`（`okhelp` 的源优先 `<root>/bin/okhelp`，正式副本缺失时才退回 `/tmp/okhelp`）；失败只 WARN，不影响安装。这样设备上可以直接敲 `okhelp`。
- 退出码表见 `deploy/lib/common.ps1` 的 `$OkExit`；`0` 只在**全部步骤成功**之后返回，没有中间 `exit 0`。

---

## 3. 幂等（BRIEF §6.3）

同一份 `BUILD_ID` 装两遍，第二遍：

| 现象 | 保证方式 |
|---|---|
| `seq` 不变 | `deploy-apply.sh` 比对 `versions/<cur>/.build_id`，相同则复用 `cur`（plan 模式 `reuse`） |
| 不新建版本目录 | 同上，直接就地覆盖 `versions/<cur>/` |
| 不产生 `.bak-2` | 备份目录名固定为 `<prevSeq>`，重装同版本时**不重建备份**（代码里没有任何 `-2` 后缀） |
| 不重复追加 crontab | 安装器**从不**写 crontab（`idempotency.cronAllowed=false`），并检查到残留会 WARN |
| staging 不累积垃圾 | 设备暂存目录固定为 `upgrade/staging`，每次安装前 `rm -rf` |

验证：`SEL-10`（二装后 seq 不变、版本目录数=1、无 `.bak-2`、adb 日志里无 `crontab`）。

---

## 4. 回滚（BRIEF §6.5）

```powershell
powershell ... -File tools\rollback.ps1            # 回到「小于当前 seq 的最大备份」
powershell ... -File tools\rollback.ps1 -List      # 看有哪些备份
powershell ... -File tools\rollback.ps1 -Seq 3     # 回到指定版本
```

设备侧 `deploy-rollback.sh`：校验 `backup/<seq>/BACKUP.md5` -> 用备份覆盖 `versions/<seq>` -> 原子切换 -> 恢复 abs 文件（unit/conf）-> 写回 `seq` + `last_good_seq` -> **回滚后自检**。
自检失败时它会**自动把 current 与 seq 复位到回滚前版本**再非零退出（不把设备留在半死状态），并打印 `OK-REMEDY`。

验证：`SEL-11`（升级生成 `backup/1`）、`SEL-12`（回滚后 seq/current/VERSION/自检）、`SEL-13`（回滚到不存在的版本必须失败）。

---

## 5. 故障演练：五种失败怎么造、看到什么

本机无真机，用 `deploy/selftest/fake-adb.ps1` 的场景开关复现（`$env:FAKE_ADB_SCENARIO`）：

| 场景 | 造法 | 期望 |
|---|---|---|
| 设备离线 | `-Scenario offline`（`adb devices` 空表） | exit **4**，`没有可用的设备（device 状态）` + 实际列表 |
| 空间不足 | `-Scenario freespace-small`（`df` 只剩 4 MB） | exit **4**，`剩余空间不足` + 期望/实际字节 |
| 源文件缺失 | 清单里 `src` 指向不存在（SEL-03 造变体清单） | exit **5**，`缺少必需源文件（1 个）：bin.okamibox` + 路径 |
| md5 不符 | `-Scenario md5-corrupt`（设备侧 md5 被改） | exit **7**，`传输后内容不一致（md5 不符）` + 期望/实际哈希 |
| 目标只读 | `-Scenario readonly` / `chmod-fail` | exit **4**（`test -w` 失败）或 **7**（chmod 失败），并指出只读 |

一条命令全跑：`powershell -File deploy\selftest\run-selftest.ps1`（16 个用例，含上述五种 + 幂等 + 回滚 + ELF/契约断言）。

> **诚实边界**：SIM 用文件记录模拟权限位与 symlink（Windows 没有 POSIX 权限语义）。SIM 全绿只证明"流程与失败传播正确"，**不证明**真机上的 `chmod 755` 与 `ln -s` 原子切换可用——那两条必须按 §7 在真机上验一次。

---

## 6. 打字与编码陷阱（已经踩过的坑）

1. **`.ps1` 必须带 UTF-8 BOM**：PowerShell 5.1 对无 BOM 的脚本按 ANSI(GBK) 解析，中文注释会让引号错位、整脚本语法错误。
2. **`.sh` 必须 LF**：CRLF 的 shell 脚本在设备上会 `: not found`。
3. **生成的 `.sh` 首行必须是 `#!/bin/sh`，且必须 `set -u`**（qa 的 `SH-03` 会查"失败必须能中断"）。它是被 `source` 的数据文件，`set -u` 也顺带保护调用者。
4. 归一/检查：`powershell -File deploy\gen\normalize-encoding.ps1 [-Check]`；引导脚本 `deploy\gen\stamp-bom.ps1` 自身是纯 ASCII（保证在补 BOM 之前也能被 PS 5.1 解析）。
5. `tools\zig\` 与 `build\` 下的第三方/产物**不参与**编码归一（避免改坏工具链）。

---

## 7. 真机验证清单（必须做，SIM 不能替代）

按顺序做，每步都写了"看到什么算成功"。

**准备**

1. 设备开 USB 调试，`adb devices` 显示 `device`；`adb shell id` 显示 `uid=0(root)`。
2. `adb shell mount | grep blackbox` -> 确认 `/blackbox` **不是** `ro`。
3. `adb shell df -k /blackbox` -> 记下可用空间（安装需要约 20 MB × 2 + 余量）。

**安装**

4. `tools\install.ps1 -DryRun` -> 最后一行 `DRY-RUN 完成`，且打印 12 个待安装文件表；设备上**没有任何变化**（`ls /blackbox/okamibox` 为空或不存在）。
5. `tools\install.ps1` -> 看到 `安装成功：seq=1 build_id=...` 与文件表；`Mode` 列里三个 `deploy-*.sh` 与 `bin/*` 都是 `0755`。
6. **权限位实测**（SIM 无法覆盖）：`adb shell ls -l /blackbox/okamibox/current/bin/` -> `okamibox`/`okamid` 是 `-rwxr-xr-x`；`adb shell /blackbox/okamibox/current/bin/okamibox --version` 能直接执行（不是 `sh` 解释）。
7. **symlink 实测**：`adb shell ls -l /blackbox/okamibox/current` -> 形如 `current -> versions/1`（不是目录副本）；`readlink /blackbox/okamibox/current` 输出 `versions/1`。
8. `adb shell cat /blackbox/okamibox/VERSION` -> 5 行（build_id/seq/…）；`cat /blackbox/okamibox/state/seq` -> 与 VERSION 的 seq 一致。
9. `adb shell ls -l /etc/systemd/system/okamibox.service /etc/systemd/system/okamid.service` -> 存在，`0644`；`grep KillMode /etc/systemd/system/okamid.service` -> `KillMode=process`；`grep -c MemoryMax /etc/systemd/system/okamid.service` -> `0`。
10. `adb shell cat /etc/okamibox/okamibox.conf` -> 是默认配置（30 个键）；再装一次**不应**被覆盖成默认值（`overwrite=false`）。

**幂等**

11. 再跑一次 `tools\install.ps1` -> 成功，`seq` **不变**；`adb shell ls /blackbox/okamibox/versions` 仍只有一个目录；`ls /blackbox/okamibox/backup` 不新增 `.bak-2` 之类。
12. `adb shell crontab -l` -> **没有** okamibox 相关行（本版不允许写 crontab）。

**升级与回滚**

13. 改一处代码 -> `tools\build.ps1`（新 build_id）-> `tools\install.ps1` -> `seq` +1，`ls /blackbox/okamibox/backup` 出现旧 seq 目录。
14. `tools\rollback.ps1` -> `回滚成功：seq=<旧>`；`cat VERSION` 的 `installer=deploy-rollback.sh`、`build_id` 回到旧值；`readlink current` 指回旧版本；设备上 UI 仍能启动。
15. `tools\rollback.ps1 -Seq 99` -> 非零退出并列出可用备份（明确失败，不假装成功）。

**上线前最后一次**

16. `adb shell systemctl start okamibox.service` -> UI 出现在主屏；`systemctl is-active okamibox.service` 为 `active`。
17. 退出 UI -> 相机界面回来、触摸可用（`grep touch /blackbox/okamibox/state/status.json` 里 `touch*_grabbed=0`）。
18. `adb shell cat /blackbox/okamibox/log/deploy.log | tail -20` -> 每步都有 `STEP`/`INFO`，无 `ERROR`。

> 任一步与期望不符：**先 `tools\rollback.ps1`**，再带上 `deploy.log` + `status.json` + `journal` 反馈。

---

## 8. 发布与大文件（BRIEF §8.1）

- `tools\package.ps1` 产出 `dist\OKBOX-<build_id>.zip` + `.sha256`（zip 自带 `README-安装.md`）。
- **> 100 MB 的载荷不进 zip**：脚本只认 `$env:OKAMI_PAYLOAD_URL` / `-PayloadUrl`，写 `dist\payload.manifest.json`（name/size/sha256/url）。
- 仓库与脚本里**不允许**出现网盘域名、账号、token、提取码。需要新链接时向 Captain 提「要哪个文件、多大、什么用途」，由负责人提供。
- 载荷校验：安装端按 `payload.manifest.json` 的 `sha256` 校验后才使用（`-WithPayload` 预留接口）。

---

## 9. 已知未完成 / 交给后续

| # | 事项 | 状态 | 说明 |
|---|---|---|---|
| 1 | `bin.okamibox-watchdog` 与 `okamibox-watchdog.service` | 清单里 optional | 看门狗独立程序尚未产出；缺失只 WARN，不影响主链 |
| 2 | 默认配置模板的键集 | 部署器维护 | `deploy\config\okamibox.conf.default` 的 30 键抄自 `docs/11 C7`；architect/svc 给正式模板后**只改清单一处** |
| 3 | `README-上机指南.md`（用户视角分步） | 未写（docs 归 architect） | 本文件 §7 是可执行版本；正式版请 architect 合并进 docs |
| 4 | 真机权限位 / symlink / systemd 实测 | **未做**（本机无真机） | 见 §7 第 6–9、16–17 步 |
| 5 | GUI 的进度条与失败自动回滚建议 | **WPF 版已完成**（见 §10） | 逐行日志 + `STEP (i/n)` 驱动的真实进度条；失败不自动回滚，交人判断 |

---

## 10. PC 部署器（`deploy/ui/`）

### 10.1 怎么启动

| 方式 | 命令 |
|---|---|
| **双击（推荐）** | `dist\OKBOXDeployer.exe` — 6144 字节的原生启动器，无黑框 |
| 双击（备用） | `deploy\OKBOXDeployer.cmd` |
| 命令行 | `powershell -NoProfile -STA -ExecutionPolicy Bypass -File deploy\ui\Deployer.ps1` |
| 自检（CI） | `powershell -NoProfile -STA -ExecutionPolicy Bypass -File deploy\ui\Deployer.ps1 -SmokeTest 1800` |

`OkamiBoxDeployer.exe` 由 `deploy\launcher\DeployerLauncher.cs` 用系统自带的 `csc.exe` 编译（`/target:winexe`，只引用 `System.Windows.Forms`），**没有任何外部依赖**。它从自己所在目录向上最多三层查找 `ui\Deployer.ps1` 或 `deploy\ui\Deployer.ps1`，所以放 `dist\`、放仓库根、放 `deploy\` 里都能用。重建命令：

```powershell
# 图标（7 个尺寸，源图 = deploy\ui\assets\action5pro.png）；改了源图才需要重跑
powershell -ExecutionPolicy Bypass -File deploy\launcher\make-icon.ps1

& "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe /platform:anycpu /optimize+ `
  /win32icon:deploy\launcher\app.ico `
  /r:System.Windows.Forms.dll /out:dist\OkamiBoxDeployer.exe deploy\launcher\DeployerLauncher.cs
```

> 图标有两处，缺一不可：**exe 的 `/win32icon`**（资源管理器/任务栏）与 **WPF 的 `Window.Icon`**（标题栏）。
> `Deployer.ps1` 启动时会自己从 `deploy\launcher\app.ico` 载入窗口图标，所以换图标只需重跑上面两条命令。


**零安装**：宿主是 Windows 自带的 PowerShell 5.1 + WPF（`PresentationFramework`）+ .NET Framework 4.x，不编译界面、不下载、不装 .NET SDK。
启动器用 `-WindowStyle Hidden`，所以**失败不会弹黑框**——启动期异常写 `%TEMP%\okamibox-deployer-crash.log` 并弹 MessageBox（退出码 9）。

### 10.2 文件与职责

```
dist\OKBOXDeployer.exe    原生启动器（6144B，无黑框，向上查找 ui\Deployer.ps1）
deploy\launcher\DeployerLauncher.cs  上面那个 exe 的 C# 源码（纯 ASCII）
deploy\OKBOXDeployer.cmd   备用启动器（纯 ASCII，无 BOM）
deploy\ui\Deployer.ps1        WPF 外壳：取控件、解析进度、调子进程、起管理台
deploy\ui\main.xaml           8 页界面（设备/部署/管理台/安卓系统/WOA/维护/日志/关于）
deploy\ui\theme.xaml          深色主题：110 个资源键（配色、字体、按钮、输入、进度条、日志框）
deploy\ui\theme-light.xaml    浅色主题：与 theme.xaml 同键同结构，只换颜色值
deploy\ui\strings.json        全部中文动态文案（UTF-8，键见下）
deploy\ui\HttpServer.ps1      管理台后端（TcpListener 手写 HTTP，纯 PowerShell）
deploy\ui\web\index.html      管理台前端（单页，浏览器打开，不依赖外网）
deploy\OKBOX-Deploy.ps1    ⚠ 旧 WinForms 版（P1 骨架），已被 ui\Deployer.ps1 取代，仅留作参考
```

### 10.3 三条硬约束（改之前必须知道）

1. **`Deployer.ps1` / `HttpServer.ps1` 必须纯 ASCII**。PowerShell 5.1 读无 BOM 文件时按系统 ANSI（简体中文 = GBK）解码，一个汉字就能让引号错位、整份脚本解析失败。中文只允许出现在 `.xaml` / `.json` / `.html`，或经 `T 'key'` 从 `strings.json`（`-Encoding UTF8`）读取。
2. **`deploy\lib\common.ps1` 必须带 UTF-8 BOM**（它是全仓库唯一曾缺 BOM 的脚本）。缺 BOM 时按 GBK 解码会把中文字符串后面的 `"` 当成双字节低位吞掉，`run-selftest.ps1` 直接报 `Unexpected token ')'`。
3. **XAML 用 `XamlReader.Load(FileStream, ParserContext)` 加载，不要 `Parse(string)`**：后者在含中文的 XAML 上报 `Invalid character in the given encoding`。根元素 `Window` 上不能写 `{StaticResource ...}`（资源尚未加载），要写死颜色/字体；子元素内部可以正常用。

### 10.4 进度与"不撒谎"

- 子进程（`tools\install.ps1`）的 stdout/stderr 都按 UTF-8 解码，逐行解析三种格式：
  `OK-PROGRESS step=<name> index=<i> total=<n>`（若后续在公共库加）、`STEP (i/n) <name>`（当前实际使用的）、`[HH:mm:ss][LEVEL][step] msg`（日志正文）。
- 进度条只在拿到 `index/total` 时前进；**结果只看子进程退出码**，0 才显示成功。
- 退出码语义见 `deploy/lib/common.ps1` 的 `OkExit`：3 清单 / 4 设备与空间 / 5 源与暂存 / 6 推送 / 7 校验 / 8 切换。
- 安卓/WOA 两页在清单里没有对应 `payloads[].kind` 时**禁用入口并写明原因**，不做"静默降级"。

### 10.5 内置相机管理台

- 点「启动服务」在 PC 上起 `HttpServer.ps1`（`Start-Job`），浏览器打开 `http://127.0.0.1:8787/` 即可浏览/下载/上传/删除相机里的文件；关掉窗口会自动停掉服务。
- 只监听回环地址；勾选「允许局域网访问」才绑 `0.0.0.0`，界面会显示本机局域网 IP（手机同网段可直接访问）。
- 后端全部走 `adb shell` / `adb pull` / `adb push`，路径校验：必须 `/` 开头、禁止 `..`、禁止引号；删除仅允许 `rm -rf` 单条路径。
- 「DashBox 面板」是另一条通道：`adb forward tcp:18080 tcp:8080` 后打开 `http://127.0.0.1:18080/`（相机上已有 DashBox 时才有内容）。

### 10.6 深色 / 浅色双主题

- 两套主题是**两份完整的资源字典**（`theme.xaml` / `theme-light.xaml`），键名和结构完全一致，只有 `<Color x:Key="...">` 的值与两个渐变的 stop 不同。改配色只动这两处。
- 切换方式：标题栏右侧的月亮 / 太阳**矢量图标**按钮（`IcoMoon` / `IcoSun` 两个 Viewbox 靠 Visibility 互斥）→ `Apply-Theme` 直接替换 `Window.Resources.MergedDictionaries[0]`。选择存在 `%LOCALAPPDATA%\OKBOX\settings.json`，下次启动自动恢复。
- 侧栏 8 个导航图标也是矢量：`main.xaml` 的 `Window.Resources` 里定义了 `Ico.Device / Deploy / Manage / Android / Woa / Tools / Log / About / Moon / Sun` 十个 24×24 坐标系的 `Geometry`，`NavItem` 模板用 `<Path Data="{TemplateBinding Tag}" Stroke="{TemplateBinding Foreground}"/>` 渲染，RadioButton 的 `Tag` 直接绑 Geometry。**不依赖任何图标字体**（早期用的 `Segoe UI Symbol` 字符已全部移除）。
- **约束**：`main.xaml` 里对主题的引用必须写 `{DynamicResource ...}`（现在 219 处全是），否则换字典时不会刷新；`theme*.xaml` 内部互相引用用 `{StaticResource ...}`（同文件解析，字典整体替换时会重新解析）。
- 语义色键不能只有"深色值"：hover、输入框内凹、滚动条、禁用态、深色危险条都单独给了键（`CardHover` / `InsetBg` / `ThumbBg` / `DisabledBg` …），浅色值见 `theme-light.xaml`。
- 设备页右下角是**从真机照片抠出来的产品图** `deploy\ui\assets\action5pro.png`（透明背景 RGBA，620×412，258 KB）。生成脚本 `_analysis\_probe\cutout-camera.ps1`：亮度阈值 22 判前景 → 行/列双向填充补掉镜头中心的黑洞 → 9 次 3×3 盒式模糊羽化 alpha（边缘约 4px 过渡）→ 按 `alpha>0.05` 求 bbox 裁剪、底部额外留 34px 呼吸位 → 反预乘 `1/max(a,0.28)` 去掉黑底光晕。换图只要重跑那个脚本。`main.xaml` 里 `HeroArt` 是一个 `Image`（`Width=300`、`Stretch=Uniform`、右下角对齐、无阴影），`Init-Ui` 负责加载，`Apply-Theme` 按主题把不透明度设成 **0.30（深色）/ 0.26（浅色）** —— 它是背景水印，不参与信息层级，也不要加 `DropShadowEffect`（半透明下阴影会让边缘发脏）。

### 10.7 已在哪些条件下验证过

| 项 | 结果 |
|---|---|
| XAML 加载 + 115 个控件全部 FindName | 通过（`-SmokeTest`，`SMOKE-CONTROLS 115`） |
| 8 页离屏渲染截图 | 通过，逐张肉眼核对 |
| 深/浅两套主题渲染 | 通过：同一轮 smoke 先拍 8 张深色，再切浅色补拍 4 张（`okamibox-light-*.png`） |
| `strings.json` / `index.html` 完整性 | 通过 |
| 管理台 HTTP 往返（假 adb） | 通过：`/` 200 13206B、`/api/health` 200、`/api/list` 200、`../../etc` 被 400 拦 |
| 无设备时 UI 行为 | 通过：状态显示"异常·未找到 adb"，部署按钮禁用并提示 |
| 真机 USB 全链路 | **未验证**（本机无相机） |
| `bash` 相关自测（SEL-09~13、17） | **当前沙箱里跑不了**：`bash.exe` 起不来（`couldn't create signal pipe, Win32 error 5` → `0xC0000142`），需在普通桌面会话跑 `deploy\selftest\run-selftest.ps1` |

