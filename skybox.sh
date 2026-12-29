#!/usr/bin/env bash
# SKYBOX-NGINX-V2
# SkyBox v2.0
# Debian / Ubuntu + systemd

set -Eeuo pipefail
umask 077

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

if [[ $EUID -ne 0 ]]; then
    echo "请使用 sudo bash skybox.sh 运行"
    exit 1
fi

if ! command -v apt-get >/dev/null ||
   ! command -v systemctl >/dev/null ||
   [[ ! -d /run/systemd/system ]]; then
    echo "仅支持使用 systemd 的 Debian / Ubuntu"
    exit 1
fi

if ! command -v python3 >/dev/null; then
    (
        umask 022
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y python3
    )
fi

SELF="$(readlink -f "\$0")"

exec python3 -I -X utf8 -u /dev/fd/3 "$SELF" 3<<'SKYBOX_PYTHON'

import os
import sys
import re
import json
import time
import uuid
import copy
import base64
import shutil
import socket
import secrets
import tempfile
import subprocess
import ipaddress
import datetime
import fcntl
import pwd
import grp

from pathlib import Path
from urllib.parse import quote, urlencode

# ==========================================================
# 基础设置
# ==========================================================

VERSION = "2.0"

BASE = Path("/etc/skybox")
DATA = BASE / "nodes.json"

SB_DIR = Path("/etc/sing-box")
CONFIG = SB_DIR / "config.json"

SITE = Path("/var/www/skyvault-drive")
ACME = Path("/var/www/skybox-acme")

NGINX_CONF = Path("/etc/nginx/conf.d/skyvault-drive.conf")

CADDY_CONF = Path("/etc/caddy/Caddyfile")

HOOK = Path(
    "/etc/letsencrypt/renewal-hooks/deploy/skybox-reload.sh"
)

LE = Path("/etc/letsencrypt/live")

REPO_URL = "https://github.com/zaojiapaiwuhao/skyvault-drive.git"

SB_MARK = BASE / "installed-sing-box"
NGINX_MARK = BASE / "installed-nginx"
CERTBOT_MARK = BASE / "installed-certbot"

SITE_MARK = BASE / "managed-website"
PENDING = BASE / "pending-website"

SELF = Path(sys.argv[1])

METHODS = [
    "2022-blake3-aes-128-gcm",
    "2022-blake3-aes-256-gcm",
    "aes-128-gcm",
    "aes-256-gcm",
    "chacha20-ietf-poly1305",
]

os.umask(0o022)

BASE.mkdir(mode=0o700, parents=True, exist_ok=True)

if BASE.is_symlink():
    sys.exit("拒绝使用符号链接形式的配置目录")

lock_file = open("/run/skybox-manager.lock", "a")

try:
    fcntl.flock(
        lock_file.fileno(),
        fcntl.LOCK_EX | fcntl.LOCK_NB
    )
except BlockingIOError:
    sys.exit("已有另一个 SkyBox 管理程序正在运行")


class SkyError(Exception):
    pass


def fail(message):
    raise SkyError(message)


def title(message):
    print()
    print("=" * 48)
    print(message)
    print("=" * 48)


def ask(message):
    return input(message + " [y/N]: ").strip().lower() == "y"


def run(*args, capture=False, check=True, timeout=None,
        stdin_text=None, quiet=False):

    command = [str(x) for x in args]

    options = {
        "text": True,
        "check": check,
        "timeout": timeout,
        "input": stdin_text,
    }

    if capture:
        options["stdout"] = subprocess.PIPE
        options["stderr"] = subprocess.PIPE
    elif quiet:
        options["stdout"] = subprocess.DEVNULL
        options["stderr"] = subprocess.DEVNULL

    try:
        return subprocess.run(command, **options)
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or "").strip()
        if detail:
            print(detail)
        fail(
            f"命令执行失败：{command[0]} "
            f"（退出码 {exc.returncode}）"
        )
    except subprocess.TimeoutExpired:
        fail(f"命令超时：{command[0]}")
    except FileNotFoundError:
        fail(f"未安装命令：{command[0]}")


def output(*args):
    return run(*args, capture=True).stdout.strip()


def active(service):
    return run(
        "systemctl", "is-active", "--quiet", service,
        check=False, quiet=True
    ).returncode == 0


def enabled(service):
    return run(
        "systemctl", "is-enabled", "--quiet", service,
        check=False, quiet=True
    ).returncode == 0


def install_packages(*packages):
    env = os.environ.copy()
    env["DEBIAN_FRONTEND"] = "noninteractive"

    subprocess.run(
        ["apt-get", "update"],
        env=env,
        check=True
    )

    subprocess.run(
        ["apt-get", "install", "-y", *packages],
        env=env,
        check=True
    )


def ensure_tools():
    tools = {
        "curl": "curl",
        "git": "git",
        "openssl": "openssl",
        "ss": "iproute2",
        "qrencode": "qrencode",
    }

    missing = [
        package for cmd, package in tools.items()
        if not shutil.which(cmd)
    ]

    if missing:
        install_packages(*missing, "ca-certificates")


def atomic_write(path, content, mode=0o600, gid=None):
    path = Path(path)

    if path.is_symlink():
        fail(f"拒绝覆盖符号链接：{path}")

    path.parent.mkdir(parents=True, exist_ok=True)

    fd, tmp = tempfile.mkstemp(
        dir=str(path.parent),
        prefix=".skybox-"
    )

    try:
        with os.fdopen(fd, "w", encoding="utf-8") as file:
            os.fchmod(file.fileno(), mode)

            if gid is not None:
                os.fchown(file.fileno(), 0, gid)

            file.write(content)
            file.flush()
            os.fsync(file.fileno())

        os.replace(tmp, path)

    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def remove_file(path):
    path = Path(path)

    if path.exists() or path.is_symlink():
        path.unlink()


def backup_file(path):
    path = Path(path)

    if path.is_symlink():
        fail(f"拒绝备份符号链接：{path}")

    if not path.exists():
        return None

    stat = path.stat()

    return (
        path.read_text(),
        stat.st_mode & 0o777,
        stat.st_gid
    )


def restore_file(path, backup):
    if backup is None:
        remove_file(path)
    else:
        atomic_write(
            path,
            backup[0],
            backup[1],
            backup[2]
        )


def save_data(data):
    atomic_write(
        DATA,
        json.dumps(
            data,
            indent=2,
            ensure_ascii=False
        ) + "\n"
    )


def load_data():
    if not DATA.exists():
        save_data({
            "ss": [],
            "reality": [],
            "website": None
        })

    if DATA.is_symlink():
        fail("拒绝读取符号链接形式的节点数据库")

    try:
        data = json.loads(DATA.read_text())
    except Exception:
        fail("nodes.json 损坏，请检查或恢复备份")

    if not isinstance(data, dict):
        fail("数据库格式错误")

    if not isinstance(data.get("ss"), list):
        fail("SS 数据格式错误")

    if not isinstance(data.get("reality"), list):
        fail("REALITY 数据格式错误")

    data.setdefault("website", None)

    os.chmod(DATA, 0o600)

    return data


def domain_of(data):
    return (data.get("website") or {}).get("domain", "")


def valid_domain(domain):
    pattern = (
        r"(?=.{1,253}$)"
        r"(?:[a-zA-Z0-9]"
        r"(?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+"
        r"[a-zA-Z]{2,63}"
    )

    return bool(re.fullmatch(pattern, domain))


def public_ip():
    result = output(
        "curl", "-4fsS",
        "--max-time", "10",
        "https://api.ipify.org"
    )

    try:
        return str(ipaddress.IPv4Address(result))
    except ValueError:
        fail("无法获得有效公网 IPv4")


def check_dns(domain):
    ip = public_ip()

    addresses = {
        result[4][0]
        for result in socket.getaddrinfo(
            domain, None, socket.AF_INET
        )
    }

    print("服务器公网 IPv4：", ip)
    print("域名 IPv4 解析：", ", ".join(sorted(addresses)))

    if addresses != {ip}:
        fail(
            "域名解析不匹配。请检查 A 记录，"
            "并关闭 Cloudflare 代理后重试"
        )

    try:
        ipv6 = {
            result[4][0]
            for result in socket.getaddrinfo(
                domain, None, socket.AF_INET6
            )
        }
    except socket.gaierror:
        ipv6 = set()

    if ipv6:
        fail(
            "检测到 AAAA 记录。当前脚本使用 IPv4，"
            "请先移除该域名的 AAAA 记录"
        )


def port_used(port):
    for option in ["-ltn", "-lun"]:
        result = output(
            "ss", "-H", option,
            f"sport = :{port}"
        )

        if result:
            return True

    return False


def choose_port(kind, data):
    default = 8388 if kind == "ss" else 443

    occupied = {
        int(n["port"])
        for n in data["ss"] + data["reality"]
    }

    print()
    print("1) 随机端口")
    print("2) 手动输入端口")
    print(f"3) 默认端口 {default}")

    choice = input("请选择 [1]: ").strip() or "1"

    if choice == "1":
        for _ in range(300):
            port = secrets.randbelow(50001) + 10000

            if port not in occupied and not port_used(port):
                print("随机端口：", port)
                return port

        fail("找不到可用端口")

    elif choice == "2":
        value = input("请输入端口: ").strip()

        if not re.fullmatch(r"[0-9]{1,5}", value):
            fail("端口格式不正确")

        port = int(value, 10)

    elif choice == "3":
        port = default

    else:
        fail("无效选择")

    if not (1024 <= port <= 65535 or port == 443):
        fail("端口范围不正确")

    if port == 8443:
        fail("8443 为 Nginx 本地 HTTPS 保留")

    if kind == "ss" and port == 443:
        fail("443 为 REALITY 保留")

    if port in occupied or port_used(port):
        fail("端口已被占用")

    return port


# ==========================================================
# sing-box 安装及配置管理
# ==========================================================

def ensure_sb():
    if shutil.which("sing-box"):
        if not SB_MARK.exists():
            fail(
                "检测到非本脚本安装的 sing-box，"
                "为防止覆盖已有配置，拒绝接管"
            )
        return

    if CONFIG.exists() and not SB_MARK.exists():
        fail("发现已有 sing-box 配置，拒绝覆盖")

    title("安装 sing-box")

    install_packages("curl", "ca-certificates")

    key = Path("/etc/apt/keyrings/sagernet.asc")
    source = Path("/etc/apt/sources.list.d/sagernet.sources")

    if not source.exists() and not key.exists():
        key.parent.mkdir(
            mode=0o755,
            parents=True,
            exist_ok=True
        )

        result = output(
            "curl", "-fsSL",
            "--max-time", "30",
            "https://packages.sagernet.org/gpg.key"
        )

        if "BEGIN PGP PUBLIC KEY BLOCK" not in result:
            fail("APT 软件源公钥格式异常")

        atomic_write(key, result + "\n", 0o644)

        atomic_write(
            source,
            "Types: deb\n"
            "URIs: https://packages.sagernet.org/deb/\n"
            "Suites: *\n"
            "Components: *\n"
            "Enabled: yes\n"
            "Signed-By: /etc/apt/keyrings/sagernet.asc\n",
            0o644
        )

        atomic_write(BASE / "installed-sagernet-repo", "1\n")

    elif not source.exists() or not key.exists():
        fail("已有不完整的 SagerNet APT 软件源，请先检查")

    install_packages("sing-box")

    if not shutil.which("sing-box"):
        fail("sing-box 安装失败")

    atomic_write(SB_MARK, "1\n")

    run("systemctl", "enable", "sing-box")

    print("sing-box 安装完成")


def render_config(data):
    inbounds = []

    for n in data["ss"]:
        inbounds.append({
            "type": "shadowsocks",
            "tag": n["id"],
            "listen": "0.0.0.0",
            "listen_port": n["port"],
            "method": n["method"],
            "password": n["password"]
        })

    for n in data["reality"]:
        inbounds.append({
            "type": "vless",
            "tag": n["id"],
            "listen": "0.0.0.0",
            "listen_port": n["port"],
            "users": [
                {
                    "uuid": n["uuid"],
                    "flow": "xtls-rprx-vision"
                }
            ],
            "tls": {
                "enabled": True,
                "server_name": n["sni"],
                "reality": {
                    "enabled": True,
                    "handshake": {
                        "server": "127.0.0.1",
                        "server_port": 8443
                    },
                    "private_key": n["private_key"],
                    "short_id": [n["sid"]]
                }
            }
        })

    return {
        "log": {
            "level": "warn"
        },
        "inbounds": inbounds,
        "outbounds": [
            {
                "type": "direct",
                "tag": "direct"
            }
        ]
    }


def sb_group():
    user = output(
        "systemctl", "show", "sing-box",
        "-p", "User", "--value"
    )

    if not user or user == "root":
        return 0

    return pwd.getpwnam(user).pw_gid


def commit_data(candidate):
    ensure_sb()

    SB_DIR.mkdir(mode=0o755, parents=True, exist_ok=True)

    config = render_config(candidate)

    content = json.dumps(
        config,
        indent=2,
        ensure_ascii=False
    ) + "\n"

    old_config = backup_file(CONFIG)
    old_data = backup_file(DATA)

    was_active = active("sing-box")

    with tempfile.TemporaryDirectory(
        dir=str(BASE)
    ) as temporary:

        test_config = Path(temporary) / "config.json"

        atomic_write(test_config, content)

        run(
            "sing-box",
            "check",
            "-c", test_config
        )

    try:
        gid = sb_group()

        atomic_write(
            CONFIG,
            content,
            0o640 if gid else 0o600,
            gid
        )

        if candidate["ss"] or candidate["reality"]:
            run("systemctl", "enable", "sing-box")
            run("systemctl", "restart", "sing-box")

            time.sleep(1.5)

            if not active("sing-box"):
                fail("sing-box 服务启动失败")
        else:
            run("systemctl", "stop", "sing-box")

        save_data(candidate)

    except BaseException:
        print("操作失败，正在恢复原配置……")

        restore_file(CONFIG, old_config)
        restore_file(DATA, old_data)

        if was_active:
            run(
                "systemctl", "restart", "sing-box",
                check=False
            )
        else:
            run(
                "systemctl", "stop", "sing-box",
                check=False
            )

        raise

    print("节点配置已保存")


def choose_method():
    title("选择 Shadowsocks 加密方式")

    for index, method in enumerate(METHODS, 1):
        print(f"{index}) {method}")

    choice = input("请选择 [1]: ").strip() or "1"

    if choice not in ["1", "2", "3", "4", "5"]:
        fail("无效加密方式")

    return METHODS[int(choice) - 1]


def generate_password(method):
    if method == METHODS[0]:
        return base64.b64encode(
            secrets.token_bytes(16)
        ).decode()

    if method == METHODS[1]:
        return base64.b64encode(
            secrets.token_bytes(32)
        ).decode()

    return secrets.token_hex(24)


def generate_keys():
    text = output(
        "sing-box", "generate", "reality-keypair"
    )

    private = re.search(
        r"Private\s*Key\s*:\s*(\S+)",
        text,
        re.I
    )

    public = re.search(
        r"Public\s*Key\s*:\s*(\S+)",
        text,
        re.I
    )

    if not private or not public:
        fail("无法解析 REALITY 密钥，请检查 sing-box 版本")

    return private.group(1), public.group(1)


# ==========================================================
# 网站文件管理
# ==========================================================

def site_update():
    title("更新 SkyVault Drive 网站")

    SITE.parent.mkdir(
        mode=0o755,
        parents=True,
        exist_ok=True
    )

    if SITE.is_symlink():
        fail("网站目录不能为符号链接")

    with tempfile.TemporaryDirectory(
        dir=str(SITE.parent),
        prefix=".skybox-site-"
    ) as temp:

        temp = Path(temp)

        repo = temp / "repo"
        new = temp / "new"
        old = temp / "old"

        run(
            "git", "clone",
            "--depth=1",
            REPO_URL,
            repo
        )

        src = repo / "public"

        if not (src / "index.html").is_file():
            src = repo

        if not (src / "index.html").is_file():
            fail("网站仓库缺少 index.html")

        if src.is_symlink():
            fail("不允许网站根目录为符号链接")

        for item in src.rglob("*"):
            if item.is_symlink():
                fail("网站仓库包含符号链接，拒绝部署")

        shutil.copytree(
            src,
            new,
            ignore=shutil.ignore_patterns(
                ".git", ".gitignore", ".github",
                ".env", ".env.*",
                "*.pem", "*.key",
                "node_modules"
            )
        )

        os.chmod(new, 0o755)

        for item in new.rglob("*"):
            if item.is_dir():
                os.chmod(item, 0o755)
            elif item.is_file():
                os.chmod(item, 0o644)

        if SITE.exists():
            os.replace(SITE, old)

        try:
            os.replace(new, SITE)
        except BaseException:
            if old.exists():
                os.replace(old, SITE)
            raise

    print("网站文件更新完成")


def nginx_config(domain, https=True):
    text = f"""# Managed by SkyBox v2
server {{
    listen 80;
    server_name {domain};

    server_tokens off;

    location ^~ /.well-known/acme-challenge/ {{
        root {ACME};
        default_type text/plain;
        try_files $uri =404;
    }}

    location / {{
        return 404;
    }}
}}
"""

    if https:
        text += f"""
server {{
    listen 127.0.0.1:8443 ssl http2;
    server_name {domain};

    root {SITE};
    index index.html;

    server_tokens off;

    ssl_certificate {LE}/{domain}/fullchain.pem;
    ssl_certificate_key {LE}/{domain}/privkey.pem;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:SkyBoxSSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    gzip on;
    gzip_vary on;
    gzip_min_length 1024;
    gzip_types text/plain text/css application/json
               application/javascript image/svg+xml;

    location ~ /\\. {{
        deny all;
    }}

    location / {{
        try_files $uri $uri/ /index.html;
    }}

    access_log /var/log/nginx/skyvault-access.log;
    error_log /var/log/nginx/skyvault-error.log warn;
}}
"""

    return text


def reload_nginx():
    run("nginx", "-t")

    if active("nginx"):
        run("systemctl", "reload", "nginx")
    else:
        run("systemctl", "start", "nginx")

    time.sleep(0.6)

    if not active("nginx"):
        fail("Nginx 未正常运行")


def write_nginx(domain, https=True):
    if NGINX_CONF.exists():
        existing = NGINX_CONF.read_text()

        if not existing.startswith("# Managed by SkyBox v2"):
            fail("发现非本项目创建的 Nginx 配置")

    old = backup_file(NGINX_CONF)

    try:
        atomic_write(
            NGINX_CONF,
            nginx_config(domain, https),
            0o644
        )

        reload_nginx()

    except BaseException:
        restore_file(NGINX_CONF, old)

        if active("nginx"):
            run(
                "systemctl", "reload", "nginx",
                check=False
            )

        raise


def prepare_acme():
    if ACME.is_symlink():
        fail("ACME 目录不能是符号链接")

    challenge = ACME / ".well-known" / "acme-challenge"

    for directory in [
        ACME,
        ACME / ".well-known",
        challenge
    ]:
        if directory.is_symlink():
            fail("ACME 目录不能包含符号链接")

        directory.mkdir(
            mode=0o755,
            parents=True,
            exist_ok=True
        )

        os.chmod(directory, 0o755)


def test_acme(domain):
    token = secrets.token_hex(20)

    path = (
        ACME / ".well-known" /
        "acme-challenge" / token
    )

    atomic_write(path, token, 0o644)

    try:
        result = output(
            "curl",
            "--noproxy", "*",
            "-fsS",
            "--max-time", "10",
            "--resolve", f"{domain}:80:127.0.0.1",
            f"http://{domain}/.well-known/acme-challenge/{token}"
        )

        if result != token:
            fail("ACME 本地目录验证失败")

    finally:
        remove_file(path)

    print("ACME 本地访问测试通过")


def check_https(domain=None):
    data = load_data()

    if not domain:
        domain = domain_of(data)

    if not domain or not valid_domain(domain):
        fail("请先部署网站")

    run(
        "curl",
        "--noproxy", "*",
        "-fsS",
        "--max-time", "12",
        "--resolve", f"{domain}:8443:127.0.0.1",
        f"https://{domain}:8443/",
        "-o", "/dev/null"
    )

    print("本机 HTTPS 验证正常")


def ensure_web_packages():
    if not shutil.which("nginx"):
        install_packages("nginx")
        atomic_write(NGINX_MARK, "1\n")

    if not shutil.which("certbot"):
        install_packages("certbot")
        atomic_write(CERTBOT_MARK, "1\n")

    run("systemctl", "enable", "nginx")


def setup_renewal(domain):
    if HOOK.exists():
        old = HOOK.read_text()

        if "# Managed by SkyBox v2" not in old:
            fail("发现已有非本版本的证书部署钩子")

    content = f"""#!/usr/bin/env bash
# Managed by SkyBox v2
set -Eeuo pipefail

export PATH=/usr/sbin:/usr/bin:/sbin:/bin

[[ "${{RENEWED_LINEAGE:-}}" == "{LE}/{domain}" ]] || exit 0

nginx -t

systemctl reload nginx

logger -t skybox "Certificate renewed: {domain}"
"""

    atomic_write(HOOK, content, 0o755)

    run(
        "systemctl",
        "enable",
        "--now",
        "certbot.timer"
    )

    if not active("certbot.timer"):
        fail("certbot.timer 未正常运行")

    print("证书自动续签已启用")


def request_certificate(domain):
    email = input(
        "Let's Encrypt 邮箱（直接回车跳过）: "
    ).strip()

    args = [
        "certbot",
        "certonly",
        "--webroot",
        "--webroot-path", str(ACME),
        "--preferred-challenges", "http",
        "--cert-name", domain,
        "--non-interactive",
        "--agree-tos",
        "--keep-until-expiring",
        "-d", domain,
    ]

    if email:
        if "@" not in email:
            fail("邮箱格式错误")
        args.extend(["--email", email])
    else:
        args.append("--register-unsafely-without-email")

    run(*args)

    if not (LE / domain / "fullchain.pem").exists():
        fail("未找到签发后的证书")


def site_install():
    data = load_data()

    if domain_of(data):
        fail("网站已经部署，请使用更新或迁移功能")

    pending = PENDING.read_text().strip() if PENDING.exists() else ""

    domain = input(
        f"输入灰云域名 [{pending}]: "
    ).strip().lower() or pending

    if not valid_domain(domain):
        fail("域名不合法")

    if pending and domain != pending:
        fail("存在未完成的部署，请先处理之前的域名")

    if not pending:
        if NGINX_CONF.exists() or HOOK.exists():
            fail("存在同名配置文件，拒绝覆盖")

        if SITE.exists() or ACME.exists():
            fail("存在同名网站目录，拒绝覆盖")

        if (LE / domain).exists():
            fail("已存在该域名的证书，拒绝自动接管")

    if port_used(8443):
        if not (
            pending and NGINX_CONF.exists()
            and "# Managed by SkyBox v2" in NGINX_CONF.read_text()
        ):
            fail("8443 端口已占用")

    if port_used(80) and not active("nginx"):
        fail("80 端口被其他服务占用")

    check_dns(domain)

    print()
    print("域名：", domain)
    print("网站：", SITE)
    print("ACME 验证目录：", ACME)
    print("本地 HTTPS：127.0.0.1:8443")

    if not ask("确认部署并同意 Let's Encrypt 服务条款？"):
        return

    atomic_write(PENDING, domain + "\n")

    ensure_web_packages()

    site_update()

    prepare_acme()

    write_nginx(domain, https=False)

    test_acme(domain)

    request_certificate(domain)

    write_nginx(domain, https=True)

    check_https(domain)

    setup_renewal(domain)

    data["website"] = {
        "domain": domain,
        "engine": "nginx",
        "cert_method": "webroot"
    }

    atomic_write(SITE_MARK, domain + "\n")

    save_data(data)

    remove_file(PENDING)

    os.chmod(BASE, 0o700)

    title("网站部署成功")

    print("域名：", domain)
    print("Web 服务：Nginx")
    print("HTTPS：127.0.0.1:8443")
    print("证书验证：Webroot")
    print("自动续签：已启用")

    print("建议立即使用网站菜单执行模拟续签测试")


# ==========================================================
# 旧版 Caddy 迁移
# ==========================================================

def migrate_caddy():
    data = load_data()
    domain = domain_of(data)

    if not valid_domain(domain):
        fail("没有检测到旧网站数据")

    if data["website"].get("engine") == "nginx":
        fail("已经是 Nginx 版本")

    if not CADDY_CONF.is_file():
        fail("未找到旧版 Caddyfile")

    if not (LE / domain / "fullchain.pem").exists():
        fail("旧网站证书不存在")

    if not (SITE / "index.html").exists():
        fail("旧网站文件不存在")

    if NGINX_CONF.exists():
        fail("存在同名 Nginx 配置，拒绝覆盖")

    old_caddy = CADDY_CONF.read_text()

    expected_caddy = f"""https://{domain}:8443 {{
    bind 127.0.0.1
    tls {BASE}/tls/fullchain.pem {BASE}/tls/privkey.pem
    root * {SITE}
    encode gzip zstd
    file_server
}}"""

    if old_caddy.strip() != expected_caddy.strip():
        fail(
            "Caddyfile 不完全符合旧版 SkyBox 模板，"
            "请检查是否还托管其他网站"
        )

    if HOOK.exists():
        text = HOOK.read_text()

        if (
            "systemctl reload caddy" not in text
            or str(BASE / "tls") not in text
            or str(LE / domain) not in text
        ):
            fail("证书钩子不符合旧版 SkyBox 模板")

    check_dns(domain)

    version = output("certbot", "--version")

    numbers = re.search(r"(\d+)\.(\d+)", version)

    if not numbers:
        fail("无法识别 Certbot 版本")

    if (int(numbers[1]), int(numbers[2])) < (2, 3):
        fail("旧版迁移需要 Certbot 2.3 或更高版本")

    print("旧网站：", domain)
    print("保留原有证书、节点、密码和密钥")
    print("将停止旧版 Caddy 并切换到 Nginx")
    print("迁移期间网站可能短暂中断")

    if not ask("确认开始迁移？"):
        return

    backup = BASE / (
        "migration-backup-" +
        datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    )

    backup.mkdir(mode=0o700)

    shutil.copy2(DATA, backup / "nodes.json")
    shutil.copy2(CADDY_CONF, backup / "Caddyfile")

    old_hook = backup_file(HOOK)

    if HOOK.exists():
        shutil.copy2(HOOK, backup / "skybox-reload.sh")

    old_data = backup_file(DATA)

    was_caddy_active = active("caddy")
    was_caddy_enabled = enabled("caddy")

    nginx_was_active = active("nginx")

    renewal_changed = False

    try:
        run("systemctl", "stop", "caddy")

        if port_used(8443):
            fail("停止 Caddy 后，8443 仍被占用")

        if port_used(80) and not active("nginx"):
            fail("80 端口被其他程序占用")

        ensure_web_packages()

        prepare_acme()

        remove_file(HOOK)

        write_nginx(domain, https=True)

        test_acme(domain)

        check_https(domain)

        setup_renewal(domain)

        run(
            "certbot",
            "reconfigure",
            "--cert-name", domain,
            "--authenticator", "webroot",
            "--webroot-path", ACME,
            "--non-interactive"
        )

        renewal_changed = True

        run("systemctl", "disable", "caddy")

        data["website"] = {
            "domain": domain,
            "engine": "nginx",
            "cert_method": "webroot"
        }

        atomic_write(SITE_MARK, domain + "\n")

        save_data(data)

        os.chmod(BASE, 0o700)

        print("迁移完成")
        print("旧配置备份：", backup)
        print("旧 Caddy 软件及配置暂时保留，不再自动启动")

    except BaseException:
        print("迁移失败，正在尝试恢复……")

        restore_file(DATA, old_data)
        restore_file(HOOK, old_hook)

        remove_file(NGINX_CONF)
        remove_file(SITE_MARK)

        if active("nginx"):
            if nginx_was_active:
                run(
                    "systemctl", "reload", "nginx",
                    check=False
                )
            else:
                run(
                    "systemctl", "disable", "--now", "nginx",
                    check=False
                )

        try:
            caddy_gid = grp.getgrnam("caddy").gr_gid
            os.chown(BASE, 0, caddy_gid)
            os.chmod(BASE, 0o750)
        except KeyError:
            pass

        if was_caddy_enabled:
            run("systemctl", "enable", "caddy", check=False)

        if was_caddy_active:
            run("systemctl", "restart", "caddy", check=False)

        if renewal_changed:
            print(
                "注意：Certbot 的验证方式可能已经改变，"
                "请检查续签配置"
            )

        print("备份目录：", backup)

        raise


# ==========================================================
# 证书管理
# ==========================================================

def managed_domain():
    data = load_data()
    domain = domain_of(data)

    if not valid_domain(domain):
        fail("尚未部署网站")

    if data["website"].get("engine") != "nginx":
        fail("请先执行旧版 Caddy 迁移")

    if not SITE_MARK.exists():
        fail("缺少本项目的网站管理标记")

    if SITE_MARK.read_text().strip() != domain:
        fail("网站管理标记与域名不一致")

    return domain


def certificate_info():
    data = load_data()
    domain = domain_of(data)

    if not valid_domain(domain):
        fail("尚未部署网站")

    cert = LE / domain / "fullchain.pem"

    if not cert.exists():
        fail("证书文件不存在")

    title("网站和证书信息")

    print("域名：", domain)
    print(
        "网站引擎：",
        data["website"].get("engine", "caddy")
    )

    print("网站目录：", SITE)
    print("证书目录：", LE / domain)

    run(
        "openssl", "x509",
        "-in", cert,
        "-noout",
        "-subject",
        "-issuer",
        "-startdate",
        "-enddate"
    )

    end = output(
        "openssl", "x509",
        "-in", cert,
        "-noout", "-enddate"
    ).split("=", 1)[1]

    timestamp = time.mktime(
        time.strptime(end, "%b %d %H:%M:%S %Y %Z")
    )

    # 将 GMT 证书时间转换为 UTC 时间戳
    import calendar

    timestamp = calendar.timegm(
        time.strptime(end, "%b %d %H:%M:%S %Y %Z")
    )

    days = int((timestamp - time.time()) // 86400)

    print("证书剩余天数：", days)

    if days < 0:
        print("警告：证书已经过期")
    elif days <= 15:
        print("提示：请检查自动续签是否正常")

    print(
        "自动续签：",
        "运行中" if active("certbot.timer") else "未运行"
    )


def test_renewal():
    domain = managed_domain()

    test_acme(domain)

    print("正在模拟证书续签……")

    run(
        "certbot", "renew",
        "--cert-name", domain,
        "--dry-run",
        "--non-interactive"
    )

    print("证书模拟续签成功")


def manual_renewal():
    domain = managed_domain()

    print("检查证书是否需要续签……")

    run(
        "certbot", "renew",
        "--cert-name", domain,
        "--non-interactive"
    )

    check_https(domain)

    print("证书续签检查完成")


def renewal_status():
    title("自动续签状态")

    run(
        "systemctl", "status",
        "certbot.timer",
        "--no-pager",
        check=False
    )

    run(
        "systemctl", "list-timers",
        "certbot.timer",
        "--all",
        "--no-pager",
        check=False
    )

    print()
    print("证书部署钩子：", HOOK)

    print(
        "钩子状态：",
        "正常" if HOOK.exists() and os.access(HOOK, os.X_OK)
        else "不存在或不可执行"
    )


def delete_site(force=False):
    data = load_data()

    if data["reality"] and not force:
        fail("仍有 REALITY 节点依赖网站，请先删除这些节点")

    domain = managed_domain()

    if not force:
        if not ask("确认删除网站、Nginx 项目配置和证书？"):
            return

    if NGINX_CONF.exists():
        expected = nginx_config(domain, True)

        if NGINX_CONF.read_text() != expected:
            fail("Nginx 配置已被手动修改，拒绝自动删除")

    if HOOK.exists():
        if "# Managed by SkyBox v2" not in HOOK.read_text():
            fail("证书部署钩子不属于本项目")

    old_nginx = backup_file(NGINX_CONF)

    try:
        remove_file(NGINX_CONF)

        if active("nginx"):
            reload_nginx()

    except BaseException:
        restore_file(NGINX_CONF, old_nginx)
        raise

    remove_file(HOOK)

    if (LE / domain).exists():
        run(
            "certbot", "delete",
            "--cert-name", domain,
            "--non-interactive"
        )

    if SITE.is_symlink() or ACME.is_symlink():
        fail("网站目录异常，拒绝递归删除")

    if SITE.exists():
        shutil.rmtree(SITE)

    if ACME.exists():
        shutil.rmtree(ACME)

    data["website"] = None

    save_data(data)

    remove_file(SITE_MARK)
    remove_file(PENDING)

    print("网站及本项目证书已删除")
    print("未停止其他 Nginx 网站")


# ==========================================================
# 节点创建、查看及修改
# ==========================================================

def new_ss():
    ensure_sb()

    data = load_data()

    port = choose_port("ss", data)
    method = choose_method()

    node = {
        "id": "ss-" + secrets.token_hex(4),
        "port": port,
        "method": method,
        "password": generate_password(method)
    }

    data["ss"].append(node)

    commit_data(data)

    print("新节点：", node["id"])

    show_one("ss", node)


def new_reality():
    domain = managed_domain()

    check_https(domain)

    ensure_sb()

    data = load_data()

    port = choose_port("reality", data)

    private, public = generate_keys()

    node = {
        "id": "reality-" + secrets.token_hex(4),
        "port": port,
        "uuid": str(uuid.uuid4()),
        "private_key": private,
        "public_key": public,
        "sid": secrets.token_hex(8),
        "sni": domain
    }

    data["reality"].append(node)

    commit_data(data)

    print("新节点：", node["id"])

    show_one("reality", node)


def list_nodes(kind=None):
    data = load_data()

    title("已安装节点")

    print(
        f"{'ID':<22}"
        f"{'类型':<12}"
        f"{'端口':<9}"
        f"加密方式 / SNI"
    )

    print("-" * 70)

    found = False

    for group in ["ss", "reality"]:
        if kind and group != kind:
            continue

        for n in data[group]:
            found = True

            detail = n["method"] if group == "ss" else n["sni"]

            print(
                f"{n['id']:<22}"
                f"{group.upper():<14}"
                f"{n['port']:<10}"
                f"{detail}"
            )

    if not found:
        print("暂无节点")

    return found


def select_node(kind, data):
    if not list_nodes(kind):
        fail("没有可操作的节点")

    node_id = input("输入节点 ID: ").strip()

    for node in data[kind]:
        if node["id"] == node_id:
            return node

    fail("节点不存在或类型不匹配")


def server_host(data):
    domain = domain_of(data)

    if domain:
        return domain

    return public_ip()


def link_one(kind, node, host):
    node_id = quote(node["id"], safe="")

    if kind == "ss":
        method = node["method"]
        password = node["password"]

        if method.startswith("2022-"):
            user = (
                quote(method, safe="") +
                ":" +
                quote(password, safe="")
            )
        else:
            raw = f"{method}:{password}".encode()

            user = base64.urlsafe_b64encode(
                raw
            ).decode().rstrip("=")

        return (
            f"ss://{user}@{host}:"
            f"{node['port']}#{node_id}"
        )

    query = urlencode({
        "encryption": "none",
        "security": "reality",
        "sni": node["sni"],
        "fp": "chrome",
        "pbk": node["public_key"],
        "sid": node["sid"],
        "type": "tcp",
        "flow": "xtls-rprx-vision"
    })

    return (
        f"vless://{node['uuid']}@{host}:"
        f"{node['port']}?{query}#{node_id}"
    )


def show_one(kind, node):
    data = load_data()

    host = server_host(data)

    link = link_one(kind, node, host)

    title("节点分享链接")

    print(link)

    print()
    print("节点二维码：")

    if shutil.which("qrencode"):
        run(
            "qrencode",
            "-t", "ANSIUTF8",
            stdin_text=link,
            check=False
        )

    print()
    print("分享链接包含节点凭据，请妥善保管")


def show_all():
    data = load_data()

    if not list_nodes():
        return

    host = server_host(data)

    title("全部节点分享链接")

    for kind in ["ss", "reality"]:
        for node in data[kind]:
            print()
            print(node["id"])
            print(link_one(kind, node, host))

    print()
    print("请勿公开分享以上内容")


def modify_node(kind, action):
    data = load_data()

    node = select_node(kind, data)

    if action == "show":
        show_one(kind, node)
        return

    if action == "port":
        node["port"] = choose_port(kind, data)

    elif action == "cipher":
        method = choose_method()

        node["method"] = method
        node["password"] = generate_password(method)

    elif action == "password":
        if not ask("重新生成密码后旧链接将失效，确认？"):
            return

        node["password"] = generate_password(node["method"])

    elif action == "uuid":
        if not ask("确认重新生成 UUID？"):
            return

        node["uuid"] = str(uuid.uuid4())

    elif action == "keys":
        if not ask("确认重新生成密钥对？"):
            return

        private, public = generate_keys()

        node["private_key"] = private
        node["public_key"] = public

    elif action == "sid":
        node["sid"] = secrets.token_hex(8)

    elif action == "sni":
        domain = managed_domain()

        sni = input("输入新 SNI 域名: ").strip().lower()

        if not valid_domain(sni):
            fail("域名不合法")

        cert = LE / domain / "fullchain.pem"

        result = output(
            "openssl", "x509",
            "-in", cert,
            "-noout",
            "-checkhost", sni
        )

        if "does match certificate" not in result:
            fail("新 SNI 与证书不匹配")

        check_https(sni)

        node["sni"] = sni

    elif action == "delete":
        if not ask(f"确认删除节点 {node['id']}？"):
            return

        data[kind].remove(node)

    else:
        fail("不支持的操作")

    commit_data(data)

    if action != "delete":
        print("修改成功")

        if ask("是否显示更新后的分享链接？"):
            show_one(kind, node)
    else:
        print("节点已删除")


# ==========================================================
# 客户端配置导出
# ==========================================================

def export_nodes():
    data = load_data()

    if not data["ss"] and not data["reality"]:
        fail("当前没有节点")

    title("节点配置导出")

    print("1) 全部分享链接")
    print("2) Mihomo / Clash Meta JSON")
    print("3) sing-box 客户端 JSON")

    choice = input("请选择: ").strip()

    if choice == "1":
        show_all()
        return

    if choice not in ["2", "3"]:
        fail("无效选择")

    host = server_host(data)

    items = []

    if choice == "2":
        for n in data["ss"]:
            items.append({
                "name": n["id"],
                "type": "ss",
                "server": host,
                "port": n["port"],
                "cipher": n["method"],
                "password": n["password"],
                "udp": True
            })

        for n in data["reality"]:
            items.append({
                "name": n["id"],
                "type": "vless",
                "server": host,
                "port": n["port"],
                "uuid": n["uuid"],
                "network": "tcp",
                "udp": True,
                "tls": True,
                "servername": n["sni"],
                "client-fingerprint": "chrome",
                "flow": "xtls-rprx-vision",
                "reality-opts": {
                    "public-key": n["public_key"],
                    "short-id": n["sid"]
                }
            })

        result = {"proxies": items}
        filename = BASE / "mihomo-nodes.json"

    else:
        for n in data["ss"]:
            items.append({
                "type": "shadowsocks",
                "tag": n["id"],
                "server": host,
                "server_port": n["port"],
                "method": n["method"],
                "password": n["password"]
            })

        for n in data["reality"]:
            items.append({
                "type": "vless",
                "tag": n["id"],
                "server": host,
                "server_port": n["port"],
                "uuid": n["uuid"],
                "flow": "xtls-rprx-vision",
                "tls": {
                    "enabled": True,
                    "server_name": n["sni"],
                    "utls": {
                        "enabled": True,
                        "fingerprint": "chrome"
                    },
                    "reality": {
                        "enabled": True,
                        "public_key": n["public_key"],
                        "short_id": n["sid"]
                    }
                }
            })

        result = {"outbounds": items}
        filename = BASE / "sing-box-nodes.json"

    content = json.dumps(
        result,
        ensure_ascii=False,
        indent=2
    ) + "\n"

    print()
    print(content)

    if ask("是否保存到本机配置文件？"):
        atomic_write(filename, content)
        print("已保存到：", filename)

    print("以上为节点配置片段，包含凭据，请妥善保管")


# ==========================================================
# 服务管理
# ==========================================================

def status():
    title("SkyBox 服务状态")

    for service in [
        "sing-box",
        "nginx",
        "certbot.timer"
    ]:
        state = "运行中" if active(service) else "未运行"

        print(f"{service:<20} {state}")

    data = load_data()

    print()
    print("SS 节点数量：", len(data["ss"]))
    print("REALITY 节点数量：", len(data["reality"]))
    print("网站域名：", domain_of(data) or "未部署")

    list_nodes()

    ports = {80, 443, 8443}

    ports.update(
        n["port"] for n in data["ss"] + data["reality"]
    )

    title("相关端口监听状态")

    for line in output("ss", "-H", "-ltnup").splitlines():
        if any(
            re.search(rf":{port}\s", line)
            for port in ports
        ):
            print(line)


def show_logs():
    run(
        "journalctl",
        "-u", "sing-box",
        "-u", "nginx",
        "-u", "certbot.service",
        "--no-pager",
        "-n", "100",
        check=False
    )


def restart_services():
    data = load_data()

    if SITE_MARK.exists():
        reload_nginx()
        print("Nginx 已重新加载")

    if (
        SB_MARK.exists()
        and CONFIG.exists()
        and (data["ss"] or data["reality"])
    ):
        run(
            "sing-box", "check",
            "-c", CONFIG
        )

        run("systemctl", "restart", "sing-box")

        time.sleep(1)

        if not active("sing-box"):
            fail("sing-box 重启失败")

        print("sing-box 已重新启动")

    status()


def backup_config():
    stamp = datetime.datetime.now().strftime(
        "%Y%m%d-%H%M%S"
    )

    directory = Path("/root") / f"skybox-backup-{stamp}"

    directory.mkdir(mode=0o700)

    for path in [DATA, CONFIG, NGINX_CONF, HOOK]:
        if path.exists():
            destination = directory / path.name

            shutil.copy2(path, destination)

            os.chmod(destination, 0o600)

    print("配置备份完成：", directory)
    print("备份包含节点密码和私钥，请勿公开")
    print("此备份不包含网站资源和 Let's Encrypt 账户目录")


# ==========================================================
# 快捷命令
# ==========================================================

def install_shortcuts():
    if not SELF.is_file():
        return

    text = SELF.read_text()

    if "# SKYBOX-NGINX-V2" not in text:
        return

    for name in ["sk", "skybox"]:
        target = Path("/usr/local/bin") / name

        if target.is_symlink():
            print("跳过已有符号链接：", target)
            continue

        if target.exists():
            try:
                old = target.read_text()
            except Exception:
                print("跳过非文本快捷命令：", target)
                continue

            is_legacy = (
                "BASE=/etc/skybox" in old
                and "SkyBox 节点管理" in old
            )

            if "# SKYBOX-NGINX-V2" not in old and not is_legacy:
                print("跳过其他程序的快捷命令：", target)
                continue

            if old == text:
                continue

        atomic_write(target, text, 0o700)


# ==========================================================
# 卸载
# ==========================================================

def full_uninstall():
    title("卸载 SkyBox")

    data = load_data()

    print("将删除：")
    print("1. 所有本项目节点和凭据")
    print("2. 本项目的网站配置和证书")
    print("3. 本项目管理的 sing-box 配置")
    print("4. sk 和 skybox 快捷命令")
    print()
    print("不会直接删除系统日志或其他网站配置")

    if PENDING.exists():
        fail("存在未完成的网站部署，请先处理部署状态")

    if domain_of(data) and not SITE_MARK.exists():
        fail("检测到旧版网站，请先完成迁移或手动处理旧网站")

    if not ask("确认继续卸载？"):
        return

    if input("请输入 DELETE 再次确认: ").strip() != "DELETE":
        print("已取消")
        return

    if ask("卸载前是否备份配置？"):
        backup_config()

    if domain_of(data):
        delete_site(force=True)

    if SB_MARK.exists():
        run(
            "systemctl", "disable", "--now", "sing-box",
            check=False
        )

        remove_file(CONFIG)

        if ask("是否卸载本脚本安装的 sing-box 软件包？"):
            run(
                "apt-get", "purge", "-y", "sing-box",
                check=False
            )

    if NGINX_MARK.exists():
        print()
        print("Nginx 可能已被其他项目使用。")

        if ask("确认服务器没有其他网站，并卸载 Nginx？"):
            run(
                "apt-get", "purge", "-y", "nginx",
                check=False
            )

    if CERTBOT_MARK.exists():
        renewal = Path("/etc/letsencrypt/renewal")

        certificates = (
            list(renewal.glob("*.conf"))
            if renewal.exists() else []
        )

        if not certificates:
            if ask("是否卸载 Certbot？"):
                run(
                    "apt-get", "purge", "-y", "certbot",
                    check=False
                )
        else:
            print("检测到其他证书，保留 Certbot")

    for name in ["sk", "skybox"]:
        path = Path("/usr/local/bin") / name

        if path.is_file() and not path.is_symlink():
            try:
                if "# SKYBOX-NGINX-V2" in path.read_text():
                    path.unlink()
            except Exception:
                pass

    for path in [
        DATA,
        SB_MARK,
        NGINX_MARK,
        CERTBOT_MARK,
        SITE_MARK,
        PENDING,
        BASE / "mihomo-nodes.json",
        BASE / "sing-box-nodes.json",
    ]:
        remove_file(path)

    if BASE.exists() and not any(BASE.iterdir()):
        BASE.rmdir()
    elif BASE.exists():
        print("存在迁移备份或其他保留文件：", BASE)

    print("SkyBox 项目资源已清理")
    print("共享依赖、旧版迁移备份及软件源未强制删除")

    sys.exit(0)


# ==========================================================
# 菜单
# ==========================================================

def safe_action(function, *args):
    try:
        function(*args)

    except KeyboardInterrupt:
        print("\n操作已取消")

    except (
        SkyError,
        OSError,
        ValueError,
        subprocess.SubprocessError,
        KeyError
    ) as exc:
        print()
        print("操作失败：", exc)


def node_menu(kind):
    name = "Shadowsocks" if kind == "ss" else "VLESS-REALITY"

    while True:
        title(f"{name} 节点管理")

        print("1) 新增节点")
        print("2) 查看已安装节点")
        print("3) 修改端口")

        if kind == "ss":
            print("4) 修改加密方式")
            print("5) 重新生成密码")
        else:
            print("4) 修改 SNI")
            print("5) 重新生成 UUID")
            print("6) 重新生成密钥对")
            print("7) 重新生成 Short ID")

        print("8) 查看节点分享链接及二维码")
        print("9) 删除指定节点")
        print("0) 返回主菜单")

        choice = input("请选择: ").strip()

        if choice == "0":
            return

        if choice == "1":
            safe_action(new_ss if kind == "ss" else new_reality)
            continue

        if choice == "2":
            safe_action(list_nodes, kind)
            continue

        actions = {
            "3": "port",
            "8": "show",
            "9": "delete"
        }

        if kind == "ss":
            actions.update({
                "4": "cipher",
                "5": "password"
            })
        else:
            actions.update({
                "4": "sni",
                "5": "uuid",
                "6": "keys",
                "7": "sid"
            })

        if choice in actions:
            safe_action(
                modify_node,
                kind,
                actions[choice]
            )
        else:
            print("无效选择")


def update_managed_site():
    domain = managed_domain()

    site_update()

    check_https(domain)


def reload_managed_nginx():
    domain = managed_domain()

    reload_nginx()

    check_https(domain)


def website_menu():
    while True:
        data = load_data()

        title("SkyVault Drive 网站管理")

        website = data.get("website") or {}

        print("网站域名：", domain_of(data) or "未部署")

        print(
            "网站引擎：",
            website.get(
                "engine",
                "旧版 Caddy" if website else "未安装"
            )
        )

        print(
            "Nginx 状态：",
            "运行中" if active("nginx") else "未运行"
        )

        print(
            "自动续签：",
            "运行中" if active("certbot.timer") else "未运行"
        )

        print("-" * 48)

        print("1) 首次部署网站 / 重试未完成部署")
        print("2) 更新网站")
        print("3) 查看域名和证书信息")
        print("4) 检查本机 HTTPS")
        print("5) 模拟证书自动续签")
        print("6) 手动检查并续签证书")
        print("7) 查看自动续签状态")
        print("8) 重新加载 Nginx")
        print("9) 删除网站及证书")
        print("10) 旧版 Caddy 迁移到 Nginx")
        print("0) 返回主菜单")

        choice = input("请选择: ").strip()

        if choice == "0":
            return

        actions = {
            "1": site_install,
            "2": update_managed_site,
            "3": certificate_info,
            "4": check_https,
            "5": test_renewal,
            "6": manual_renewal,
            "7": renewal_status,
            "8": reload_managed_nginx,
            "9": delete_site,
            "10": migrate_caddy
        }

        if choice in actions:
            safe_action(actions[choice])
        else:
            print("无效选择")


def main():
    ensure_tools()

    load_data()

    install_shortcuts()

    while True:
        data = load_data()

        title(f"SkyBox v{VERSION} 节点管理系统")

        print(
            f"SS：{len(data['ss'])} 个    "
            f"REALITY：{len(data['reality'])} 个"
        )

        print(
            "网站：",
            domain_of(data) or "未部署"
        )

        print("-" * 48)

        print("1) Shadowsocks 节点管理")
        print("2) SkyVault Drive 网站管理")
        print("3) VLESS-REALITY 节点管理")
        print("4) 查看分享链接 / 导出配置")
        print("5) 查看服务状态")
        print("6) 查看运行日志")
        print("7) 重启或重新加载服务")
        print("8) 卸载 SkyBox")
        print("9) 备份节点及服务配置")
        print("0) 退出")

        print("-" * 48)

        choice = input("请选择: ").strip()

        if choice == "0":
            print("已退出 SkyBox")
            return

        elif choice == "1":
            safe_action(node_menu, "ss")

        elif choice == "2":
            safe_action(website_menu)

        elif choice == "3":
            safe_action(node_menu, "reality")

        elif choice == "4":
            safe_action(export_nodes)

        elif choice == "5":
            safe_action(status)

        elif choice == "6":
            safe_action(show_logs)

        elif choice == "7":
            safe_action(restart_services)

        elif choice == "8":
            safe_action(full_uninstall)

        elif choice == "9":
            safe_action(backup_config)

        else:
            print("无效选择")


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        print("\n已退出")
    except Exception as exc:
        print("程序启动失败：", exc)
        sys.exit(1)

SKYBOX_PYTHON
