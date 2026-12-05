# 原理：Windows 如何经中转服务器和 Mac 访问 Claude

这套方案由三样东西拼起来：HTTP 代理、代理串联、反向 SSH 隧道。本文先讲每一样是什么，再跟着一次请求从头走一遍。具体配置步骤见 [full-setup.md](full-setup.md) 和 [windows-usage.md](windows-usage.md)。

```
Windows ──HTTP 代理──▶ 中转服务器:23128 ──▶ 中转服务器 localhost:8888 ══SSH 隧道══▶ Mac:8888 ──▶ Claude
                       (tinyproxy, 带密码)    (Mac 隧道的入口)                        (tinyproxy)
```

## 1. HTTP 代理如何转发 HTTPS：CONNECT

Claude Code 访问的是 `https://api.anthropic.com`。设置了 `HTTPS_PROXY` 之后，它不直接连 Claude，而是先连代理，发一个明文请求：

```
CONNECT api.anthropic.com:443 HTTP/1.1
Proxy-Authorization: Basic UFJPWFlfVVNFUjpQUk9YWV9QQVNT
```

意思是“请帮我连到 `api.anthropic.com` 的 443 端口”。代理连上目标后回复 `200 Connection established`，之后它就只是一根管子，把两头的字节原样搬运。

接下来 Claude Code 在这根管子里和 Claude 的服务器做 TLS 握手，之后的对话内容全部加密。代理只知道连的是哪个域名，看不到也改不了内容。

所以 Windows 到中转服务器这一段用普通的 HTTP 代理（`http://` 开头的代理地址），不用 HTTPS 代理也没关系：明文的只有 CONNECT 这一行和代理密码，对话内容本来就由 HTTPS 自己加密。

## 2. 代理密码：BasicAuth

`Proxy-Authorization` 的值是 `用户名:密码` 的 Base64 编码（上面的例子就是 `PROXY_USER:PROXY_PASS` 编码后的结果）。Base64 只是编码，不是加密，谁截获了都能直接还原。

中转服务器上的 tinyproxy 对每个请求都检查这个头：

| 情况 | 返回 |
|---|---|
| 没带 `Proxy-Authorization` | `407` |
| 用户名或密码不对 | `401`（tinyproxy 1.11.2；1.11.3 起改为 `407`） |
| 正确 | 放行 |

这些状态码是代理对 CONNECT 请求的回应。用 curl 查看时要用 `-w "%{http_connect}"`；`%{http_code}` 是目标网站的状态码，代理拒绝时它只会显示 `000`。

公网代理只靠这个密码保护，而 Windows 所在的网络能看到这个密码。

## 3. 代理串联：Upstream

中转服务器上的 tinyproxy 不自己去连 Claude，因为服务器所在的网络访问 Claude 会被拒（返回 `403`）。它的配置里有一行：

```
Upstream http 127.0.0.1:8888
```

收到 CONNECT 后，它转身对 `127.0.0.1:8888` 发出同样的 CONNECT，让下一个代理去连。

转发时它只传 `CONNECT api.anthropic.com:443` 这一行，不附带 Windows 的 IP。Mac 和 Claude 都看不到 Windows 的 IP，原因就在这里。

## 4. 反向 SSH 隧道：让服务器找得到 Mac

服务器本机的 `8888` 其实不是代理，而是 Mac 打过来的隧道入口。

Mac 在路由器后面，没有公网 IP，外面的机器主动连不进来。但 Mac 可以主动连出去，所以由 Mac 主动 SSH 到服务器，并带上参数：

```
-R localhost:8888:127.0.0.1:8888
```

意思是：

> 请服务器在它自己的 `localhost:8888` 上监听。有人连这个端口，就把数据通过这条 SSH 连接送回来，交给 Mac 的 `127.0.0.1:8888`。

数据走的是 Mac 主动建立的连接，所以路由器上不用开任何端口。Mac 上的 launchd 负责在 SSH 断开时自动重连。

Mac 的 `127.0.0.1:8888` 上是另一个 tinyproxy。它收到 CONNECT 后真正去连 Claude，所以 Claude 看到的来源 IP 是 Mac 的公网 IP。

## 一次请求完整走一遍

```
① Windows 上的 Claude Code
      │  TCP 连接 中转服务器:23128
      │  明文发送：CONNECT api.anthropic.com:443 + 代理密码
      ▼
② 中转服务器的 tinyproxy（23128）
      │  验证密码，通过
      │  转给上游：CONNECT api.anthropic.com:443（不带 Windows 的 IP）
      ▼
③ 中转服务器的 localhost:8888（Mac 隧道的入口，不是代理）
      │  数据装进 Mac 主动建立的那条 SSH 连接，加密传输
      ▼
④ Mac 的 tinyproxy（127.0.0.1:8888）
      │  在它看来请求来自 127.0.0.1
      │  从 Mac 的网络连接 api.anthropic.com:443
      ▼
⑤ Claude 的服务器
      │  看到的来源 IP 是 Mac 的公网 IP
      ▼
   回复 200 Connection established，沿原路返回

⑥ 此后 Windows 和 Claude 之间建立 TLS，②③④ 只搬运加密后的字节，看不到内容
```

## 各段的加密情况

| 段 | 传输方式 | 第三方能看到什么 |
|---|---|---|
| Windows → 中转服务器 | 普通 TCP 上的 HTTP 代理协议 | 代理密码、目标域名；内容是 TLS 加密的 |
| 中转服务器 → Mac | SSH 隧道 | 只能看到一条 SSH 连接 |
| Mac → Claude | 直连 | 只能看到 Mac 在连 Claude；内容是 TLS 加密的 |
| Windows ↔ Claude | 端到端 TLS | 只有两端能解密，中间的两个代理和隧道都看不到 |

## 为什么设计成这样

- **为什么需要中转服务器**：Windows 和 Mac 都没有公网 IP，彼此连不上，需要一个双方都能主动连过去的中间点。
- **为什么出口必须是 Mac**：中转服务器访问 Claude 会被拒，Mac 的网络可以访问。
- **为什么服务器上要两个端口**：
  - `8888`：Mac 隧道的入口，没有密码，只监听本机。
  - `23128`：对外的入口，加了密码。

  分开以后，没有密码的那个永远不暴露到公网。
- **为什么 Mac 上也要一个代理**：隧道只能把数据送到 Mac 上一个固定的端口，没法根据请求决定去连哪个网站。这一步必须由 Mac 上的代理来完成。

## SSH 隧道方式有什么不同

如果 Windows 改用 [windows-usage.md](windows-usage.md) 里的 SSH 隧道方式（`ssh -N -L 8888:127.0.0.1:8888`），链路会变成：

```
Windows 127.0.0.1:8888 ══SSH══▶ 中转服务器 localhost:8888 ══SSH 隧道══▶ Mac:8888 ──▶ Claude
```

第 ① 步的 CONNECT 请求是在 Windows 本机发给 `127.0.0.1:8888` 的，再由 SSH 加密送到服务器，直接进入 Mac 隧道的入口，不经过 23128 上的公网代理，也不需要代理密码。

代价是：

- 每次使用前都要先开 SSH 隧道。
- 服务器的 SSH 登录日志会记下 Windows 的 IP。

好处是 Windows 所在网络只能看到一条连到服务器的 SSH 连接，看不到代理密码和目标域名。
