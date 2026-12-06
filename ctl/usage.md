# 使用：让 Mac 上的 Claude 操作 Windows

安装见 [install.md](install.md)。装好以后，在 Mac 上执行 `ssh win '命令'`，命令就会在 Windows 上运行，输出传回 Mac。

## 让 Claude 去做

直接对 Mac 上的 Claude 说要在 Windows 上做什么，比如：

- “看一下 Windows 上 D 盘还剩多少空间”
- “把 Windows 桌面上的 report.xlsx 拷过来”
- “Windows 上有没有在跑 python 进程”

Claude 会按 `~/.claude/CLAUDE.md` 里的说明，用 `ssh win` 去执行。它第一次执行 `ssh win` 时会请求权限。只想让它查看、不想让它自动改东西的话，不要选“始终允许”，每次确认即可。

## 自己用

```bash
# 执行命令
ssh win 'hostname; whoami'

# 磁盘空间
ssh win 'Get-PSDrive -PSProvider FileSystem | Select-Object Name, Used, Free'

# 列目录（有中文时先设置输出编码）
ssh win '[Console]::OutputEncoding=[Text.Encoding]::UTF8; Get-ChildItem $env:USERPROFILE\Desktop'

# 传文件，路径用正斜杠
scp ./notes.txt win:C:/Users/WIN_USER/Desktop/
scp win:C:/Users/WIN_USER/Desktop/report.xlsx ./

# 交互式登录
ssh win
```

## 注意

- 远程默认 shell 是 Windows PowerShell 5.1，它默认用 GBK 输出，中文会乱码。命令前加 `[Console]::OutputEncoding=[Text.Encoding]::UTF8;`。读 UTF-8 文本文件用 `Get-Content -Encoding UTF8`。
- 这种方式只能控制命令行。经 SSH 启动的图形程序不会出现在 Windows 桌面上。
- `WIN_USER` 是管理员，Claude 能做管理员能做的一切。在 `~/.claude/CLAUDE.md` 里要求它删除文件、改系统设置、装卸软件、重启之前先问你。
- 不要在 `ssh win` 里停止或重启 `sshd` 服务和 `ssh-relay-tunnel` 计划任务。这条连接就是靠它们建立的，停掉后从 Mac 就连不回来了。
- Windows 要开着、联着网。安装脚本已经设置了插电时不睡眠。Windows 开机后不用登录，隧道会自己连上。

## 需要图形界面时：远程桌面

1. 在 Windows 上打开远程桌面：设置 → 系统 → 远程桌面。只有专业版、企业版支持被远程连接，家庭版不行。
2. 在 Mac 上经这条 SSH 连接转发 3389 端口：`ssh -N -L 13389:127.0.0.1:3389 win`
3. 用 Mac 上的 Windows App（原 Microsoft Remote Desktop）连接 `127.0.0.1:13389`。

远程桌面连上后，Windows 本机的屏幕会锁定。

## 排错

`ssh win` 连不上时，按链路逐段检查：

| 位置 | 命令 | 正常结果 |
|---|---|---|
| Mac：经服务器跳到隧道 | `ssh -W localhost:2223 relay-jump-win </dev/null \| head -c 20` | `SSH-2.0-OpenSSH_for_Windows` |
| 服务器：隧道端口 | `ss -ltn \| grep 2223` | 有 `127.0.0.1:2223` 和 `[::1]:2223` 两行 |
| Windows：隧道任务 | `Get-ScheduledTask -TaskName ssh-relay-tunnel` | `Running` |
| Windows：sshd | `Get-Service sshd` | `Running` |
| Windows：隧道日志 | `Get-Content C:\ProgramData\ssh-relay\tunnel.log -Tail 20` | 报“文件正由另一进程使用”（说明 ssh 正连着），或只有很久以前的记录 |

`ssh win` 不通时没法远程查 Windows，Windows 上的几项要在 Windows 本机执行。

常见问题：

| 现象 | 原因 | 处理 |
|---|---|---|
| `ssh win` 报 `open failed: connect failed: Connection refused` | 服务器上 2223 没人监听，Windows 的隧道断了：Windows 关机、睡眠、断网，或任务没在运行 | 在 Windows 上看任务状态和 `tunnel.log` |
| `ssh win` 报 `administratively prohibited` | 跳转目标和服务器上 `permitopen` 写的不一致 | `~/.ssh/config` 里 `Host win` 的 `HostName` 必须是 `localhost`，`Port` 必须是 `2223` |
| `ssh win` 报 `Permission denied (publickey)` | `User` 和 Windows 上 `whoami` 的账号不一致，或 Mac 的公钥没授权对 | 核对 `User`；重新运行 `setup-sshd.ps1`；看 Windows 的“事件查看器 → 应用程序和服务日志 → OpenSSH → Operational” |
| 中文输出是乱码 | PowerShell 5.1 默认用 GBK 输出 | 命令前加 `[Console]::OutputEncoding=[Text.Encoding]::UTF8;` |
| `tunnel.log` 里有 `remote port forwarding failed for listen port 2223` | 服务器上旧会话还占着 2223 | 等 90 秒左右，会自动恢复 |
| `tunnel.log` 里有 `Permission denied (publickey)` | 服务器上没放行 Windows 的隧道密钥 | 检查服务器 `/home/tunnel/.ssh/authorized_keys` 里 `windows-relay` 那一行 |
| `tunnel.log` 里有 `Host key verification failed` | 服务器重装过，主机密钥变了 | 重新运行 `setup-sshd.ps1`，它会重新记录服务器的主机密钥，记得核对指纹 |
| `tunnel.log` 里有 `Bad owner` 或 `UNPROTECTED PRIVATE KEY FILE` | 隧道私钥的属主或权限不对 | 重新运行 `setup-sshd.ps1`，它会修正权限 |
| 运行脚本报“禁止运行脚本”或要求管理员 | 没加 `-ExecutionPolicy Bypass`，或 PowerShell 不是以管理员身份打开的 | 按 [install.md](install.md) 的写法，在管理员 PowerShell 里运行 |
| Windows 重启后连不上 | 任务或 sshd 没设成开机启动 | 重新运行 `setup-sshd.ps1` 和 `install-tunnel.ps1` |
