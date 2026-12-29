# SkyBox

基于 **sing-box + Caddy + SkyVault Drive** 的一键部署与管理脚本。

支持在 Debian / Ubuntu VPS 上部署 VLESS-REALITY 和 Shadowsocks 节点，并使用自行部署的 SkyVault Drive 静态网站作为 REALITY 的 TLS 握手目标。

通过简单的中文菜单完成安装、网站更新、节点信息查看和服务管理。

## 功能特点

- **VLESS-REALITY**：支持 VLESS + REALITY + Vision。
- **Shadowsocks**：支持 Shadowsocks 2022 加密协议。
- **SkyVault Drive**：自动从 GitHub 拉取并部署静态网站。
- **Caddy**：在本机提供 HTTPS 网站，作为 REALITY 握手目标。
- **HTTPS 证书**：使用 Certbot 申请 Let's Encrypt 证书。
- **自动续订**：通过 Certbot 定时任务续订证书。
- **节点分享**：生成 VLESS 和 Shadowsocks 客户端连接链接。
- **中文管理菜单**：支持服务状态、日志查看和重启。
- **快捷命令**：安装完成后使用 `sudo sk` 打开管理菜单。

## 系统要求

| 项目 | 要求 |
|---|---|
| 操作系统 | Debian / Ubuntu |
| 系统管理 | systemd |
| VPS | 具有公网 IPv4 |
| 域名 | 已解析到 VPS |
| DNS | 推荐 Cloudflare DNS only |
| 权限 | root 或 sudo |
| 网络 | 能够访问 GitHub 和软件安装源 |

建议在全新 VPS 上安装，避免与现有网站或代理服务发生端口冲突。

## 一键安装

连接 VPS 后，执行：

```bash
curl -fsSL https://raw.githubusercontent.com/zaojiapaiwuhao/skybox/main/skyvault-drive.sh -o /tmp/skyvault-drive.sh && sudo bash /tmp/skyvault-drive.sh
```

运行后，按照中文菜单提示操作。

首次安装选择：

**1）首次安装网站 + HTTPS + VLESS-REALITY + SS**

输入自己的域名，脚本将尝试完成依赖安装、网站部署、证书申请和节点配置。

## 管理菜单

| 选项 | 功能 |
|---|---|
| 1 | 首次安装网站 + HTTPS + VLESS-REALITY + SS |
| 2 | 更新 SkyVault Drive 网站 |
| 3 | 查看节点分享链接 |
| 4 | 查看服务状态 |
| 5 | 查看运行日志 |
| 6 | 重启 Caddy 和 sing-box |
| 7 | 删除本脚本配置，保留证书和软件包 |
| 0 | 退出 |

安装成功后，可以使用：

```bash
sudo sk
```

重新进入管理菜单。

## 网络端口

| 端口 | 协议 | 用途 |
|---|---|---|
| 80 | TCP | HTTPS 证书申请与续订 |
| 443 | TCP | VLESS-REALITY |
| 8388 | TCP / UDP | Shadowsocks |
| 8443 | TCP（仅本机） | Caddy HTTPS 握手目标 |

8443 端口只监听 `127.0.0.1`，无需在 VPS 防火墙中对公网开放。

## Cloudflare DNS 设置

在 Cloudflare DNS 管理页面添加 A 记录：

- **名称**：你准备使用的子域名
- **IPv4 地址**：VPS 公网 IPv4
- **代理状态**：DNS only（灰色云朵）

普通 Cloudflare CDN 代理不能直接转发本项目使用的 VLESS-REALITY TCP 连接。

## 工作原理

SkyBox 使用以下组件：

1. **sing-box** 对外提供 VLESS-REALITY 和 Shadowsocks 服务。
2. **Caddy** 在本机运行 SkyVault Drive HTTPS 网站。
3. **REALITY** 将需要转发的 TLS 握手连接交给本机 Caddy。
4. **Certbot** 通过 HTTP-01 验证申请和续订网站证书。

SkyVault Drive 网站主要用于 REALITY 握手，不需要作为普通公网网站使用。

## 更新管理脚本

当 GitHub 仓库中的脚本更新后，可以执行：

```bash
curl -fsSL https://raw.githubusercontent.com/zaojiapaiwuhao/skybox/main/skyvault-drive.sh -o /tmp/skyvault-drive.sh && sudo install -m 700 /tmp/skyvault-drive.sh /usr/local/bin/sk
```

之后执行：

```bash
sudo sk
```

即可使用新版管理菜单。

## 注意事项

1. 安装前确认域名解析正确。
2. 确保 VPS 防火墙和云服务商安全组允许所需端口。
3. 请勿公开 REALITY 私钥、UUID、Shadowsocks 密码等连接凭据。
4. 不建议在已经运行其他 Caddy 或 sing-box 服务的 VPS 上直接初始化。
5. 当前脚本已经过 Bash 语法检查，但尚未完成真实 VPS 环境下的端到端验证。
6. 安装成功不代表节点已经通过实际客户端连接测试，请进一步检查 REALITY 握手和 Shadowsocks 连接。

## 项目地址

GitHub：

https://github.com/zaojiapaiwuhao/skybox

## 免责声明

本项目用于网络技术学习、个人服务器管理及合法的加密通信。

使用者应遵守所在地法律法规及云服务提供商的服务条款。

本项目按现状提供，不保证适用于所有系统环境和网络条件。

## License

目前尚未指定开源许可证。
