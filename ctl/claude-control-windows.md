# 让 Mac 上的 Claude 控制 Windows

Claude Code 只装在 Mac 上，由它通过 SSH 在 Windows 上执行命令、读写文件。Windows 和 Mac 都没有公网 IP，彼此连不上，所以和 [反向 SSH 隧道](../docs/reverse-ssh-tunnel.md) 一样，借一台有公网 IP 的中转服务器：Windows 主动连到服务器，在服务器上开一个隧道端口；Mac 经服务器跳转到这个端口，登录 Windows 的 SSH。

```
Mac 上的 Claude Code
   │  ssh win '命令'
   ▼
中转服务器 ── 只做跳转，用一把只能连 localhost:2223 的受限密钥
   │
   ▼
服务器的 localhost:2223 ══反向隧道══▶ Windows 的 127.0.0.1:22（OpenSSH Server）
                              ▲
        Windows 主动连出去并保持连接，断线自动重连（计划任务，开机启动）
```

这是在现有方案之外新增的一条链路，[proxy](../proxy/) 下的代理方案和 Mac 的 2222 隧道都不受影响。

本文是逐条命令的手工步骤，方便理解每一步在做什么。Windows 上的步骤也写成了脚本，实际操作可以直接按 [windows-setup.md](windows-setup.md) 来。

## 原理

- **为什么 Windows 要主动连服务器**：Windows 没有公网 IP，外面连不进来，但它能连出去。Windows 用 `ssh -R` 让服务器在自己的 `localhost:2223` 上监听，有人连这个端口，数据就沿着 Windows 建立的那条 SSH 连接送回 Windows 的 22 端口。原理和 Mac 的 2222 隧道完全相同，只是方向上换成了 Windows。
- **Mac 怎么连过去**：Mac 先 SSH 到服务器，请服务器帮忙打开一条到 `localhost:2223` 的通道（`ProxyJump`，底层是 `ssh -W`），再在这条通道里和 Windows 的 sshd 做 SSH 握手和登录。
- **服务器看不到内容**：Mac 和 Windows 之间是端到端的 SSH 加密，服务器只转发加密后的字节。登录 Windows 用的是 Mac 上的私钥，服务器上不保存任何能登录 Windows 的密钥。
- **Claude 怎么“控制”**：Claude Code 本来就能在 Mac 上执行命令，它只需要执行 `ssh win '...'`，命令就在 Windows 上运行，输出传回 Mac。传文件用 `scp`。

这种方式控制的是命令行，不是图形界面。经 SSH 启动的图形程序不会出现在 Windows 的桌面上。需要操作图形界面时见后面的“可选：图形界面”。

## 约定

| 名称 | 含义 |
|---|---|
| `SERVER_IP` | 中转服务器的公网 IP |
| `WIN_USER` | Windows 上要登录的用户名，在 Windows 上运行 `whoami` 输出的反斜杠后面那段 |
| `2223` | 服务器上 Windows 隧道的端口，只监听服务器本机。Mac 的隧道用的是 2222，不能重复 |
| `tunnel` | 服务器上隧道专用的账号，和 Mac 的隧道共用 |
| `ssh-relay-tunnel` | Windows 上隧道计划任务的名字 |
| `C:\ProgramData\ssh-relay` | Windows 上存放隧道密钥、脚本和日志的目录 |

- 每一步都标了在哪台机器上执行。
- Windows 上的命令都在**以管理员身份运行的 PowerShell** 里执行（开始菜单搜 PowerShell，右键“以管理员身份运行”）。
- 服务器上的命令以 root 身份运行。
- 本文不记录真实 IP、用户名、密码和密钥，这些内容也不要提交到仓库。

## 前提条件

- 服务器上已经有 `tunnel` 账号和 `Match User tunnel` 配置块，见 [反向 SSH 隧道](../docs/reverse-ssh-tunnel.md) 第 3、4 步。
- 服务器的 2223 端口没被占用（`ss -ltn | grep 2223` 没有输出）。
- Windows 10 1809 以上或 Windows 11。

## 第 1 步（Windows）：安装并配置 OpenSSH Server

安装并设为开机自启：

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
Start-Service sshd
Set-Service -Name sshd -StartupType Automatic
```

`Add-WindowsCapability` 要从 Windows 更新下载，在国内或公司网络下经常一直卡住不动。超过 10 分钟就按 Ctrl+C 中断，改用 OpenSSH 官方的 MSI 安装包，步骤见 [windows-setup.md](windows-setup.md) 的“从 MSI 安装 OpenSSH Server”。装完后服务名同样是 `sshd`。

把默认 shell 设成 PowerShell，这样 Claude 发过来的命令按 PowerShell 执行：

```powershell
New-ItemProperty -Path "HKLM:\SOFTWARE\OpenSSH" -Name DefaultShell -Value "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -PropertyType String -Force
```

用记事本打开 sshd 的配置：

```powershell
notepad C:\ProgramData\ssh\sshd_config
```

在**文件最开头**加上下面几行，保存：

```
ListenAddress 127.0.0.1
PasswordAuthentication no
KbdInteractiveAuthentication no
```

- `ListenAddress 127.0.0.1`：只接受本机连接，隧道进来的连接就是本机连接。局域网里的其他设备连不上这台 Windows 的 SSH。
- `PasswordAuthentication no`、`KbdInteractiveAuthentication no`：只允许密钥登录。只写第一项的话，`keyboard-interactive` 这种登录方式仍然开着。
- 一定要写在文件开头。文件末尾有 `Match Group administrators` 配置块，写在它后面的设置只对那个组生效。

再关掉安装时自动创建的入站防火墙规则，sshd 只服务本机，用不着它：

```powershell
Disable-NetFirewallRule -Name OpenSSH-Server-In-TCP
```

重启 sshd 并确认只监听本机：

```powershell
Restart-Service sshd
netstat -ano | findstr ":22 " | findstr LISTENING
# 应该只有 127.0.0.1:22，没有 0.0.0.0:22
```

## 第 2 步（Windows）：防止睡眠

Windows 睡眠后隧道会断，Claude 就连不上了。插着电源时不睡眠、不休眠：

```powershell
powercfg /change standby-timeout-ac 0
powercfg /change hibernate-timeout-ac 0
```

## 第 3 步（Windows）：生成隧道密钥

隧道由计划任务以 SYSTEM 身份运行，开机就启动，不需要有人登录。密钥和配置放在一个只有 SYSTEM 和管理员能访问的目录里：

```powershell
$D = "C:\ProgramData\ssh-relay"
New-Item -ItemType Directory -Force -Path $D | Out-Null
icacls $D /inheritance:r /grant "*S-1-5-18:(OI)(CI)F" /grant "*S-1-5-32-544:(OI)(CI)F"

ssh-keygen -t ed25519 -C windows-relay -f "$D\id_ed25519"
icacls "$D\id_ed25519" /reset
icacls "$D\id_ed25519" /setowner "*S-1-5-32-544"
```

- 问口令（passphrase）时直接按两次回车，不设口令，因为隧道要在无人值守时自动连接。下一步会在服务器上把这把密钥的权限限制到最小。
- `*S-1-5-18` 是 SYSTEM，`*S-1-5-32-544` 是 Administrators 组。用 SID 而不是名字，在中文版 Windows 上也不会出错。
- `ssh-keygen` 可能给你的账号单独加一条访问权限。以 SYSTEM 身份运行时，Windows 版 OpenSSH 会把它当成“其他用户也能读私钥”而拒绝使用。`/reset` 把私钥的权限重置为只继承目录的，也就是只有 SYSTEM 和管理员。
- Windows 版 OpenSSH 还要求私钥的属主是当前用户、SYSTEM 或 Administrators 组之一。私钥是你的账号生成的，属主默认是你，以 SYSTEM 身份运行时会报 `Bad owner`。`/setowner` 把属主改成 Administrators 组，这样你手动运行和 SYSTEM 后台运行都能用。

显示公钥，复制下来给下一步用：

```powershell
Get-Content "$D\id_ed25519.pub"
```

## 第 4 步（服务器）：放行 Windows 的隧道密钥

把公钥追加到 `tunnel` 账号的 `authorized_keys`，整条内容必须在同一行：

```bash
echo 'restrict,port-forwarding,permitlisten="localhost:2223",command="/bin/false" ssh-ed25519 AAAA...第3步的公钥... windows-relay' >> /home/tunnel/.ssh/authorized_keys
```

`permitlisten="localhost:2223"` 限制这把密钥只能在服务器上监听 2223，`command="/bin/false"` 让它拿不到 shell。Windows 上的私钥泄露，对方也只能占用 2223 这个端口。

`tunnel` 账号的 sshd 设置（`ClientAliveInterval` 等）已经在前提条件里配好，不用改。

## 第 5 步（Windows）：记录服务器的主机密钥

后台运行的隧道不会弹窗确认主机指纹，要先把服务器的主机密钥写进隧道专用的 `known_hosts`：

```powershell
ssh-keyscan -t ed25519 SERVER_IP | Out-File -Encoding ascii "C:\ProgramData\ssh-relay\known_hosts"
ssh-keygen -lf "C:\ProgramData\ssh-relay\known_hosts"
```

把输出的指纹和服务器上 `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` 的结果对比，必须一致。不一致就删掉这个文件，不要继续，说明连接被人中间截获了。

## 第 6 步（Windows）：手动连一次，确认隧道能通

```powershell
ssh -NT -i C:\ProgramData\ssh-relay\id_ed25519 -o IdentitiesOnly=yes -o ExitOnForwardFailure=yes -o UserKnownHostsFile=C:\ProgramData\ssh-relay\known_hosts -o StrictHostKeyChecking=yes -R localhost:2223:127.0.0.1:22 tunnel@SERVER_IP
```

没有任何输出、一直挂着，就是连上了。这时在服务器上看：

```bash
ss -ltn | grep 2223
# LISTEN 0  128  127.0.0.1:2223  0.0.0.0:*
# LISTEN 0  128      [::1]:2223     [::]:*
```

只监听 `127.0.0.1` 和 `::1`，说明端口没有暴露到公网。确认后回到 Windows，按 Ctrl+C 结束。

手动运行时用的是当前管理员账号，后台任务用的是 SYSTEM。如果这一步报 `UNPROTECTED PRIVATE KEY FILE` 或 `Bad owner`，检查第 3 步的两条 `icacls` 有没有执行成功。

## 第 7 步（Windows）：装成开机自启的计划任务

先写隧道脚本，ssh 退出后等 15 秒自动重连：

```powershell
@'
$D = "C:\ProgramData\ssh-relay"
while ($true) {
    & "$env:WINDIR\System32\OpenSSH\ssh.exe" -NT `
        -i "$D\id_ed25519" `
        -o IdentitiesOnly=yes -o BatchMode=yes -o ExitOnForwardFailure=yes `
        -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o ConnectTimeout=20 `
        -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$D\known_hosts" `
        -R localhost:2223:127.0.0.1:22 `
        tunnel@SERVER_IP 2>> "$D\tunnel.log"
    Start-Sleep -Seconds 15
}
'@ | Out-File -Encoding utf8 "C:\ProgramData\ssh-relay\tunnel.ps1"
```

注意把脚本里的 `SERVER_IP` 换成实际的 IP。用 MSI 装的 OpenSSH 在 `C:\Program Files\OpenSSH\ssh.exe`，脚本里的路径可以相应修改；系统自带的 `System32\OpenSSH\ssh.exe` 客户端也能用。

注册计划任务，开机时以 SYSTEM 身份运行，然后立即启动：

```powershell
$A = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\ProgramData\ssh-relay\tunnel.ps1"
$T = New-ScheduledTaskTrigger -AtStartup
$S = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName "ssh-relay-tunnel" -Action $A -Trigger $T -Settings $S -User "SYSTEM" -RunLevel Highest
Start-ScheduledTask -TaskName "ssh-relay-tunnel"
```

| 设置 | 作用 |
|---|---|
| `-AtStartup`、`-User "SYSTEM"` | 开机就启动，不需要有人登录 |
| `-ExecutionTimeLimit ([TimeSpan]::Zero)` | 不限运行时长。默认 3 天后会被强制停止 |
| `-RestartCount`、`-RestartInterval` | 脚本本身意外退出时，计划任务每分钟重新拉起 |
| 脚本里的 `while` 循环 | ssh 断开后 15 秒重连，比计划任务的重启更快 |
| `ExitOnForwardFailure=yes` | 2223 没占上就退出重试，避免出现“连着但不通”的状态 |
| `ServerAliveInterval=30`、`ServerAliveCountMax=3` | 大约 90 秒收不到服务器回应就断开重连 |

确认任务在运行：

```powershell
Get-ScheduledTask -TaskName "ssh-relay-tunnel" | Select-Object TaskName, State
```

`State` 是 `Running` 就对了。服务器上 `ss -ltn | grep 2223` 应该又能看到监听。

日志在 `C:\ProgramData\ssh-relay\tunnel.log`。ssh 连着的时候会独占这个文件，读的时候报“文件正由另一进程使用”是正常的，说明隧道在运行；ssh 断开后就能读了，里面有断开的原因。

## 第 8 步（Mac）：生成登录 Windows 的密钥和跳转密钥

Mac 需要两把密钥：一把登录 Windows，一把在服务器上做跳转。

```bash
ssh-keygen -t ed25519 -C mac-to-windows -f ~/.ssh/id_ed25519_win
ssh-keygen -t ed25519 -N '' -C mac-jump-to-windows -f ~/.ssh/id_ed25519_jump_win
cat ~/.ssh/id_ed25519_win.pub
cat ~/.ssh/id_ed25519_jump_win.pub
```

- 登录 Windows 的密钥建议设口令，第一次使用后 macOS 会把口令存进钥匙串（见第 10 步的 `UseKeychain`），以后不用再输。
- 跳转密钥没有口令也可以，它在服务器上会被限制得只能做跳转。

## 第 9 步（Windows、服务器）：放行 Mac 的两把公钥

**Windows**：把 `id_ed25519_win.pub` 的内容加进授权文件。`WIN_USER` 是管理员账号时（大多数个人电脑都是），授权文件不在用户目录下，而是这个固定位置：

```powershell
Add-Content -Encoding ascii -Path C:\ProgramData\ssh\administrators_authorized_keys -Value "ssh-ed25519 AAAA...Mac的id_ed25519_win.pub... mac-to-windows"
icacls C:\ProgramData\ssh\administrators_authorized_keys /inheritance:r /grant "*S-1-5-32-544:F" /grant "*S-1-5-18:F"
```

文件的权限必须只有 Administrators 和 SYSTEM，否则 sshd 会忽略它，表现为一直 `Permission denied`。

`WIN_USER` 是普通用户的话，改为写进 `C:\Users\WIN_USER\.ssh\authorized_keys`。

**服务器**：把 `id_ed25519_jump_win.pub` 加进 root 的 `authorized_keys`，限制它只能跳转到 `localhost:2223`：

```bash
echo 'restrict,port-forwarding,permitopen="localhost:2223",command="/bin/false" ssh-ed25519 AAAA...Mac的id_ed25519_jump_win.pub... mac-jump-to-windows' >> ~/.ssh/authorized_keys
```

| 选项 | 作用 |
|---|---|
| `permitopen="localhost:2223"` | 只能打开到 `localhost:2223` 的通道。服务器按字面字符串匹配，客户端写成 `127.0.0.1:2223` 也会被拒，所以第 10 步的 `HostName` 必须写 `localhost` |
| `command="/bin/false"` | 拿不到 shell |

这把密钥泄露的话，对方最多能连到 Windows 的 sshd 门口，没有 Windows 上授权过的私钥还是登录不了。

## 第 10 步（Mac）：配置 SSH 别名

在 `~/.ssh/config` 里加上：

```
Host relay-jump-win
    HostName SERVER_IP
    User root
    IdentityFile ~/.ssh/id_ed25519_jump_win
    IdentitiesOnly yes

Host win
    HostName localhost
    Port 2223
    User WIN_USER
    IdentityFile ~/.ssh/id_ed25519_win
    IdentitiesOnly yes
    HostKeyAlias windows-pc
    ProxyJump relay-jump-win
    ServerAliveInterval 30
    ServerAliveCountMax 3
    UseKeychain yes
    AddKeysToAgent yes
```

- `HostName localhost` 是在服务器上解析的，指的是服务器的 2223 端口，也就是 Windows 的隧道。
- `HostKeyAlias windows-pc`：连接目标写的是 `localhost`，用别名单独记录 Windows 的主机密钥，不会和别的 `localhost` 记录混在一起。
- `UseKeychain`、`AddKeysToAgent`：登录密钥的口令存进钥匙串，Claude 在后台执行 `ssh win` 时不会卡在输口令上。

第一次连接，手动执行一次，确认 Windows 的主机指纹：

```bash
ssh win 'hostname; whoami'
```

提示确认指纹时，先在 Windows 上查看，一致后输入 `yes`：

```powershell
ssh-keygen -lf C:\ProgramData\ssh\ssh_host_ed25519_key.pub
```

能输出 Windows 的主机名和用户名，就全部通了。

## 第 11 步（Mac）：告诉 Claude 怎么用

在 Mac 上 Claude Code 的全局说明文件 `~/.claude/CLAUDE.md` 里加上（没有就新建）：

````markdown
## 控制 Windows 电脑

- 用 `ssh win '<PowerShell 命令>'` 在 Windows 上执行命令。远程默认 shell 是 Windows PowerShell 5.1。
- 输出里有中文时，命令前面加 `[Console]::OutputEncoding=[Text.Encoding]::UTF8;`，否则会乱码。
- 传文件：`scp 本地文件 win:C:/Users/WIN_USER/Desktop/`，`scp win:C:/路径/文件 ./`。路径用正斜杠。
- 经 SSH 启动的图形程序不会出现在 Windows 桌面上，不要用这种方式打开图形程序。
- 删除文件、修改系统设置、安装卸载软件、重启之前，先问我。
````

把 `WIN_USER` 换成实际的用户名。之后可以直接对 Claude 说“看一下 Windows 上 D 盘还剩多少空间”“把 Windows 桌面上的 report.xlsx 拷过来”，它会用 `ssh win` 去做。

Claude Code 第一次执行 `ssh win ...` 时会请求权限。只想让它查看、不想让它自动修改的话，不要选“始终允许”，每次确认即可。

## 使用示例

```bash
# 系统信息
ssh win 'Get-ComputerInfo | Select-Object OsName, OsVersion, CsTotalPhysicalMemory'

# 磁盘空间
ssh win 'Get-PSDrive -PSProvider FileSystem | Select-Object Name, Used, Free'

# 列目录（含中文文件名）
ssh win '[Console]::OutputEncoding=[Text.Encoding]::UTF8; Get-ChildItem $env:USERPROFILE\Desktop'

# 传文件
scp ./notes.txt win:C:/Users/WIN_USER/Desktop/
scp win:C:/Users/WIN_USER/Desktop/report.xlsx ./

# 交互式登录
ssh win
```

## 可选：图形界面

SSH 只能控制命令行。需要操作 Windows 的图形界面时，可以用远程桌面：

1. 在 Windows 上打开远程桌面（设置 → 系统 → 远程桌面）。只有专业版、企业版支持被远程连接，家庭版不行。
2. 在 Mac 上经隧道转发 3389 端口：`ssh -N -L 13389:127.0.0.1:3389 win`
3. 用 Mac 上的 Windows App（原 Microsoft Remote Desktop）连接 `127.0.0.1:13389`。

跳转密钥只放行了 `localhost:2223`，所以 3389 不是经服务器单独转发，而是走已经建好的 `win` 这条 SSH 连接，第 9 步的限制不用改。如果 Windows 的 sshd 关了端口转发，这一步会失败；默认是允许的。

远程桌面连上后，Windows 本机的屏幕会锁定。Claude 要操作这个远程桌面窗口，需要 Mac 上的 Claude 有电脑操作（computer use）能力，速度比命令行慢很多，只适合偶尔使用。

## 安全注意事项

- **Claude 获得的权限等于 `WIN_USER` 的权限**。`WIN_USER` 是管理员的话，Claude 能做管理员能做的一切。Claude Code 执行命令前会请求确认，不要轻易选“始终允许”。在意的话，给 Claude 单独建一个 Windows 普通用户来登录。
- **能登录 Windows 的只有 Mac 上的 `~/.ssh/id_ed25519_win`**。服务器上不保存能登录 Windows 的密钥，服务器被攻破也不能直接进 Windows。这一点和 [反向 SSH 隧道](../docs/reverse-ssh-tunnel.md) 第 8 步“服务器直接登录 Mac”的做法不同，不要在服务器上放登录 Windows 的密钥。
- **Mac 被攻破就等于 Windows 被攻破**。Mac 要有开机密码，离开时锁屏。
- Windows 的 sshd 只监听 `127.0.0.1`，入站防火墙规则已关，局域网和公网都连不上它，只能经隧道进来。
- 不要在服务器上打开 `GatewayPorts`，不要在安全组里放行 2223。
- Windows 隧道私钥所在的 `C:\ProgramData\ssh-relay` 只有 SYSTEM 和管理员能读，不要放宽它的权限。

## 排错

按链路从 Windows 到 Mac 逐段检查：

| 位置 | 命令 | 正常结果 |
|---|---|---|
| Windows：sshd | `Get-Service sshd` | `Running` |
| Windows：只监听本机 | `netstat -ano \| findstr ":22 " \| findstr LISTENING` | 只有 `127.0.0.1:22` |
| Windows：隧道任务 | `Get-ScheduledTask -TaskName ssh-relay-tunnel` | `Running` |
| Windows：隧道日志 | `Get-Content C:\ProgramData\ssh-relay\tunnel.log -Tail 20` | 报“文件正由另一进程使用”（ssh 正连着），或只有很久以前的记录 |
| 服务器：隧道端口 | `ss -ltn \| grep 2223` | 有 `127.0.0.1:2223` 和 `[::1]:2223` 两行 |
| Mac：跳转 | `ssh -W localhost:2223 relay-jump-win </dev/null \| head -c 20` | `SSH-2.0-OpenSSH_for_Windows` |
| Mac：登录 | `ssh win hostname` | Windows 的主机名 |

常见问题：

| 现象 | 原因 | 处理 |
|---|---|---|
| 服务器上 2223 没人监听 | Windows 的隧道没连上：Windows 关机、睡眠、断网，或任务没在运行 | 看 Windows 上的任务状态和 `tunnel.log` |
| `tunnel.log` 里有 `remote port forwarding failed for listen port 2223` | 服务器上旧会话还占着端口；或第 4 步的 `permitlisten` 和脚本里的端口不一致 | 等 90 秒左右让服务器清理；检查各处端口是否一致 |
| `tunnel.log` 里有 `Host key verification failed` | `known_hosts` 不对，或服务器重装过 | 重做第 5 步 |
| `tunnel.log` 里有 `Permission denied (publickey)` | 服务器上没加 Windows 的公钥，或那一行写错了 | 检查服务器 `/home/tunnel/.ssh/authorized_keys` |
| Mac 上 `ssh win` 报 `administratively prohibited` | 跳转目标和服务器上 `permitopen` 写的不一致 | `~/.ssh/config` 里 `HostName` 必须是 `localhost`、`Port` 必须是 `2223` |
| Mac 上 `ssh win` 报 `open failed: connect failed: Connection refused`、`Connection closed by UNKNOWN port 65535` | 服务器上 2223 没人监听，Windows 隧道断了 | 按第一行处理 |
| `tunnel.log` 里有 `Bad owner` 或 `UNPROTECTED PRIVATE KEY FILE` | 私钥的属主或权限不对 | 重做第 3 步的两条 `icacls` |
| Mac 上 `ssh win` 报 `Permission denied (publickey)` | Windows 上授权文件位置或权限不对 | 管理员账号要用 `C:\ProgramData\ssh\administrators_authorized_keys`，且权限只有 Administrators 和 SYSTEM；看 Windows 的“事件查看器 → 应用程序和服务日志 → OpenSSH → Operational” |
| 中文输出是乱码 | Windows PowerShell 5.1 默认用 GBK 输出 | 命令前加 `[Console]::OutputEncoding=[Text.Encoding]::UTF8;` |
| 用微软账号登录 Windows，不知道 `WIN_USER` 该填什么 | SSH 用的是本地用户名，不是微软账号的邮箱 | Windows 上运行 `whoami`，取反斜杠后面那段 |
| Windows 重启后连不上 | 计划任务没设成开机启动，或 sshd 没设成自动启动 | 检查第 1 步的 `Set-Service` 和第 7 步的 `-AtStartup` |

## 卸载

Windows：

```powershell
Unregister-ScheduledTask -TaskName "ssh-relay-tunnel" -Confirm:$false
Get-Process ssh -ErrorAction SilentlyContinue | Stop-Process
Remove-Item -Recurse -Force C:\ProgramData\ssh-relay

Stop-Service sshd
Set-Service -Name sshd -StartupType Disabled
# 彻底移除 OpenSSH Server：
Remove-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
```

服务器：

```bash
sed -i '/windows-relay/d' /home/tunnel/.ssh/authorized_keys
sed -i '/mac-jump-to-windows/d' ~/.ssh/authorized_keys
```

Mac：删掉 `~/.ssh/config` 里的 `relay-jump-win` 和 `win` 两段，删掉 `~/.ssh/id_ed25519_win*`、`~/.ssh/id_ed25519_jump_win*` 和 `~/.claude/CLAUDE.md` 里的相关说明，再执行 `ssh-keygen -R windows-pc` 清掉主机密钥记录。
