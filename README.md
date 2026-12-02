# 校园网自动认证（Dr.COM eportal）

Windows 下自动完成 Dr.COM eportal 校园网**网页认证**，登录即联网、掉线自动重连。纯 PowerShell 编写，零第三方依赖。

> 适用于「打开浏览器弹出认证页、输入学号密码才能上网」这类校园网。如果你的学校用客户端（如天翼、哆点 APP），本项目不适用。

---

## 功能

- **开机自动认证** —— 登录 Windows 后自动完成认证，不用再手动点网页
- **掉线自愈** —— 每 180 秒探测一次在线状态，掉线自动重连
- **密码本地加密** —— 密码用 Windows DPAPI 加密保存，只有**同一台机器 + 同一个 Windows 账户**能解密
- **协议自动探测** —— 不同学校的 eportal 实现有差异，`-Probe` 会穷举「端点 × 运营商 × MAC」组合，命中即写回配置
- **单实例守护** —— 用命名互斥量保证只有一个看门狗在跑，不会越开越多

## 环境要求

| 项目 | 要求 |
|---|---|
| 系统 | Windows 10 / 11 |
| PowerShell | 5.1 及以上（系统自带） |
| 权限 | 默认方案**不需要**管理员权限 |
| 网络 | 网卡能从校园网 DHCP 拿到 IP |

## 快速开始

### 方式一：安装向导（推荐）

```powershell
git clone https://github.com/<your-name>/campus-net.git
cd campus-net
powershell -ExecutionPolicy Bypass -File .\setup.ps1
```

向导会依次做四件事：录入账号密码 → 写出 `config.json` → 探测可用的认证组合 → 装开机自启 → 立即认证一次做验收。

> 探测阶段会**先注销当前会话**，期间会断网几秒到几十秒，探测成功后自动恢复。

### 方式二：手工配置

```powershell
Copy-Item config.example.json config.json
# 编辑 config.json，至少填 account / adapter / portalIp / acIp
powershell -ExecutionPolicy Bypass -File .\setup.ps1 -SkipProbe
```

`config.json` 里的 `portalIp` / `acIp` 需要填**你所在学校的认证服务器地址**：未认证状态下随便打开一个网页，看跳转后的门户地址即可。

> ⚠️ 注意：`setup.ps1` 第 49、51 行预置的 `portalIp` / `acIp` 是**作者所在学校**的私有地址，不是通用的。换学校使用时请先改这两行，否则向导会写出错误的门户地址。

## 文件说明

| 文件 | 作用 |
|---|---|
| `campus-net.ps1` | 主脚本：认证、注销、状态查询、协议探测 |
| `campus-net-watch.ps1` | 常驻看门狗：每 N 秒调用主脚本，已在线则静默返回 |
| `setup.ps1` | 一次性安装向导（账号、密码、探测、自启、验收） |
| `install.ps1` | 只装开机自启，`-Method Task` / `Startup` / `Auto` |
| `uninstall.ps1` | 卸载自启，可选连目录一起删 |
| `LoginNow.cmd` | 双击立即登录（排查时最方便） |
| `CampusNet-Watchdog.vbs` | 由 `install.ps1` 生成，负责隐藏窗口启动看门狗 |
| `config.json` | 本机配置（**不入库**，由向导生成） |
| `credential.dpapi` | DPAPI 加密的密码（**不入库**） |
| `campus-net.log` | 运行日志（**不入库**，含真实 IP） |

## 常用命令

```powershell
.\campus-net.ps1 -Status      # 查看网卡 / IP / MAC / 在线状态 / 看门狗是否在跑
.\campus-net.ps1 -Login       # 确保在线（已在线则直接退出）
.\campus-net.ps1 -Logout      # 注销当前认证
.\campus-net.ps1 -Probe       # 穷举认证组合，命中后写回 config.json
.\campus-net.ps1 -Watchdog    # 静默模式，供看门狗/计划任务调用
.\campus-net.ps1 -Force       # 配合 -Login，强制输出详细过程
```

补充参数：

| 参数 | 说明 |
|---|---|
| `-WaitForNetwork` | 网卡还没起来时最多等 120 秒（看门狗首轮使用） |
| `-PasswordOnly` | `setup.ps1` 专用，只更新密码，不动其它配置 |
| `-ReuseCredential` | `setup.ps1` 专用，沿用已有 `credential.dpapi`，改网卡或重跑探测时用 |
| `-IntervalSeconds` | 看门狗自检间隔，默认 180 秒 |

## 配置项

| 字段 | 含义 |
|---|---|
| `account` | 校园网账号（通常是学号） |
| `adapter` | 网卡名称，如 `以太网`、`WLAN`，须与系统里显示的一致 |
| `portalIp` / `portalPort` | 认证门户地址与端口 |
| `acIp` | 认证设备（AC）地址 |
| `probeUrl` | 在线探测地址，返回 204 表示已在线 |
| `endpoint` | 认证协议，`portal` / `drcom` / `acsetting` |
| `isp` | 运营商，`0` 校园用户、`1` 电信、`2` 联通、`3` 其他 |
| `mac` | 上报给门户的 MAC，默认全 0（与浏览器行为一致） |
| `jsVersion` | 门户脚本版本号 |

## 工作原理

1. **判断是否在线**：请求 `probeUrl`，拿到 204 说明已经能上网，直接退出（不写日志、不打扰）
2. **未在线**：读取配置，按 `endpoint` 拼出 eportal 登录 URL，带上账号、加密后的密码、IP、MAC
3. **判定结果**：解析门户返回的 JSON，成功则更新 `.laststate`
4. **看门狗**：循环执行第 1–3 步，失败就等下一轮，绝不退出

## 开机自启的两种方式

| | 计划任务 | 启动文件夹 |
|---|---|---|
| 权限 | **需要管理员** | 零权限，不需要 UAC |
| 稳定性 | 更稳，进程挂了系统会拉起 | 靠常驻进程自己活着 |
| 代价 | 无 | 常驻一个 `powershell.exe`（约 50 MB） |

`install.ps1` 默认 `-Method Auto`：先试计划任务，失败自动降级到启动文件夹。

## 常见问题

**认证失败，日志里错误信息是空的**
多半是门户改版或端点变了。先 `-Status` 看 IP 是否正常，再跑一次 `-Probe` 重新探测。

**换了网卡（比如从有线换到 Wi-Fi）**
改 `config.json` 的 `adapter` 为新的网卡名，或 `setup.ps1 -ReuseCredential` 重跑一遍。

**换了电脑或换了 Windows 账户，提示密码解密失败**
正常。DPAPI 绑定机器和用户，`credential.dpapi` 拷过去也解不开。在新环境重跑 `setup.ps1` 输入密码即可。

**想看它到底在干什么**
看 `campus-net.log`，或在终端里跑 `.\campus-net.ps1 -Login -Force` 看实时输出。

**怎么彻底停掉**
```powershell
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
```

**会不会和网页认证冲突**
不会。如果已经在线，脚本会立刻退出，不会重复登录。

## 安全说明

以下文件**已被 `.gitignore` 排除**，请勿手动强制提交：

- `credential.dpapi` —— 加密后的密码（换机不可解密，但依然不该公开）
- `config.json` —— 含真实学号与校园网内网地址
- `campus-net.log`、`.laststate` —— 含真实 IP 记录

如果你想公开本项目，请确认仓库里只有 `config.example.json` 而没有 `config.json`。

## 免责声明

仅供学习与个人便利使用，自动化的是**你自己的账号**。请遵守所在学校的网络使用规定，不要用于多账号共享、绕过计费或其它违规用途。
