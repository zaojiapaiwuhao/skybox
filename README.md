# SkyBox

个人自用的 VPS 节点及网站一键部署管理脚本，基于 sing-box + Nginx。

支持 Shadowsocks、VLESS-REALITY 节点管理及 SkyVault Drive 网站部署，提供证书自动续签、配置备份、版本更新等功能。

## ✨ 功能介绍

- Shadowsocks 节点管理，支持多节点及多种加密方式
- VLESS-REALITY 节点管理，支持密钥及 UUID 管理
- SkyVault Drive 网站一键部署及更新
- Let's Encrypt SSL 证书申请及自动续签
- 节点分享链接及二维码生成
- Mihomo / Clash Meta / sing-box 配置导出
- sing-box 版本检查、更新及回退
- 节点配置备份与恢复
- 服务状态查看及运行日志
- 独立删除节点、网站及完整卸载

## 🖥️ 系统要求

- Debian / Ubuntu
- systemd
- Root 权限
- 公网 IPv4

## 🚀 一键运行

```bash
curl -fsSL https://raw.githubusercontent.com/zaojiapaiwuhao/skybox/main/skybox.sh -o skybox.sh && bash skybox.sh
```

## ⌨️ 快捷命令

首次运行后，输入以下命令即可进入管理菜单：

```bash
sk
```

或

```bash
skybox
```

## 📋 管理菜单

```text
================================================
             SkyBox 管理系统
================================================

1) Shadowsocks 节点管理
2) SkyVault Drive 网站管理
3) VLESS-REALITY 节点管理
4) 查看分享链接 / 导出配置
5) 查看服务状态
6) 查看运行日志
7) 重启或重新加载服务
8) 更新管理
9) 备份与恢复
10) 删除与卸载管理
0) 退出

================================================
```

## 📦 部署顺序

### 仅使用 Shadowsocks

直接进入 Shadowsocks 节点管理，新增节点即可，无需域名和网站。

### 使用 VLESS-REALITY

1. 将域名 A 记录解析到 VPS 公网 IPv4
2. 如果使用 Cloudflare，请关闭代理（灰云）
3. 确保域名没有 AAAA 记录
4. 放行服务器所需端口
5. 进入网站管理，部署 SkyVault Drive
6. 确认证书及本机 HTTPS 正常
7. 进入 VLESS-REALITY 节点管理，新增节点
8. 获取分享链接或二维码

## 🔌 端口说明

| 端口 | 用途 |
| --- | --- |
| 80/TCP | SSL 证书申请及自动续签 |
| 443/TCP | VLESS-REALITY 默认端口 |
| 8388/TCP+UDP | Shadowsocks 默认端口 |
| 8443/TCP | Nginx 本地 HTTPS 服务 |
| 自定义端口 | 根据节点实际配置放行 |

> 8443 仅监听本机 127.0.0.1，无需对公网开放。

## 🔄 更新管理

运行 `sk`，选择 `8` 进入更新管理。

- 检查 sing-box 版本
- 更新 sing-box 稳定版
- 更新 SkyVault Drive 网站
- 更新 SkyBox 管理脚本
- 回退 sing-box 版本

也可以重新执行一键运行命令，获取新版管理脚本。

## 📁 相关目录

| 路径 | 说明 |
| --- | --- |
| `/etc/skybox/` | SkyBox 配置目录 |
| `/etc/skybox/nodes.json` | 节点数据库 |
| `/etc/sing-box/config.json` | sing-box 配置文件 |
| `/var/www/skyvault-drive/` | 网站文件 |
| `/var/www/skybox-acme/` | 证书验证目录 |
| `/etc/nginx/conf.d/skyvault-drive.conf` | Nginx 网站配置 |
| `/etc/letsencrypt/live/` | SSL 证书目录 |
| `/var/backups/skybox/` | 配置备份目录 |

## ⚠️ 注意事项

- REALITY 节点依赖本机 Nginx HTTPS 服务。
- 存在 REALITY 节点时，请勿直接删除网站配置及证书。
- 节点密码、私钥、分享链接及备份文件请妥善保管。
- 配置备份不包含完整的网站资源及证书账户。
- 更新或卸载前建议做好备份。

---

仅供个人自用。
