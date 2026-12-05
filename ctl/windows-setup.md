# Windows 端配置步骤（脚本版）

[claude-control-windows.md](claude-control-windows.md) 里 Windows 上的手工步骤，已经写成了 [windows/](windows/) 下的三个 PowerShell 脚本。本文说明怎么在 Windows 上拿到并运行它们，以及每一步前后服务器和 Mac 上要做什么。

| 脚本 | 作用 | 对应手工步骤 |
|---|---|---|
| `setup-sshd.ps1` | 安装 OpenSSH Server，限制为只监听本机、只允许密钥登录；关闭睡眠；授权 Mac 的公钥；生成隧道密钥；记录服务器的主机密钥 | 第 1、2、3、5、9 步 |
| `install-tunnel.ps1` | 检查服务器是否已放行隧道密钥，然后把隧道装成开机启动、以 SYSTEM 身份运行的计划任务 | 第 6、7 步 |
| `uninstall.ps1` | 删除隧道任务和相关文件，可选同时移除 OpenSSH Server | 卸载 |

脚本可以重复运行，已经做过的步骤会跳过。

## 约定

| 名称 | 含义 |
|---|---|
| `SERVER_IP` | 中转服务器的公网 IP |
| `MAC_PUBKEY` | Mac 上 `~/.ssh/id_ed25519_win.pub` 的内容，一整行，以 `ssh-ed25519` 开头 |

- 仓库是公开的，所以这两项不写进脚本，运行时作为参数传入。
- Windows 上的命令都在**以管理员身份运行的 PowerShell** 里执行：开始菜单搜 PowerShell，右键“以管理员身份运行”。
- 用来登录的 Windows 账号要是管理员。

## 第 0 步（Mac）：准备

如果还没做，先按 [claude-control-windows.md](claude-control-windows.md) 的第 8、10 步在 Mac 上生成两把密钥、配好 `~/.ssh/config`，并在服务器上放行跳转密钥（第 9 步的服务器部分）。

然后取出 `MAC_PUBKEY`：

```bash
cat ~/.ssh/id_ed25519_win.pub
```

## 第 1 步（Windows）：获取脚本

装了 git 的话：

```powershell
cd $env:USERPROFILE
git clone https://github.com/killinux/ssh_sd.git
cd ssh_sd\ctl\windows
```

已经 clone 过的话：

```powershell
cd $env:USERPROFILE\ssh_sd
git pull
cd ctl\windows
```

没有 git 的话，在浏览器里打开仓库页面，点 Code → Download ZIP，解压后进入 `ctl\windows` 目录。

## 第 2 步（Windows）：安装和配置 sshd

```powershell
powershell -ExecutionPolicy Bypass -File .\setup-sshd.ps1 -ServerIp SERVER_IP -MacPubKey "MAC_PUBKEY"
```

`MAC_PUBKEY` 两边的双引号不能省，公钥里有空格。

- `-ExecutionPolicy Bypass` 只对这一次运行生效，不改系统的执行策略。
- 安装 OpenSSH Server 要从 Windows 更新下载，正常 1～5 分钟。在国内经常会一直停在 `==> Installing OpenSSH Server` 不动，超过 10 分钟就按 Ctrl+C 中断，按下一节改用 MSI 安装包，装完再运行一次脚本。脚本检测到 sshd 已经存在，会跳过安装。

### 从 MSI 安装 OpenSSH Server

Windows 更新装不上时，用 OpenSSH 官方发布的 MSI 安装包。

1. 打开 <https://github.com/PowerShell/Win32-OpenSSH/releases/latest>，下载 `OpenSSH-Win64-v版本号.msi`（ARM 电脑下载 `ARM64` 那个）。

   浏览器打不开 GitHub 或者很慢的话，可以借 [proxy](../proxy/) 下的代理，经 Mac 下载。`curl.exe` 不能简写成 `curl`，在 Windows PowerShell 里 `curl` 是另一个命令的别名：

   ```powershell
   $f = "$env:TEMP\OpenSSH-Win64.msi"
   curl.exe -L --fail -x http://PROXY_USER:PROXY_PASS@SERVER_IP:23128 -o $f https://github.com/PowerShell/Win32-OpenSSH/releases/download/版本标签/OpenSSH-Win64-v版本号.msi
   ```

2. 校验文件。GitHub 发布页面上每个文件旁边都有 `sha256:` 开头的校验值，和下面的输出对比，一致才安装：

   ```powershell
   $f = "下载的 msi 的完整路径"
   (Get-FileHash $f -Algorithm SHA256).Hash
   ```

3. 静默安装，十几秒，没有界面：

   ```powershell
   Start-Process msiexec.exe -ArgumentList "/i `"$f`" /qn /norestart" -Wait
   Get-Service sshd
   ```

   能列出 `sshd` 服务就装好了。MSI 版装在 `C:\Program Files\OpenSSH`，配置文件和系统自带的版本一样在 `C:\ProgramData\ssh`，后续脚本两种都支持。

之前中断的 Windows 更新安装，之后可能会在后台自己完成，系统里就有两套 OpenSSH。用 `(Get-ItemProperty HKLM:\SYSTEM\CurrentControlSet\Services\sshd).ImagePath` 可以看到服务实际用的是哪一套。两套共用同一份配置，不影响使用。

脚本最后会打印一段 `SEND EVERYTHING BELOW THIS LINE` 之后的内容，大致是：

```
whoami:              desktop-xxxx\用户名
sshd:                Running / Automatic
listening on :22:
  TCP    127.0.0.1:22    0.0.0.0:0    LISTENING    1234
administrators:
  DESKTOP-XXXX\用户名
relay server fingerprint:
256 SHA256:xxxxxxxx 服务器IP (ED25519)
windows host fingerprint:
256 SHA256:yyyyyyyy ... (ED25519)
tunnel public key:
ssh-ed25519 AAAA... windows-relay
```

逐项检查：

| 项目 | 应该是 |
|---|---|
| `whoami` | 反斜杠后面那段就是 `WIN_USER`，Mac 的 `~/.ssh/config` 里 `Host win` 的 `User` 要和它一致 |
| `sshd` | `Running / Automatic` |
| `listening on :22` | 只有 `127.0.0.1:22`，没有 `0.0.0.0:22` |
| `administrators` | 包含 `whoami` 的那个账号 |
| `relay server fingerprint` | 和服务器上 `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` 的结果一致。**不一致就停下**，删掉 `C:\ProgramData\ssh-relay\known_hosts`，查明原因再继续 |
| `windows host fingerprint` | 记下来，第 5 步在 Mac 上第一次连接时核对 |
| `tunnel public key` | 复制下来，第 3 步要用 |

## 第 3 步（服务器）：放行 Windows 的隧道密钥

把第 2 步输出的 `tunnel public key` 那一行追加到 `tunnel` 账号的 `authorized_keys`，整条内容在同一行：

```bash
echo 'restrict,port-forwarding,permitlisten="localhost:2223",command="/bin/false" ssh-ed25519 AAAA...Windows的隧道公钥... windows-relay' >> /home/tunnel/.ssh/authorized_keys
```

## 第 4 步（Windows）：安装隧道

```powershell
powershell -ExecutionPolicy Bypass -File .\install-tunnel.ps1 -ServerIp SERVER_IP
```

脚本先用隧道密钥登录一次服务器，确认第 3 步已经做好。服务器还没放行的话，会报 `The relay server rejected the tunnel key` 并停下，做完第 3 步再运行即可。

确认通过后，它会：

1. 生成 `C:\ProgramData\ssh-relay\tunnel.ps1`。这个脚本循环运行 ssh 反向隧道，断开 15 秒后重连。
2. 注册计划任务 `ssh-relay-tunnel`：开机启动，以 SYSTEM 身份运行，不需要有人登录。
3. 立即启动任务，等 10 秒，打印状态。

正常的输出：

```
task state: Running
ssh processes for the tunnel:
  pid 5678
tunnel.log (last 15 lines):
  (locked by the running ssh process - this is normal while the tunnel is connected)
```

ssh 连着的时候会独占日志文件，所以读不出来，这正说明隧道在运行。ssh 断开后日志就能读了，里面有断开的原因，以及每次重连的时间。

这时在服务器上应该能看到隧道端口：

```bash
ss -ltn | grep 2223
# LISTEN 0  128  127.0.0.1:2223  0.0.0.0:*
# LISTEN 0  128      [::1]:2223     [::]:*
```

## 第 5 步（Mac）：测试

```bash
ssh win 'hostname; whoami'
```

第一次连接会提示确认主机指纹，和第 2 步输出的 `windows host fingerprint` 对比，一致后输入 `yes`。能打印出 Windows 的主机名和用户名，就全部通了。

再测一下 Claude 常用的几种操作：

```bash
ssh win '[Console]::OutputEncoding=[Text.Encoding]::UTF8; Get-ChildItem $env:USERPROFILE\Desktop | Select-Object -First 5 Name'
echo test > /tmp/t.txt && scp /tmp/t.txt win:C:/Users/WIN_USER/Desktop/ && ssh win 'Get-Content $env:USERPROFILE\Desktop\t.txt; Remove-Item $env:USERPROFILE\Desktop\t.txt'
```

最后重启一次 Windows，不登录，等两分钟后在 Mac 上再执行 `ssh win hostname`，确认开机自启是好的。

接下来按 [claude-control-windows.md](claude-control-windows.md) 第 11 步，把使用说明写进 Mac 上的 `~/.claude/CLAUDE.md`。

## 脚本对 Windows 做了哪些改动

| 改动 | 位置 |
|---|---|
| 安装 OpenSSH Server，服务设为自动启动 | Windows 可选功能、服务 `sshd` |
| SSH 默认 shell 设为 Windows PowerShell | 注册表 `HKLM:\SOFTWARE\OpenSSH\DefaultShell` |
| 在 sshd 配置开头加 `ListenAddress 127.0.0.1`、`PasswordAuthentication no`、`KbdInteractiveAuthentication no` | `C:\ProgramData\ssh\sshd_config`，原文件备份为 `sshd_config.bak` |
| 禁用入站防火墙规则 | 规则 `OpenSSH-Server-In-TCP` |
| 插电时不睡眠、不休眠 | 电源计划 |
| 授权 Mac 的公钥 | `C:\ProgramData\ssh\administrators_authorized_keys`、`%USERPROFILE%\.ssh\authorized_keys` |
| 隧道密钥、服务器主机密钥、隧道脚本和日志 | `C:\ProgramData\ssh-relay\`，只有 SYSTEM 和管理员能访问 |
| 计划任务 | `ssh-relay-tunnel` |

## 排错

| 现象 | 原因 | 处理 |
|---|---|---|
| 运行脚本报“无法加载，因为在此系统上禁止运行脚本” | 没加 `-ExecutionPolicy Bypass`，或用了 `.\setup-sshd.ps1` 直接运行 | 按文中的写法，用 `powershell -ExecutionPolicy Bypass -File` 运行 |
| 报 `The script ... cannot be run because it contains a "#requires" statement for running as Administrator` | PowerShell 不是以管理员身份打开的 | 关掉，右键“以管理员身份运行”重新打开 |
| `setup-sshd.ps1` 一直停在 `==> Installing OpenSSH Server`，或报 `OpenSSH Server could not be installed` | 无法从 Windows 更新下载，国内很常见 | Ctrl+C 中断，按“从 MSI 安装 OpenSSH Server”安装，然后重新运行脚本 |
| 读 `tunnel.log` 时报“文件正由另一进程使用” | ssh 连着的时候会独占日志文件 | 正常现象，说明隧道在运行。要看日志就等 ssh 断开，或先 `Stop-ScheduledTask -TaskName ssh-relay-tunnel` 再看，看完 `Start-ScheduledTask` |
| Mac 上 `ssh win` 的拒绝信息里有 `keyboard-interactive` | sshd 配置缺少 `KbdInteractiveAuthentication no` | 重新运行 `setup-sshd.ps1` |
| `setup-sshd.ps1` 报 `ssh-keyscan could not reach` | Windows 连不上服务器的 22 端口 | 检查网络；确认 `ssh root@SERVER_IP` 能连上 |
| `install-tunnel.ps1` 报 `rejected the tunnel key` | 第 3 步还没做，或公钥贴错了 | 检查服务器 `/home/tunnel/.ssh/authorized_keys` 里那一行 |
| `tunnel.log` 里有 `Bad owner` 或 `UNPROTECTED PRIVATE KEY FILE` | 私钥的属主或权限不对 | 重新运行 `setup-sshd.ps1`，它会修正权限 |
| `tunnel.log` 里有 `remote port forwarding failed for listen port 2223` | 服务器上旧会话还占着 2223；或服务器上 `permitlisten` 写的端口不对 | 等 90 秒左右会自动恢复；检查第 3 步的端口 |
| Mac 上 `ssh win` 报 `Permission denied (publickey)` | `whoami` 的账号和 Mac 配置里的 `User` 不一致；或 Mac 公钥没加对 | 核对 `User`；重新运行 `setup-sshd.ps1`；看 Windows 的“事件查看器 → 应用程序和服务日志 → OpenSSH → Operational” |
| Mac 上 `ssh win` 报 `connect failed: Connection refused` | 服务器上 2223 没人监听，隧道没连上 | 在 Windows 上看任务状态和 `tunnel.log` |

更多问题见 [claude-control-windows.md](claude-control-windows.md) 的排错部分。

## 卸载

Windows：

```powershell
# 只删隧道
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
# 同时移除 OpenSSH Server
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -RemoveSshd
```

服务器和 Mac 上的清理见 [claude-control-windows.md](claude-control-windows.md) 的卸载部分。
