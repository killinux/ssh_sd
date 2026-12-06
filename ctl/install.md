# 安装：让 Mac 上的 Claude 控制 Windows

Claude Code 只装在 Mac 上，通过 SSH 在 Windows 上执行命令、传文件。Windows 和 Mac 都没有公网 IP，彼此连不上，所以借一台有公网 IP 的中转服务器：

- Windows 开机后主动连到服务器，开一条反向隧道。
- Mac 经服务器跳转到这条隧道，登录 Windows 的 SSH。

```
Mac 上的 Claude Code
   │  ssh win '命令'
   ▼
中转服务器 ── 用跳转密钥登录，只能连 localhost:2223
   │
   ▼
服务器 localhost:2223 ══反向隧道══▶ Windows 127.0.0.1:22（OpenSSH Server）
                         ▲
        Windows 开机自动连出去，断线重连（计划任务）
```

Mac 和 Windows 之间是端到端的 SSH 加密，服务器只转发加密后的字节。服务器上不保存能登录 Windows 的密钥。

装好以后怎么用，见 [usage.md](usage.md)。

## 约定

| 名称 | 含义 |
|---|---|
| `SERVER_IP` | 中转服务器的公网 IP |
| `WIN_USER` | 登录 Windows 用的账号，要是管理员。在 Windows 上运行 `whoami`，取反斜杠后面那段 |
| `MAC_PUBKEY` | Mac 上 `~/.ssh/id_ed25519_win.pub` 的内容，一整行，以 `ssh-ed25519` 开头 |
| `2223` | 服务器上 Windows 隧道的端口，只监听服务器本机 |

- 每一步都标了在哪台机器上执行。
- 服务器上的命令以 root 身份运行。示例按 RHEL 系写，Debian / Ubuntu 上把 `systemctl reload sshd` 换成 `systemctl reload ssh`。
- Windows 上的命令在**以管理员身份运行的 PowerShell** 里执行：开始菜单搜 PowerShell，右键“以管理员身份运行”。
- 真实 IP、用户名、密码和密钥不要写进仓库。

## 第 1 步（服务器）：准备隧道账号

服务器上已经有 `tunnel` 账号和 `Match User tunnel` 配置块的话（比如做过 [proxy](../proxy/install.md) 那套），跳过这一步。

```bash
id tunnel >/dev/null 2>&1 || useradd -m -s /usr/sbin/nologin -c "reverse ssh tunnel" tunnel
usermod -p '*' tunnel
install -d -m 700 -o tunnel -g tunnel /home/tunnel/.ssh
touch /home/tunnel/.ssh/authorized_keys
chown tunnel:tunnel /home/tunnel/.ssh/authorized_keys
chmod 600 /home/tunnel/.ssh/authorized_keys

if ! grep -q '^Match User tunnel' /etc/ssh/sshd_config; then
  cp -p /etc/ssh/sshd_config /etc/ssh/sshd_config.bak.$(date +%Y%m%d-%H%M%S)
  cat >> /etc/ssh/sshd_config <<'EOF'

# Reverse SSH tunnel account
Match User tunnel
    ClientAliveInterval 30
    ClientAliveCountMax 3
    AllowTcpForwarding remote
    PasswordAuthentication no
    PermitTTY no
    X11Forwarding no
    AllowAgentForwarding no
EOF
fi
sshd -t && systemctl reload sshd
```

- `tunnel` 账号拿不到 shell，只用来建隧道。`usermod -p '*'` 让它没有可用的密码，同时不影响公钥登录。
- `ClientAliveInterval 30`、`ClientAliveCountMax 3`：Windows 断网后留下的旧会话，服务器大约 90 秒内清掉。不加的话，Windows 重连时 2223 还被旧会话占着。
- `sshd -t` 检查配置语法，通过了才重载，重载不会断开已有的连接。报错的话，用备份的 `sshd_config.bak.*` 还原。
- 服务器开着 SELinux、公钥登录被拒时，执行 `restorecon -R /home/tunnel/.ssh`。

## 第 2 步（Mac）：生成密钥，配置 SSH 别名

Mac 需要两把密钥：一把登录 Windows，一把在服务器上做跳转。

```bash
ssh-keygen -t ed25519 -C mac-to-windows -f ~/.ssh/id_ed25519_win
ssh-keygen -t ed25519 -N '' -C mac-jump-to-windows -f ~/.ssh/id_ed25519_jump_win
```

- 登录 Windows 的密钥建议设口令。下面的 `UseKeychain` 会把口令存进钥匙串，Claude 在后台执行 `ssh win` 时不会卡在输口令上。
- 跳转密钥在服务器上会被限制得只能做跳转，可以不设口令。

在 `~/.ssh/config` 里加上，`SERVER_IP` 和 `WIN_USER` 换成实际值：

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

- `HostName localhost` 是在服务器上解析的，指服务器的 2223 端口，也就是 Windows 的隧道。必须写 `localhost`：服务器按字面匹配下一步的 `permitopen`，写成 `127.0.0.1` 会被拒。
- `HostKeyAlias windows-pc`：用这个名字单独记录 Windows 的主机密钥，不和别的 `localhost` 记录混在一起。

## 第 3 步（服务器）：放行 Mac 的跳转密钥

把 Mac 上 `~/.ssh/id_ed25519_jump_win.pub` 的内容加进 root 的 `authorized_keys`，整条内容必须在同一行：

```bash
echo 'restrict,port-forwarding,permitopen="localhost:2223",command="/bin/false" ssh-ed25519 AAAA...跳转公钥... mac-jump-to-windows' >> ~/.ssh/authorized_keys
```

这把密钥只能打开到 `localhost:2223` 的通道，拿不到 shell。它泄露了，对方最多能连到 Windows 的 sshd 门口，没有 Windows 授权过的私钥还是登录不了。

## 第 4 步（Windows）：获取脚本

Windows 上要做的配置都写成了 [windows/](windows/) 下的 PowerShell 脚本。脚本可以重复运行，已经做过的步骤会跳过。

装了 git 的话：

```powershell
cd $env:USERPROFILE
git clone https://github.com/killinux/ssh_sd.git
cd ssh_sd\ctl\windows
```

已经 clone 过的话，进入 `ssh_sd` 目录执行 `git pull`，再进入 `ctl\windows`。没有 git 的话，在浏览器里打开仓库页面，点 Code → Download ZIP，解压后进入 `ctl\windows` 目录。

## 第 5 步（Windows）：安装和配置 sshd

```powershell
powershell -ExecutionPolicy Bypass -File .\setup-sshd.ps1 -ServerIp SERVER_IP -MacPubKey "MAC_PUBKEY"
```

`MAC_PUBKEY` 两边的双引号不能省，公钥里有空格。`-ExecutionPolicy Bypass` 只对这一次运行生效，不改系统的执行策略。

脚本会做这些事：
- 安装 OpenSSH Server，设为开机自启。
- 让 sshd 只监听 `127.0.0.1`、只允许密钥登录。
- 把默认 shell 设为 PowerShell。
- 关闭入站防火墙规则。
- 设置插电时不睡眠。
- 授权 Mac 的公钥。
- 生成隧道密钥，并记录服务器的主机密钥。

最后会打印一段检查信息，逐项核对：

| 项目 | 应该是 |
|---|---|
| `whoami` | 反斜杠后面那段就是 `WIN_USER`，要和 Mac 上 `Host win` 的 `User` 一致 |
| `sshd` | `Running / Automatic` |
| `listening on :22` | 只有 `127.0.0.1:22`，没有 `0.0.0.0:22` |
| `relay server fingerprint` | 和服务器上 `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` 的结果一致。**不一致就停下**，删掉 `C:\ProgramData\ssh-relay\known_hosts`，查明原因再继续 |
| `windows host fingerprint` | 记下来，第 8 步第一次连接时核对 |
| `tunnel public key` | 复制下来，第 6 步要用 |

### 一直卡在 `Installing OpenSSH Server`：改用 MSI 安装

脚本默认从 Windows 更新下载 OpenSSH Server，在国内经常装不上。超过 10 分钟没动静，就按 Ctrl+C 中断，改用 OpenSSH 官方的 MSI 安装包：

1. 打开 <https://github.com/PowerShell/Win32-OpenSSH/releases/latest>，下载 `OpenSSH-Win64-v版本号.msi`（ARM 电脑下载 `ARM64` 那个）。

   浏览器打不开 GitHub 的话，可以借 [proxy](../proxy/usage.md) 那套代理下载。`代理地址` 换成那篇文档里的 `PROXY` 地址，注意里面是代理服务器的 IP，不一定是本文的 `SERVER_IP`。`curl.exe` 不能简写成 `curl`，在 PowerShell 里 `curl` 是另一个命令的别名：

   ```powershell
   $f = "$env:TEMP\OpenSSH-Win64.msi"
   curl.exe -L --fail -x 代理地址 -o $f 下载链接
   ```

2. 校验文件。发布页上每个文件旁边都有 `sha256:` 开头的校验值，和下面命令的输出对比，一致才安装：

   ```powershell
   (Get-FileHash $f -Algorithm SHA256).Hash
   ```

3. 静默安装，然后重新运行 `setup-sshd.ps1`。脚本检测到 sshd 已经存在，会跳过安装：

   ```powershell
   Start-Process msiexec.exe -ArgumentList "/i `"$f`" /qn /norestart" -Wait
   Get-Service sshd
   ```

## 第 6 步（服务器）：放行 Windows 的隧道密钥

把第 5 步输出的 `tunnel public key` 那一行追加到 `tunnel` 账号的 `authorized_keys`，整条内容必须在同一行：

```bash
echo 'restrict,port-forwarding,permitlisten="localhost:2223",command="/bin/false" ssh-ed25519 AAAA...Windows 的隧道公钥... windows-relay' >> /home/tunnel/.ssh/authorized_keys
```

这把密钥只能在服务器上监听 `localhost:2223`，拿不到 shell。

## 第 7 步（Windows）：安装隧道

```powershell
powershell -ExecutionPolicy Bypass -File .\install-tunnel.ps1 -ServerIp SERVER_IP
```

脚本先用隧道密钥试着登录一次服务器。第 6 步没做好的话，它会报 `The relay server rejected the tunnel key` 并停下。

通过后，它会：
1. 生成 `C:\ProgramData\ssh-relay\tunnel.ps1`。这个脚本循环运行 ssh 反向隧道，断开 15 秒后重连。
2. 注册计划任务 `ssh-relay-tunnel`：开机启动，以 SYSTEM 身份运行，不需要有人登录。
3. 立即启动这个任务。

正常输出里有 `task state: Running`。这时读不出 `tunnel.log` 是正常的，ssh 连着的时候会独占这个文件。

在服务器上确认隧道端口：

```bash
ss -ltn | grep 2223
# LISTEN 0  128  127.0.0.1:2223  0.0.0.0:*
# LISTEN 0  128      [::1]:2223     [::]:*
```

## 第 8 步（Mac）：测试

```bash
ssh win 'hostname; whoami'
```

第一次连接会提示确认主机指纹，和第 5 步输出的 `windows host fingerprint` 对比，一致后输入 `yes`。能打印出 Windows 的主机名和用户名，就全部通了。

最后重启一次 Windows，不要登录，等两分钟后在 Mac 上再执行 `ssh win hostname`，确认开机自启没问题。

## 第 9 步（Mac）：告诉 Claude 怎么用

在 Mac 上的 `~/.claude/CLAUDE.md` 里加上下面这段，没有这个文件就新建。`WIN_USER` 换成实际值：

````markdown
## 控制 Windows 电脑

- 用 `ssh win '<PowerShell 命令>'` 在 Windows 上执行命令。远程默认 shell 是 Windows PowerShell 5.1。
- 输出里有中文时，命令前面加 `[Console]::OutputEncoding=[Text.Encoding]::UTF8;`，否则会乱码。
- 传文件：`scp 本地文件 win:C:/Users/WIN_USER/Desktop/`，`scp win:C:/路径/文件 ./`。路径用正斜杠。
- 经 SSH 启动的图形程序不会出现在 Windows 桌面上，不要用这种方式打开图形程序。
- 删除文件、修改系统设置、安装卸载软件、重启之前，先问我。
- 不要停止或重启 Windows 上的 sshd 服务和 ssh-relay-tunnel 计划任务，停掉后就连不回来了。
````

## 脚本改了 Windows 的哪些地方

| 改动 | 位置 |
|---|---|
| 安装 OpenSSH Server，服务设为自动启动 | 服务 `sshd` |
| 默认 shell 设为 Windows PowerShell | 注册表 `HKLM:\SOFTWARE\OpenSSH\DefaultShell` |
| 只监听本机、只允许密钥登录 | `C:\ProgramData\ssh\sshd_config` 开头的三行，原文件备份为 `sshd_config.bak` |
| 禁用入站防火墙规则 | 规则 `OpenSSH-Server-In-TCP` |
| 插电时不睡眠、不休眠 | 电源计划 |
| 授权 Mac 的公钥 | `C:\ProgramData\ssh\administrators_authorized_keys`、`%USERPROFILE%\.ssh\authorized_keys` |
| 隧道密钥、服务器主机密钥、隧道脚本和日志 | `C:\ProgramData\ssh-relay\`，只有 SYSTEM 和管理员能访问 |
| 开机启动的隧道 | 计划任务 `ssh-relay-tunnel` |

## 卸载

Windows，在 `ctl\windows` 目录下：

```powershell
# 只删隧道
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
# 同时移除 OpenSSH Server
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -RemoveSshd
```

服务器：

```bash
sed -i '/windows-relay/d' /home/tunnel/.ssh/authorized_keys
sed -i '/mac-jump-to-windows/d' ~/.ssh/authorized_keys
```

Mac：
- 删掉 `~/.ssh/config` 里的 `relay-jump-win` 和 `win` 两段。
- 删掉 `~/.ssh/id_ed25519_win*` 和 `~/.ssh/id_ed25519_jump_win*`。
- 删掉 `~/.claude/CLAUDE.md` 里的相关说明。
- 执行 `ssh-keygen -R windows-pc`。
