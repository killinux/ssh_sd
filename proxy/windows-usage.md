# Windows 上通过代理使用 Claude

这台 Windows 不能直接访问 Claude，要借中转服务器绕到 Mac，由 Mac 代为访问。Windows 这边只做两件事：用 SSH 开一条到服务器的隧道，再让 Claude 走本机的 `127.0.0.1:8888`。

```
Claude ──▶ Windows 的 127.0.0.1:8888 ══SSH══▶ 中转服务器 ══隧道══▶ Mac ──▶ Claude 服务
```

服务器和 Mac 那边的配置见 [full-setup.md](full-setup.md)，本文假设它们已经配好。

## 约定

| 名称 | 含义 |
|---|---|
| `SERVER_IP` | 中转服务器的公网 IP，命令里要换成实际值 |
| `8888` | 代理端口，Windows 本机和服务器上用的是同一个数字 |

- 命令按 cmd 写。用 PowerShell 的话，把 `curl` 换成 `curl.exe`，把 `NUL` 换成 `$null`，把 `%USERPROFILE%` 换成 `$env:USERPROFILE`。
- 需要 Windows 10 或 11 自带的 OpenSSH 客户端（cmd 里输入 `ssh -V` 有输出即可）。
- 本文不记录真实 IP 和密码。

## 第一次配置

### 第 1 步：开隧道

```cmd
ssh -N -L 8888:127.0.0.1:8888 root@SERVER_IP
```

- 第一次连接会问 `Are you sure you want to continue connecting`，核对指纹后输入 `yes`。指纹在服务器上用 `ssh-keygen -l -f /etc/ssh/ssh_host_ed25519_key.pub` 查看。
- 然后输入服务器的密码。
- 连上以后窗口没有任何输出，光标停着不动，这是正常的。**这个窗口要一直开着**，关掉隧道就断了。

如果报 `WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!`，说明这台 Windows 以前连过这个 IP，存的是旧的主机密钥（比如服务器重装过系统）。先核对报错里的指纹和服务器上查到的一致，再删掉旧记录重连：

```cmd
ssh-keygen -R SERVER_IP
```

### 第 2 步：验证代理

另开一个 cmd 窗口：

```cmd
curl -s -o NUL -w "%{http_code}" -x http://127.0.0.1:8888 https://api.anthropic.com/
```

输出 `404` 就是通了（这个地址本身没有页面，能拿到 404 说明已经连到 Claude 的服务器）。输出 `000` 说明代理不通，看后面的排错。

### 第 3 步：让 Claude Code 走代理

用记事本打开 Claude Code 的配置文件，文件不存在时选择新建：

```cmd
mkdir %USERPROFILE%\.claude 2>NUL
notepad %USERPROFILE%\.claude\settings.json
```

文件是空的就写入：

```json
{
  "env": {
    "HTTPS_PROXY": "http://127.0.0.1:8888",
    "HTTP_PROXY": "http://127.0.0.1:8888"
  }
}
```

文件里已经有内容的话，不要整个覆盖，只在最外层的 `{ }` 里加上 `"env": { ... }` 这一段，和前后的项用逗号隔开。

这个设置只对 Claude Code 生效，不影响浏览器和其他程序。

### 第 4 步：登录 Claude

代理只解决网络问题，账号还是要在这台 Windows 上登录一次。运行：

```cmd
claude
```

首次启动会进入登录流程（也可以在里面输入 `/login`），终端里会显示一个登录网址。

Windows 的浏览器不走这个代理，打不开登录页。把那个网址复制到能访问 Claude 的设备上打开（比如那台 Mac），登录并授权后，把网页显示的授权码粘贴回 Windows 的终端。

登录成功后凭据存在 Windows 本地，以后不用再登。

## 日常使用

1. 开一个 cmd 窗口，运行隧道命令并输入密码，窗口保持开着：

   ```cmd
   ssh -N -L 8888:127.0.0.1:8888 root@SERVER_IP
   ```

2. 在另一个窗口里运行 `claude`。

用完后在隧道窗口按 Ctrl+C，或者直接关掉窗口。

## 可选：简化隧道命令

在 `C:\Users\用户名\.ssh\config`（没有就新建，文件名没有扩展名）里加上：

```
Host claude-proxy
    HostName SERVER_IP
    User root
    LocalForward 8888 127.0.0.1:8888
    ServerAliveInterval 30
    ServerAliveCountMax 3
    ExitOnForwardFailure yes
```

之后开隧道只需要：

```cmd
ssh -N claude-proxy
```

`ServerAliveInterval` 让网络断开时 ssh 在 90 秒左右自己退出，不会出现窗口还开着、实际已经不通的情况。

## 可选：用密钥代替密码

每次输密码嫌麻烦，可以给这台 Windows 配一把只能用来转发代理端口的密钥。

在 Windows 上生成密钥并显示公钥：

```cmd
ssh-keygen -t ed25519
type %USERPROFILE%\.ssh\id_ed25519.pub
```

在服务器上把公钥追加到 `authorized_keys`，整条内容必须在同一行：

```bash
echo 'restrict,port-forwarding,permitopen="127.0.0.1:8888",command="/bin/false" ssh-ed25519 AAAA...Windows的公钥... windows-proxy' >> ~/.ssh/authorized_keys
```

| 选项 | 作用 |
|---|---|
| `restrict` | 先关掉终端、端口转发、agent 转发、X11 |
| `port-forwarding` | 只把端口转发重新放开 |
| `permitopen="127.0.0.1:8888"` | 只允许转发到服务器本机的 8888，转不到别的端口 |
| `command="/bin/false"` | 拿这把密钥请求执行命令时，只会运行 `/bin/false` |

这样这把密钥只能用来连代理，拿不到服务器的 shell。只写 `restrict` 是不够的，它不拦执行命令，必须同时写 `command="/bin/false"`。

带这些限制的密钥连接时必须加 `-N`，否则会立刻断开。如果这把密钥还要用来正常登录服务器，就去掉前面的选项，只保留 `ssh-ed25519 ...` 那一段。

## 其他程序走代理

Claude 桌面版和浏览器不读 `settings.json`，要用系统代理：设置 → 网络和 Internet → 代理 → 手动设置代理，地址填 `127.0.0.1`，端口填 `8888`。

打开系统代理后，浏览器的流量也会经过 Mac 出去。HTTPS 地址只能连 443 端口，其他端口会被代理拒绝。隧道没开的时候，开着系统代理会让浏览器打不开任何网页，把代理开关关掉就恢复了。

## 排错

| 现象 | 原因 | 处理 |
|---|---|---|
| `REMOTE HOST IDENTIFICATION HAS CHANGED` | 本机存着这个 IP 的旧主机密钥 | 核对指纹后执行 `ssh-keygen -R SERVER_IP` 再连 |
| `Permission denied` | 密码输错，或密钥没加到服务器上 | 重新输入；检查服务器的 `authorized_keys` |
| `bind [127.0.0.1]:8888: Address already in use` | 已经有一个隧道窗口开着，或 8888 被别的程序占用 | 关掉多余的隧道窗口；用 `netstat -ano \| findstr :8888` 找占用的进程 |
| 验证命令输出 `000`，隧道窗口里出现 `channel N: open failed: connect failed: Connection refused` | Windows 到服务器是通的，但服务器到 Mac 这一段断了 | 在 Mac 上检查代理和隧道，见 [full-setup.md](full-setup.md) 的排错部分 |
| 验证命令输出 `000`，隧道窗口没有任何提示 | 隧道没开，或已经断了 | 重新运行隧道命令 |
| 验证通过，但 `claude` 连不上 | `settings.json` 没生效 | 检查文件路径和 JSON 格式（逗号、引号）；改完要重新启动 `claude` |
| 用着用着断了 | 隧道窗口被关了，或 Windows 睡眠、断网后隧道失效 | 重新运行隧道命令 |
