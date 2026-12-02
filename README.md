# 校园网自动认证（Dr.COM eportal）

Windows 下自动完成 Dr.COM eportal **网页认证**：登录即联网，掉线自动重连。纯脚本实现，零依赖。

> 适用于「打开浏览器弹认证页、输学号密码才能上网」的校园网。用客户端（天翼、哆点 APP）的不适用。

## 功能

- 开机自动认证，每 180 秒探测一次，掉线重连
- 密码经 Windows DPAPI 加密，仅**本机 + 本 Windows 账户**可解密
- `-Probe` 自动穷举「端点 × 运营商 × MAC」，适配不同学校的门户
- 单实例守护，不会重复堆积进程

## 环境

Windows 10 / 11，PowerShell 5.1+，**不需要**管理员权限。

## 快速开始

```powershell
git clone https://github.com/meltonhqkye-wq/campus-net.git
cd campus-net
powershell -ExecutionPolicy Bypass -File .\setup.ps1
```

向导依次完成：录账号密码 → 生成 `config.json` → 探测认证组合 → 装开机自启 → 认证验收。

> 探测阶段会先注销当前会话，**会断网几秒到几十秒**，成功后自动恢复。

手工配置：`Copy-Item config.example.json config.json`，至少填 `account` / `adapter` / `portalIp` / `acIp`。未认证时随便打开一个网页，看跳转后的门户地址即可。

> ⚠️ `setup.ps1` 第 49、51 行预置的门户地址是**作者所在学校**的私有地址，换学校请先改这两行。

## 文件

| 文件 | 作用 |
|---|---|
| `campus-net.ps1` | 主脚本：认证 / 注销 / 状态 / 探测 |
| `campus-net-watch.ps1` | 常驻看门狗，每 N 秒调一次主脚本 |
| `setup.ps1` | 一次性安装向导 |
| `install.ps1` | 只装自启，`-Method Task` / `Startup` / `Auto` |
| `uninstall.ps1` | 卸载自启 |
| `LoginNow.cmd` | 双击立即登录 |
| `config.example.json` | 配置模板 |

`config.json`、`credential.dpapi`、`campus-net.log`、`.laststate` 含真实账号密码与 IP，已加入 `.gitignore`，不入库。

## 常用命令

```powershell
.\campus-net.ps1 -Status      # 网卡 / IP / MAC / 在线状态
.\campus-net.ps1 -Login       # 确保在线（已在线则直接退出）
.\campus-net.ps1 -Logout      # 注销
.\campus-net.ps1 -Probe       # 重新探测认证组合并写回配置
.\campus-net.ps1 -Force       # 配合 -Login，输出详细过程
```

## 配置项

`account` 账号（通常是学号） · `adapter` 网卡名（`以太网` / `WLAN`） · `portalIp`/`portalPort` 门户地址端口 · `acIp` 认证设备地址 · `endpoint` 协议（`portal`/`drcom`/`acsetting`） · `isp` 运营商（0 校园 / 1 电信 / 2 联通 / 3 其他） · `mac` 上报 MAC（默认全 0） · `jsVersion` 门户脚本版本

## 排障

- **认证失败且错误信息为空** → 多半门户改版，跑 `-Probe` 重新探测
- **换了网卡** → 改 `config.json` 的 `adapter`
- **换电脑 / 换 Windows 账户后解密失败** → 正常，DPAPI 绑定机器和用户，重跑 `setup.ps1`
- **想彻底停掉** → `powershell -ExecutionPolicy Bypass -File .\uninstall.ps1`

## 注意

- 勿强制提交 `credential.dpapi`、`config.json` 或日志
- 自动化的是你自己的账号，请遵守学校网络使用规定
