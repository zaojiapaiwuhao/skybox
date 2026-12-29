#!/usr/bin/env bash

# ==========================================================
# SkyVault Website Manager v2.0
# Debian / Ubuntu
#
# 功能：
# 1. 按需安装网站依赖
# 2. 自动安装并启动 cron
# 3. Nginx 网站部署
# 4. Let's Encrypt ECC 证书
# 5. acme.sh 自动续签检查
# 6. 配置备份及失败回滚
# 7. 证书有效期检查
# 8. 安全卸载本站点
# 9. 保留其他 Nginx 网站
# 10. 防止重复运行
# ==========================================================

set -uo pipefail
umask 077

VERSION="2.0"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;36m'
PURPLE='\033[0;35m'
NC='\033[0m'

APP_DIR="/etc/skyvault-web"
STATE_FILE="$APP_DIR/state.json"

WEB_ROOT="/var/www/skyvault-drive"

NGINX_SITE="/etc/nginx/sites-available/skyvault"
NGINX_LINK="/etc/nginx/sites-enabled/skyvault"

SSL_ROOT="/etc/nginx/ssl/skyvault-web"

BACKUP_DIR="/var/backups/skyvault-web"

ACME_HOME="/root/.acme.sh"
ACME_BIN="$ACME_HOME/acme.sh"

LOCK_FILE="/run/lock/skyvault-web.lock"

WORK_DIR=""
TX_DIR=""
TX_ACTIVE=0

# ==========================================================
# 输出函数
# ==========================================================

info() {
    printf '%b[信息]%b %s\n' "$BLUE" "$NC" "$*"
}

success() {
    printf '%b[成功]%b %s\n' "$GREEN" "$NC" "$*"
}

warn() {
    printf '%b[警告]%b %s\n' "$YELLOW" "$NC" "$*"
}

error() {
    printf '%b[错误]%b %s\n' "$RED" "$NC" "$*" >&2
}

pause() {
    local unused
    read -r -p "按回车键返回主菜单..." unused || exit 0
}

confirm() {
    local answer

    read -r -p "\$1 [y/N]: " answer || return 1

    [[ "$answer" == "y" || "$answer" == "Y" ]]
}

# ==========================================================
# 系统检查
# ==========================================================

check_system() {
    if [[ "$EUID" -ne 0 ]]; then
        error "请使用 root 用户运行。"
        exit 1
    fi

    if ! command -v apt-get >/dev/null 2>&1; then
        error "当前版本仅支持 Debian / Ubuntu 系列系统。"
        exit 1
    fi

    if ! command -v systemctl >/dev/null 2>&1; then
        error "当前系统缺少 systemd。"
        exit 1
    fi

    if [[ ! -d /run/systemd/system ]]; then
        error "当前环境未运行 systemd。"
        exit 1
    fi
}

# ==========================================================
# 依赖管理
# ==========================================================

install_packages() {
    local packages=("$@")

    info "正在更新软件包索引..."

    if ! apt-get update; then
        error "APT 软件源更新失败。"
        return 1
    fi

    info "安装依赖：${packages[*]}"

    if ! DEBIAN_FRONTEND=noninteractive \
        apt-get install -y "${packages[@]}"; then

        error "软件包安装失败。"
        return 1
    fi

    return 0
}

init_base() {
    local packages=()

    command -v jq >/dev/null 2>&1 ||
        packages+=(jq)

    command -v curl >/dev/null 2>&1 ||
        packages+=(curl)

    command -v openssl >/dev/null 2>&1 ||
        packages+=(openssl)

    command -v flock >/dev/null 2>&1 ||
        packages+=(util-linux)

    command -v ss >/dev/null 2>&1 ||
        packages+=(iproute2)

    if [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
        packages+=(ca-certificates)
    fi

    if (( ${#packages[@]} > 0 )); then
        install_packages "${packages[@]}" || return 1
    fi

    mkdir -p \
        "$APP_DIR" \
        "$BACKUP_DIR" \
        /run/lock || return 1

    chmod 700 "$APP_DIR" "$BACKUP_DIR" || return 1

    exec 200>"$LOCK_FILE"

    if ! flock -n 200; then
        error "已有另一个脚本实例正在运行。"
        return 1
    fi

    WORK_DIR=$(mktemp -d /tmp/skyvault-web.XXXXXXXX) ||
        return 1

    if [[ ! -e "$STATE_FILE" ]]; then
        printf '{}\n' > "$STATE_FILE" || return 1
    fi

    if [[ -L "$STATE_FILE" ]]; then
        error "状态文件不能为符号链接。"
        return 1
    fi

    if ! jq -e 'type == "object"' \
        "$STATE_FILE" >/dev/null 2>&1; then

        error "状态文件损坏，已停止操作，避免覆盖原数据。"
        return 1
    fi

    chmod 600 "$STATE_FILE" || return 1

    return 0
}

# ==========================================================
# 网站依赖初始化
# ==========================================================

init_website_env() {
    local packages=()

    command -v nginx >/dev/null 2>&1 ||
        packages+=(nginx)

    command -v crontab >/dev/null 2>&1 ||
        packages+=(cron)

    command -v dig >/dev/null 2>&1 ||
        packages+=(dnsutils)

    command -v socat >/dev/null 2>&1 ||
        packages+=(socat)

    command -v tar >/dev/null 2>&1 ||
        packages+=(tar)

    if (( ${#packages[@]} > 0 )); then
        install_packages "${packages[@]}" || return 1
    fi

    local cmd

    for cmd in nginx crontab dig socat tar; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            error "缺少必要命令：$cmd"
            return 1
        fi
    done

    info "正在检查 cron 服务..."

    if ! systemctl enable --now cron; then
        error "无法启用 cron 服务。"
        return 1
    fi

    if ! systemctl is-active --quiet cron; then
        error "cron 服务未正常运行。"
        return 1
    fi

    success "cron 服务运行正常。"

    mkdir -p \
        /etc/nginx/sites-available \
        /etc/nginx/sites-enabled \
        /etc/nginx/conf.d \
        /var/log/nginx || return 1

    if [[ ! -s /etc/nginx/nginx.conf ||
          ! -s /etc/nginx/mime.types ]]; then

        warn "检测到 Nginx 核心配置缺失。"
        info "尝试通过软件包恢复缺失文件..."

        if ! DEBIAN_FRONTEND=noninteractive \
            apt-get \
            -o Dpkg::Options::="--force-confmiss" \
            install --reinstall -y nginx-common; then

            error "Nginx 核心配置恢复失败。"
            return 1
        fi
    fi

    if [[ ! -s /etc/nginx/nginx.conf ||
          ! -s /etc/nginx/mime.types ]]; then

        error "Nginx 核心配置仍然缺失。"
        return 1
    fi

    if ! nginx -t; then
        error "现有 Nginx 配置存在错误。"
        error "为避免影响其他网站，已停止自动部署。"
        return 1
    fi

    if ! systemctl enable nginx; then
        error "Nginx 开机启动设置失败。"
        return 1
    fi

    success "网站依赖环境初始化完成。"

    return 0
}

# ==========================================================
# 域名校验
# ==========================================================

valid_domain() {
    local domain="\$1"
    local label
    local labels=()

    (( ${#domain} <= 253 )) || return 1

    [[ "$domain" == *.* ]] || return 1

    [[ "$domain" =~ ^[a-z0-9.-]+$ ]] ||
        return 1

    [[ "$domain" != .* ]] || return 1
    [[ "$domain" != *. ]] || return 1
    [[ "$domain" != *..* ]] || return 1

    IFS='.' read -r -a labels <<< "$domain"

    for label in "${labels[@]}"; do
        (( ${#label} >= 1 &&
           ${#label} <= 63 )) || return 1

        [[ "$label" != -* ]] || return 1
        [[ "$label" != *- ]] || return 1
    done

    [[ "${domain##*.}" =~ [a-z] ]] || return 1

    return 0
}

valid_email() {
    local email="\$1"

    [[ "$email" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,63}$ ]]
}

# ==========================================================
# 状态文件
# ==========================================================

get_domain() {
    jq -r '.domain // empty' "$STATE_FILE"
}

save_state() {
    local domain="\$1"
    local tmp

    tmp=$(mktemp "$APP_DIR/.state.XXXXXXXX") ||
        return 1

    if ! jq -n \
        --arg domain "$domain" \
        --arg date "$(date -Is)" \
        '{
            domain: $domain,
            updated_at: $date,
            managed: true
        }' > "$tmp"; then

        rm -f "$tmp"
        return 1
    fi

    chmod 600 "$tmp" || {
        rm -f "$tmp"
        return 1
    }

    mv -f "$tmp" "$STATE_FILE"
}

# ==========================================================
# 网络检查
# ==========================================================

get_public_ip() {
    curl -4fsS \
        --connect-timeout 5 \
        --max-time 10 \
        https://api.ipify.org 2>/dev/null ||
    curl -4fsS \
        --connect-timeout 5 \
        --max-time 10 \
        https://icanhazip.com 2>/dev/null
}

resolve_domain_ipv4() {
    local domain="\$1"

    dig +time=3 +tries=2 +short A "$domain" \
        2>/dev/null |
        grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' |
        sort -u
}

check_dns() {
    local domain="\$1"
    local ip
    local records
    local ipv6

    ip=$(get_public_ip) || ip=""

    records=$(resolve_domain_ipv4 "$domain") ||
        records=""

    ipv6=$(dig +short AAAA "$domain" 2>/dev/null) ||
        ipv6=""

    echo
    info "本机 IPv4：${ip:-获取失败}"
    info "域名 A 记录：${records:-未查询到}"

    if [[ -n "$ipv6" ]]; then
        info "域名 AAAA 记录：$ipv6"
        warn "请确保 IPv6 同样能够访问当前网站。"
    fi

    if [[ -z "$ip" || -z "$records" ]]; then
        warn "无法完整确认域名解析。"

        confirm "是否继续部署？" || return 1

    elif ! grep -Fxq -- "$ip" <<< "$records"; then
        warn "域名 A 记录与公网 IPv4 不匹配。"
        warn "如果使用了 CDN，请确认 HTTP 验证路径可访问。"

        confirm "是否继续部署？" || return 1

    else
        success "域名 IPv4 解析校验通过。"
    fi

    return 0
}

# ==========================================================
# 端口检查
# ==========================================================

check_web_ports() {
    local port
    local listeners

    for port in 80 443; do

        listeners=$(ss -H -ltnp \
            "sport = :$port" 2>/dev/null) ||
            return 1

        if [[ -n "$listeners" ]]; then

            if grep -v '"nginx"' <<< "$listeners" |
                grep -q .; then

                error "端口 $port 已被其他服务占用。"

                printf '%s\n' "$listeners"

                warn "不会自动停止或终止其他服务。"

                return 1
            fi
        fi
    done

    return 0
}

# ==========================================================
# Nginx 配置处理
# ==========================================================

reload_nginx() {
    if ! nginx -t; then
        error "Nginx 配置检测失败。"
        return 1
    fi

    if systemctl is-active --quiet nginx; then

        if ! systemctl reload nginx; then
            error "Nginx 重载失败。"
            return 1
        fi

    else

        if ! systemctl start nginx; then
            error "Nginx 启动失败。"
            return 1
        fi
    fi

    sleep 1

    if ! systemctl is-active --quiet nginx; then
        error "Nginx 服务状态异常。"

        journalctl -u nginx \
            --no-pager -n 20 || true

        return 1
    fi

    return 0
}

# ==========================================================
# 备份及事务回滚
# ==========================================================

backup_file() {
    local source="\$1"
    local name="\$2"

    if [[ -e "$source" || -L "$source" ]]; then
        cp -a -- "$source" "$TX_DIR/$name" ||
            return 1
    fi
}

begin_transaction() {
    TX_DIR=$(mktemp -d \
        "$BACKUP_DIR/backup-$(date +%Y%m%d-%H%M%S)-XXXXXXXX") ||
        return 1

    chmod 700 "$TX_DIR" || return 1

    backup_file "$NGINX_SITE" site ||
        return 1

    backup_file "$NGINX_LINK" link ||
        return 1

    backup_file "$STATE_FILE" state ||
        return 1

    backup_file "$WEB_ROOT/index.html" index ||
        return 1

    backup_file "$SSL_ROOT" ssl ||
        return 1

    TX_ACTIVE=1

    success "配置备份完成：$TX_DIR"
}

restore_file() {
    local target="\$1"
    local name="\$2"

    rm -f -- "$target" || return 1

    if [[ -e "$TX_DIR/$name" ||
          -L "$TX_DIR/$name" ]]; then

        cp -a -- "$TX_DIR/$name" "$target" ||
            return 1
    fi
}

rollback_transaction() {
    (( TX_ACTIVE == 1 )) || return 0

    TX_ACTIVE=0

    warn "部署失败，正在恢复原有配置..."

    local failed=0

    restore_file "$NGINX_SITE" site ||
        failed=1

    restore_file "$NGINX_LINK" link ||
        failed=1

    restore_file "$STATE_FILE" state ||
        failed=1

    restore_file "$WEB_ROOT/index.html" index ||
        failed=1

    if [[ "$SSL_ROOT" == "/etc/nginx/ssl/skyvault-web" ]]; then

        rm -rf -- "$SSL_ROOT" || failed=1

        if [[ -d "$TX_DIR/ssl" ]]; then
            cp -a -- "$TX_DIR/ssl" "$SSL_ROOT" ||
                failed=1
        fi
    fi

    if ! reload_nginx; then
        failed=1
    fi

    if (( failed == 0 )); then
        success "原有配置已恢复。"
    else
        error "部分配置恢复失败。"
        error "请检查备份目录：$TX_DIR"
    fi

    return "$failed"
}

commit_transaction() {
    TX_ACTIVE=0
    success "本次部署已提交。"
}

cleanup() {
    if (( TX_ACTIVE == 1 )); then
        rollback_transaction || true
    fi

    if [[ -n "$WORK_DIR" &&
          "$WORK_DIR" == /tmp/skyvault-web.* &&
          -d "$WORK_DIR" ]]; then

        rm -rf -- "$WORK_DIR"
    fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ==========================================================
# acme.sh 环境
# ==========================================================

install_acme() {
    local email
    local installer="$WORK_DIR/acme-installer.sh"

    if [[ -x "$ACME_BIN" ]]; then

        if "$ACME_BIN" --version; then
            success "acme.sh 已安装。"
            return 0
        fi

        error "现有 acme.sh 无法正常运行。"
        return 1
    fi

    if ! command -v crontab >/dev/null 2>&1; then
        error "未安装 crontab。"
        return 1
    fi

    if ! systemctl is-active --quiet cron; then
        error "cron 服务未运行。"
        return 1
    fi

    echo
    read -r -p "请输入证书注册邮箱: " email ||
        return 1

    if ! valid_email "$email"; then
        error "邮箱格式不正确。"
        return 1
    fi

    info "正在下载 acme.sh 官方安装程序..."

    if ! curl -fsSL \
        --retry 3 \
        --connect-timeout 15 \
        --max-time 120 \
        https://get.acme.sh \
        -o "$installer"; then

        error "acme.sh 安装程序下载失败。"
        return 1
    fi

    if [[ ! -s "$installer" ]]; then
        error "下载的安装程序为空。"
        return 1
    fi

    if ! sh -n "$installer"; then
        error "安装程序语法检查失败。"
        return 1
    fi

    info "正在安装 acme.sh..."

    if ! HOME=/root sh "$installer" email="$email"; then
        error "acme.sh 安装失败。"
        return 1
    fi

    if [[ ! -x "$ACME_BIN" ]]; then
        error "没有找到 acme.sh 可执行文件。"
        return 1
    fi

    if ! "$ACME_BIN" --version; then
        error "acme.sh 安装验证失败。"
        return 1
    fi

    success "acme.sh 安装完成。"
}

# ==========================================================
# 自动续签检查
# ==========================================================

check_renewal() {
    if ! command -v crontab >/dev/null 2>&1; then
        error "crontab 不存在。"
        return 1
    fi

    if ! systemctl is-active --quiet cron; then
        error "cron 未运行。"
        return 1
    fi

    if crontab -l 2>/dev/null |
        grep -F 'acme.sh' |
        grep -Fq -- '--cron'; then

        success "已检测到 acme.sh 自动续签任务。"
        return 0
    fi

    warn "未检测到 acme.sh 自动续签任务。"

    return 1
}

ensure_renewal() {
    if check_renewal; then
        return 0
    fi

    if [[ ! -x "$ACME_BIN" ]]; then
        error "acme.sh 尚未安装。"
        return 1
    fi

    info "正在尝试安装自动续签任务..."

    if ! "$ACME_BIN" --install-cronjob; then
        error "自动续签任务安装失败。"
        return 1
    fi

    check_renewal
}

# ==========================================================
# 网站页面
# ==========================================================

create_website() {
    local tmp

    install -d -m 755 \
        "$WEB_ROOT" \
        "$WEB_ROOT/.well-known" \
        "$WEB_ROOT/.well-known/acme-challenge" ||
        return 1

    tmp=$(mktemp "$WEB_ROOT/.index.XXXXXXXX") ||
        return 1

    cat > "$tmp" <<'HTML'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8">
<meta name="viewport"
      content="width=device-width, initial-scale=1.0">

<title>SkyVault Drive</title>

<style>
* {
    box-sizing: border-box;
}

body {
    margin: 0;
    min-height: 100vh;
    display: flex;
    align-items: center;
    justify-content: center;
    padding: 24px;
    background:
        radial-gradient(
            circle at 20% 20%,
            #1e2850,
            transparent 45%
        ),
        #0f172a;
    color: #e2e8f0;
    font-family: system-ui, sans-serif;
}

.card {
    width: 580px;
    max-width: 100%;
    padding: 48px;
    background: rgba(15,23,42,.82);
    border: 1px solid rgba(148,163,184,.2);
    border-radius: 26px;
    box-shadow: 0 30px 80px rgba(0,0,0,.3);
    text-align: center;
}

.logo {
    margin: 0 auto 24px;
    width: 78px;
    height: 78px;
    display: grid;
    place-items: center;
    background: linear-gradient(
        135deg,
        #4f46e5,
        #7c3aed
    );
    border-radius: 24px;
    font-size: 38px;
}

h1 {
    margin: 0;
    font-size: 34px;
}

p {
    color: #94a3b8;
    line-height: 1.8;
}

.status {
    display: inline-flex;
    align-items: center;
    gap: 8px;
    margin-top: 20px;
    padding: 10px 18px;
    border-radius: 30px;
    color: #a7f3d0;
    background: rgba(16,185,129,.12);
}

.dot {
    width: 9px;
    height: 9px;
    border-radius: 50%;
    background: #34d399;
}

footer {
    margin-top: 36px;
    color: #64748b;
    font-size: 12px;
}

@media (max-width: 480px) {
    .card {
        padding: 30px 22px;
    }

    h1 {
        font-size: 28px;
    }
}
</style>
</head>

<body>

<main class="card">

    <div class="logo">☁</div>

    <h1>SkyVault Drive</h1>

    <p>
        Welcome to SkyVault Drive.
        <br>
        This website is under development.
    </p>

    <div class="status">
        <span class="dot"></span>
        Website Online
    </div>

    <footer>
        SkyVault Drive
    </footer>

</main>

</body>
</html>
HTML

    if [[ ! -s "$tmp" ]]; then
        rm -f "$tmp"
        return 1
    fi

    chmod 644 "$tmp" || return 1

    mv -f "$tmp" "$WEB_ROOT/index.html"
}

# ==========================================================
# HTTP 配置
# ==========================================================

write_http_config() {
    local domain="\$1"
    local tmp

    tmp=$(mktemp \
        /etc/nginx/sites-available/.skyvault.XXXXXXXX) ||
        return 1

    cat > "$tmp" <<EOF
server {
    listen 80;

    server_name $domain;

    root $WEB_ROOT;

    index index.html;

    location ^~ /.well-known/acme-challenge/ {
        default_type text/plain;
        try_files \$uri =404;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF

    chmod 644 "$tmp" || return 1

    mv -f "$tmp" "$NGINX_SITE" ||
        return 1

    ln -sfn "$NGINX_SITE" "$NGINX_LINK" ||
        return 1

    reload_nginx
}

# ==========================================================
# 本机 HTTP 验证路径测试
# ==========================================================

check_webroot() {
    local domain="\$1"
    local token
    local test_file
    local result

    token=$(openssl rand -hex 16) ||
        return 1

    test_file="$WEB_ROOT/.well-known/acme-challenge/$token"

    printf '%s' "$token" > "$test_file" ||
        return 1

    chmod 644 "$test_file" || {
        rm -f "$test_file"
        return 1
    }

    result=$(curl -fsS \
        --noproxy '*' \
        --max-time 10 \
        --resolve "$domain:80:127.0.0.1" \
        "http://$domain/.well-known/acme-challenge/$token") ||
        result=""

    rm -f "$test_file"

    if [[ "$result" != "$token" ]]; then
        error "本机 HTTP 验证目录测试失败。"
        return 1
    fi

    success "本机 Webroot 验证目录正常。"
    warn "此检查不代表公网防火墙已放行 80 端口。"
}

# ==========================================================
# 证书检查
# ==========================================================

verify_certificate() {
    local domain="\$1"
    local cert="\$2"
    local key="\$3"

    local cert_pub
    local key_pub

    if [[ ! -s "$cert" || ! -s "$key" ]]; then
        error "证书或私钥文件不存在。"
        return 1
    fi

    if ! openssl x509 \
        -in "$cert" \
        -noout \
        -checkend 0 >/dev/null 2>&1; then

        error "证书已过期或格式错误。"
        return 1
    fi

    if ! openssl x509 \
        -in "$cert" \
        -noout \
        -checkhost "$domain" >/dev/null 2>&1; then

        error "证书不匹配当前域名。"
        return 1
    fi

    cert_pub=$(openssl x509 \
        -in "$cert" \
        -pubkey -noout 2>/dev/null) ||
        return 1

    key_pub=$(openssl pkey \
        -in "$key" \
        -pubout 2>/dev/null) ||
        return 1

    if [[ -z "$cert_pub" ||
          "$cert_pub" != "$key_pub" ]]; then

        error "证书与私钥不匹配。"
        return 1
    fi

    success "证书有效期、域名及私钥匹配检查通过。"
}

# ==========================================================
# 签发和安装证书
# ==========================================================

issue_certificate() {
    local domain="\$1"

    local ssl_dir="$SSL_ROOT/$domain"

    local cert="$ssl_dir/fullchain.cer"
    local key="$ssl_dir/privkey.key"

    local result=0

    info "正在申请 Let's Encrypt ECC 证书..."

    "$ACME_BIN" \
        --issue \
        --server letsencrypt \
        -d "$domain" \
        -w "$WEB_ROOT" \
        --keylength ec-256 ||
        result=$?

    case "$result" in
        0)
            success "证书签发命令执行成功。"
            ;;

        2)
            warn "证书可能尚未到续签时间。"
            info "将继续检查已有证书。"
            ;;

        *)
            error "证书签发失败，退出码：$result"
            return 1
            ;;
    esac

    install -d -m 700 "$ssl_dir" ||
        return 1

    info "正在安装证书..."

    if ! "$ACME_BIN" \
        --install-cert \
        -d "$domain" \
        --ecc \
        --key-file "$key" \
        --fullchain-file "$cert" \
        --reloadcmd "nginx -t && systemctl reload nginx"; then

        error "证书安装失败。"
        return 1
    fi

    chmod 600 "$key" || return 1
    chmod 644 "$cert" || return 1

    if ! verify_certificate "$domain" "$cert" "$key"; then
        return 1
    fi

    success "证书安装完成。"
}

# ==========================================================
# 标准 HTTPS 网站配置
# ==========================================================

write_https_config() {
    local domain="\$1"
    local ssl_dir="$SSL_ROOT/$domain"
    local tmp

    tmp=$(mktemp \
        /etc/nginx/sites-available/.skyvault.XXXXXXXX) ||
        return 1

    cat > "$tmp" <<EOF
server {
    listen 80;

    server_name $domain;

    root $WEB_ROOT;

    location ^~ /.well-known/acme-challenge/ {
        default_type text/plain;
        try_files \$uri =404;
    }

    location / {
        return 301 https://$domain\$request_uri;
    }
}

server {
    listen 443 ssl;

    server_name $domain;

    root $WEB_ROOT;

    index index.html;

    ssl_certificate $ssl_dir/fullchain.cer;
    ssl_certificate_key $ssl_dir/privkey.key;

    ssl_protocols TLSv1.2 TLSv1.3;

    ssl_session_cache shared:SkyVaultSSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    server_tokens off;

    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options SAMEORIGIN always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;

    location / {
        try_files \$uri \$uri/ =404;
    }

    location ~ /\. {
        deny all;
    }
}
EOF

    chmod 644 "$tmp" || return 1

    mv -f "$tmp" "$NGINX_SITE" ||
        return 1

    reload_nginx
}

# ==========================================================
# HTTPS 本机检查
# ==========================================================

check_https() {
    local domain="\$1"

    if ! curl -fsS \
        --noproxy '*' \
        --max-time 15 \
        --resolve "$domain:443:127.0.0.1" \
        "https://$domain/" \
        -o /dev/null; then

        error "HTTPS 网站本机访问检查失败。"
        return 1
    fi

    success "HTTPS 网站本机访问正常。"
}

# ==========================================================
# 网站部署
# ==========================================================

deploy_inner() {
    local domain="\$1"

    create_website || return 1

    info "正在配置 HTTP 网站..."

    write_http_config "$domain" ||
        return 1

    check_webroot "$domain" ||
        return 1

    issue_certificate "$domain" ||
        return 1

    info "正在配置 HTTPS 网站..."

    write_https_config "$domain" ||
        return 1

    check_https "$domain" ||
        return 1

    save_state "$domain" ||
        return 1

    return 0
}

deploy_website() {
    local domain
    local old_domain

    clear

    echo -e "${BLUE}===== 部署 / 更新网站 =====${NC}"

    old_domain=$(get_domain) || return 1

    if [[ -n "$old_domain" ]]; then
        info "当前域名：$old_domain"
    fi

    read -r -p "请输入网站域名: " domain ||
        return 1

    if [[ -z "$domain" ]]; then
        domain="$old_domain"
    fi

    domain="${domain,,}"

    if ! valid_domain "$domain"; then
        error "域名格式错误。"
        return 1
    fi

    if [[ -n "$old_domain" &&
          "$old_domain" != "$domain" ]]; then

        error "检测到已有其他域名。"
        warn "为避免误覆盖，请先通过菜单移除原站点。"

        return 1
    fi

    if [[ -z "$old_domain" ]]; then

        if [[ -e "$NGINX_SITE" ||
              -L "$NGINX_SITE" ||
              -e "$NGINX_LINK" ||
              -L "$NGINX_LINK" ||
              -e "$WEB_ROOT" ||
              -e "$SSL_ROOT" ]]; then

            error "检测到已有同名站点或目录。"
            warn "无法确认文件归属，已停止自动覆盖。"
            warn "请先备份并检查现有网站。"

            return 1
        fi
    fi

    check_web_ports || return 1

    init_website_env || return 1

    check_dns "$domain" || return 1

    install_acme || return 1

    ensure_renewal || return 1

    begin_transaction || {
        error "备份失败，停止部署。"
        return 1
    }

    if ! deploy_inner "$domain"; then
        rollback_transaction || true
        return 1
    fi

    commit_transaction

    echo
    echo -e "${GREEN}========================================${NC}"
    echo -e "${GREEN}           网站部署完成${NC}"
    echo -e "${GREEN}========================================${NC}"

    echo "网站域名：$domain"
    echo "访问地址：https://$domain"
    echo "网站目录：$WEB_ROOT"
    echo "证书目录：$SSL_ROOT/$domain"
    echo "配置文件：$NGINX_SITE"
    echo "备份目录：$TX_DIR"

    echo

    check_renewal || true
}

# ==========================================================
# 网站运行状态
# ==========================================================

show_status() {
    local domain
    local cert

    clear

    domain=$(get_domain) || domain=""

    echo -e "${BLUE}========================================"
    echo -e "           SkyVault 网站状态"
    echo -e "========================================${NC}"

    echo "脚本版本：$VERSION"
    echo "当前域名：${domain:-尚未部署}"

    echo

    if command -v nginx >/dev/null 2>&1; then

        nginx -v 2>&1

        if systemctl is-active --quiet nginx; then
            success "Nginx：运行中"
        else
            warn "Nginx：未运行"
        fi

    else
        warn "Nginx：未安装"
    fi

    if command -v crontab >/dev/null 2>&1; then

        if systemctl is-active --quiet cron; then
            success "cron：运行中"
        else
            warn "cron：未运行"
        fi

    else
        warn "cron：未安装"
    fi

    if [[ -x "$ACME_BIN" ]]; then
        success "acme.sh：已安装"
        "$ACME_BIN" --version || true
    else
        warn "acme.sh：未安装"
    fi

    echo

    if [[ -n "$domain" ]] &&
        valid_domain "$domain"; then

        cert="$SSL_ROOT/$domain/fullchain.cer"

        if [[ -s "$cert" ]]; then

            echo -e "${PURPLE}证书信息：${NC}"

            openssl x509 \
                -in "$cert" \
                -noout \
                -subject \
                -issuer \
                -dates || true

            echo

            if openssl x509 \
                -in "$cert" \
                -noout \
                -checkend 2592000 \
                >/dev/null 2>&1; then

                success "证书有效期超过 30 天。"

            elif openssl x509 \
                -in "$cert" \
                -noout \
                -checkend 0 \
                >/dev/null 2>&1; then

                warn "证书将在 30 天内过期。"

            else
                error "证书已失效或无法读取。"
            fi

        else
            warn "尚未找到证书。"
        fi
    fi

    echo

    check_renewal || true
}

# ==========================================================
# 手动检查续签
# ==========================================================

renew_certificate() {
    local domain
    local result=0

    domain=$(get_domain) || return 1

    if ! valid_domain "$domain"; then
        error "尚未部署有效网站。"
        return 1
    fi

    if [[ ! -x "$ACME_BIN" ]]; then
        error "acme.sh 未安装。"
        return 1
    fi

    if ! systemctl is-active --quiet nginx; then
        error "Nginx 服务未运行。"
        return 1
    fi

    check_webroot "$domain" || return 1

    info "正在检查证书续签..."

    "$ACME_BIN" \
        --renew \
        -d "$domain" \
        --ecc ||
        result=$?

    case "$result" in
        0)
            success "续签命令执行成功。"
            ;;

        2)
            info "证书尚未到续签时间。"
            ;;

        *)
            error "证书续签失败，退出码：$result"
            return 1
            ;;
    esac

    verify_certificate \
        "$domain" \
        "$SSL_ROOT/$domain/fullchain.cer" \
        "$SSL_ROOT/$domain/privkey.key" ||
        return 1

    reload_nginx || return 1

    success "证书检查完成。"
}

# ==========================================================
# 查看日志
# ==========================================================

show_logs() {
    clear

    echo "1) 查看 Nginx 服务日志"
    echo "2) 查看 Nginx 错误日志"
    echo "3) 查看 cron 服务日志"
    echo "4) 查看 acme.sh 证书列表"
    echo "0) 返回"

    local choice

    read -r -p "请选择: " choice ||
        return 1

    case "$choice" in

        1)
            journalctl \
                -u nginx \
                --no-pager \
                -n 80
            ;;

        2)
            if [[ -f /var/log/nginx/error.log ]]; then
                tail -n 80 /var/log/nginx/error.log
            else
                warn "日志文件不存在。"
            fi
            ;;

        3)
            journalctl \
                -u cron \
                --no-pager \
                -n 80
            ;;

        4)
            if [[ -x "$ACME_BIN" ]]; then
                "$ACME_BIN" --list
            else
                warn "acme.sh 尚未安装。"
            fi
            ;;

        0)
            return 0
            ;;

        *)
            error "无效选项。"
            ;;
    esac
}

# ==========================================================
# 手动备份
# ==========================================================

manual_backup() {
    if ! begin_transaction; then
        error "备份失败。"
        return 1
    fi

    TX_ACTIVE=0

    success "当前配置备份完成。"
    info "备份路径：$TX_DIR"

    warn "备份中可能包含证书私钥，请勿公开分享。"
}

# ==========================================================
# 安全移除本站点
# ==========================================================

remove_website() {
    local domain
    local answer

    clear

    domain=$(get_domain) || return 1

    if ! valid_domain "$domain"; then
        error "未找到本脚本管理的有效站点。"
        return 1
    fi

    if ! jq -e '.managed == true' \
        "$STATE_FILE" >/dev/null 2>&1; then

        error "无法确认站点归属。"
        return 1
    fi

    if [[ -L "$WEB_ROOT" ||
          -L "$SSL_ROOT" ||
          -L "$NGINX_SITE" ]]; then

        error "检测到异常符号链接，已停止删除。"
        return 1
    fi

    if [[ -L "$NGINX_LINK" ]] &&
        [[ "$(readlink "$NGINX_LINK")" != "$NGINX_SITE" ]]; then

        error "Nginx 站点链接指向其他配置。"
        return 1
    fi

    echo -e "${RED}========================================"
    echo -e "           安全移除网站"
    echo -e "========================================${NC}"

    echo "当前域名：$domain"
    echo
    echo "将移除："
    echo " - 本站 Nginx 配置"
    echo " - 本站 Nginx 启用链接"
    echo " - 本站默认首页"
    echo " - 本站部署的证书副本"
    echo
    echo "不会移除："
    echo " - 其他 Nginx 站点"
    echo " - Nginx 软件包"
    echo " - cron 服务"
    echo " - acme.sh 工具和其他证书"
    echo " - sing-box 或其他服务"
    echo " - 历史备份"
    echo

    read -r -p "请输入当前域名确认删除: " answer ||
        return 1

    if [[ "$answer" != "$domain" ]]; then
        warn "确认内容不匹配，已取消。"
        return 1
    fi

    begin_transaction || return 1

    if ! rm -f -- "$NGINX_LINK" "$NGINX_SITE"; then
        rollback_transaction || true
        return 1
    fi

    if ! reload_nginx; then
        rollback_transaction || true
        return 1
    fi

    if [[ -x "$ACME_BIN" ]]; then

        if ! "$ACME_BIN" \
            --remove \
            -d "$domain" \
            --ecc; then

            warn "未能移除本站证书续签记录。"
            warn "请稍后手动检查 acme.sh。"
        fi
    fi

    if ! rm -f -- "$WEB_ROOT/index.html"; then
        error "首页文件删除失败。"
        rollback_transaction || true
        return 1
    fi

    if [[ "$SSL_ROOT" == "/etc/nginx/ssl/skyvault-web" ]]; then
        if ! rm -rf -- "$SSL_ROOT/$domain"; then
            error "证书副本删除失败。"
            rollback_transaction || true
            return 1
        fi
    fi

    rmdir "$WEB_ROOT/.well-known/acme-challenge" \
        2>/dev/null || true

    rmdir "$WEB_ROOT/.well-known" \
        2>/dev/null || true

    rmdir "$WEB_ROOT" \
        2>/dev/null || true

    rmdir "$SSL_ROOT" \
        2>/dev/null || true

    local tmp

    tmp=$(mktemp "$APP_DIR/.state.XXXXXXXX") || {
        rollback_transaction || true
        return 1
    }

    if ! printf '{}\n' > "$tmp" ||
        ! mv -f "$tmp" "$STATE_FILE"; then

        rm -f "$tmp"
        rollback_transaction || true
        return 1
    fi

    commit_transaction

    success "本站点已移除。"
    info "其他网站和系统服务均已保留。"
    info "历史备份：$TX_DIR"
}

# ==========================================================
# 主菜单
# ==========================================================

main_menu() {
    local choice
    local domain

    while true; do

        clear

        domain=$(get_domain) || domain=""

        echo -e "${BLUE}=================================================="
        echo -e "         SkyVault Website Manager v$VERSION"
        echo -e "==================================================${NC}"

        echo

        echo -e " 当前域名：${GREEN}${domain:-尚未部署}${NC}"

        if command -v nginx >/dev/null 2>&1; then

            if systemctl is-active --quiet nginx; then

                echo -e " Nginx：${GREEN}运行中${NC}"

            else

                echo -e " Nginx：${RED}未运行${NC}"
            fi

        else
            echo -e " Nginx：${YELLOW}未安装${NC}"
        fi

        if systemctl is-active --quiet cron; then

            echo -e " cron：${GREEN}运行中${NC}"

        else

            echo -e " cron：${YELLOW}未运行或未安装${NC}"
        fi

        echo
        echo -e "${BLUE}--------------------------------------------------${NC}"

        echo -e " ${GREEN}1)${NC} 检查 / 修复网站依赖"
        echo -e " ${GREEN}2)${NC} 安装 / 检查 acme.sh"
        echo -e " ${GREEN}3)${NC} 部署 / 更新 SkyVault HTTPS 网站"
        echo -e " ${YELLOW}4)${NC} 查看网站及证书状态"
        echo -e " ${YELLOW}5)${NC} 检查 / 修复自动续签任务"
        echo -e " ${YELLOW}6)${NC} 手动检查证书续签"
        echo -e " ${PURPLE}7)${NC} 查看服务日志"
        echo -e " ${PURPLE}8)${NC} 手动备份网站配置"
        echo -e " ${BLUE}9)${NC} 检查并重载 Nginx"
        echo -e " ${RED}10)${NC} 安全移除本站点"
        echo -e " 0) 退出"

        echo -e "${BLUE}==================================================${NC}"

        if ! read -r -p "请选择操作 [0-10]: " choice; then
            echo
            exit 0
        fi

        case "$choice" in

            1)
                init_website_env || error "依赖检查失败。"
                ;;

            2)
                if init_website_env; then
                    install_acme && ensure_renewal
                fi
                ;;

            3)
                deploy_website || error "部署未完成。"
                ;;

            4)
                show_status
                ;;

            5)
                if init_website_env; then
                    ensure_renewal
                fi
                ;;

            6)
                renew_certificate
                ;;

            7)
                show_logs
                ;;

            8)
                manual_backup
                ;;

            9)
                if command -v nginx >/dev/null 2>&1; then

                    if reload_nginx; then
                        success "Nginx 配置正常，重载完成。"
                    fi

                else
                    error "Nginx 尚未安装。"
                fi
                ;;

            10)
                remove_website
                ;;

            0)
                clear
                exit 0
                ;;

            *)
                error "无效选项。"
                sleep 1
                continue
                ;;
        esac

        echo
        pause
    done
}

# ==========================================================
# 启动
# ==========================================================

check_system

if ! init_base; then
    error "基础环境初始化失败。"
    exit 1
fi

main_menu
