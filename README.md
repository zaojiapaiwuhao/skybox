# ☁️ SkyBox

![Version](https://img.shields.io/badge/Version-2.0-blue)
![Platform](https://img.shields.io/badge/Platform-Linux-green)
![Shell](https://img.shields.io/badge/Shell-Bash-orange)
![Debian](https://img.shields.io/badge/Debian-Supported-red)
![Ubuntu](https://img.shields.io/badge/Ubuntu-Supported-orange)

SkyVault Website Manager — 高级交互式 HTTPS 网站管理脚本。

基于 Bash 开发，提供中文交互式管理菜单，支持 Nginx 网站部署、SSL 证书申请、自动续签、配置备份、异常回滚及网站管理。

---

## ✨ 功能特点

- ✅ 中文彩色交互式管理菜单
- ✅ 按需安装系统依赖
- ✅ 自动安装及检测 Nginx
- ✅ 自动安装及启动 cron
- ✅ 自动安装 acme.sh
- ✅ Let's Encrypt ECC SSL 证书
- ✅ HTTP 自动跳转 HTTPS
- ✅ SSL 证书自动续签任务检查
- ✅ 域名 DNS 解析检测
- ✅ 网站端口占用检测
- ✅ HTTP Webroot 验证目录检测
- ✅ HTTPS 网站访问检测
- ✅ SSL 证书有效期检测
- ✅ SSL 证书与私钥匹配检测
- ✅ Nginx 配置语法检查
- ✅ 网站部署前自动备份
- ✅ 部署异常自动回滚
- ✅ 手动备份网站配置
- ✅ 防止多个脚本实例同时运行
- ✅ 安全移除本站点
- ✅ 支持快捷命令管理

---

## 🖥️ 系统要求

| 项目 | 要求 |
|------|------|
| 操作系统 | Debian / Ubuntu |
| 用户权限 | root |
| 服务管理 | systemd |
| 脚本环境 | Bash |
| 软件包管理 | APT |
| 网络环境 | 可正常访问 GitHub 和证书服务 |
| 网站端口 | TCP 80、443 |
| 域名 | 已解析到服务器的有效域名 |

> 建议使用干净的 Debian 或 Ubuntu 系统部署。
>
> 如果服务器已经运行其他网站，请提前备份相关配置。

---

## 🚀 一键安装并运行

使用 root 用户执行以下命令：

```bash
curl -fsSL --retry 3 https://raw.githubusercontent.com/zaojiapaiwuhao/skybox/main/skybox.sh \
  -o /root/skybox.sh.new && \
  bash -n /root/skybox.sh.new && \
  chmod 700 /root/skybox.sh.new && \
  mv -f /root/skybox.sh.new /root/skybox.sh && \
  ln -sfn /root/skybox.sh /usr/local/bin/sk && \
  /root/skybox.sh
```

> 执行前请确认信任本仓库中的脚本内容。
>
> 如果服务器已有同名脚本或 sk 快捷命令，请先做好备份。

---

## 📦 分步安装

### 1. 安装基础下载工具

```bash
apt-get update
apt-get install -y curl ca-certificates
```

### 2. 下载脚本

```bash
curl -fsSL --retry 3 https://raw.githubusercontent.com/zaojiapaiwuhao/skybox/main/skybox.sh -o /root/skybox.sh
```

### 3. 检查脚本语法

```bash
bash -n /root/skybox.sh
```

### 4. 设置执行权限

```bash
chmod 700 /root/skybox.sh
```

### 5. 创建快捷命令

```bash
ln -sfn /root/skybox.sh /usr/local/bin/sk
```

### 6. 运行脚本

```bash
/root/skybox.sh
```

---

## ⚡ 快捷命令

完成安装后，直接在终端输入：

```bash
sk
```

即可打开交互式管理菜单。

也可以使用完整路径运行：

```bash
bash /root/skybox.sh
```

---

## 🔄 更新脚本

从 GitHub 下载最新代码，并在更新前备份原脚本。

```bash
curl -fsSL --retry 3 https://raw.githubusercontent.com/zaojiapaiwuhao/skybox/main/skybox.sh \
  -o /root/skybox.sh.new && \
  bash -n /root/skybox.sh.new && \
  cp -p /root/skybox.sh "/root/skybox.sh.bak.$(date +%Y%m%d-%H%M%S)" && \
  chmod 700 /root/skybox.sh.new && \
  mv -f /root/skybox.sh.new /root/skybox.sh && \
  ln -sfn /root/skybox.sh /usr/local/bin/sk && \
  /root/skybox.sh
```

更新脚本文件不会主动删除现有网站及 SSL 证书。

---

## 📋 管理菜单

```text
==================================================
         SkyVault Website Manager v2.0
==================================================

 当前域名：尚未部署
 Nginx：未安装
 cron：未运行或未安装

--------------------------------------------------

 1) 检查 / 修复网站依赖
 2) 安装 / 检查 acme.sh
 3) 部署 / 更新 SkyVault HTTPS 网站
 4) 查看网站及证书状态
 5) 检查 / 修复自动续签任务
 6) 手动检查证书续签
 7) 查看服务日志
 8) 手动备份网站配置
 9) 检查并重载 Nginx
 10) 安全移除本站点

 0) 退出

==================================================
```

---

## 📖 首次部署教程

### 第一步：准备域名

在 DNS 服务商中添加域名解析记录。

例如：

| 类型 | 主机记录 | 记录值 |
|------|----------|--------|
| A | drive | 服务器公网 IPv4 |

示例域名：

```text
drive.example.com
```

如果设置了 AAAA 记录，请确保服务器的
