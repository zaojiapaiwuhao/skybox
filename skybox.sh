#!/usr/bin/env bash
# SKYBOX-NGINX-V2
# SkyBox v2.2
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

SELF="$(readlink -f -- "${BASH_SOURCE[0]}")"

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
import calendar
import fcntl
import pwd
import grp
import getpass
import binascii
import warnings

from pathlib import Path
from urllib.parse import quote, urlencode

# ==========================================================
# SkyBox v2.2
# 基础设置
# ==========================================================

VERSION = "2.2"

BASE = Path("/etc/skybox")
DATA = BASE / "nodes.json"

SB_DIR = Path("/etc/sing-box")
CONFIG = SB_DIR / "config.json"

SITE = Path("/var/www/skyvault-drive")
ACME = Path("/var/www/skybox-acme")

NGINX_CONF = Path("/etc/nginx/conf.d/skyvault-drive.conf")

BACKUPS = Path("/var/backups/skybox")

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

KEY_LENGTHS = {
    "2022-blake3-aes-128-gcm": 16,
    "2022-blake3-aes-256-gcm": 32,
}

os.umask(0o022)

if BASE.is_symlink():
    sys.exit("拒绝使用符号链接形式的配置目录")

BASE.mkdir(mode=0o700, parents=True, exist_ok=True)

if BASE.stat().st_uid != 0:
    sys.exit("配置目录必须属于 root")

os.chmod(BASE, 0o700)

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
    while True:
        value = input(
            message + " [y/N]: "
        ).strip().lower()

        if value in ("y", "yes"):
            return True

        if value in ("", "n", "no"):
            return False

        print("请输入 y 确认，或输入 n 取消")


def run(*args, capture=False, check=True, timeout=None,
        stdin_text=None, quiet=False, env=None, cwd=None):

    command = [str(x) for x in args]

    options = {
        "text": True,
        "check": check,
        "timeout": timeout,
        "input": stdin_text,
    }

    if env is not None:
        options["env"] = env

    if cwd is not None:
        options["cwd"] = str(cwd)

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
        "systemctl",
        "is-active",
        "--quiet",
        service,
        check=False,
        quiet=True
    ).returncode == 0


def enabled(service):
    return run(
        "systemctl",
        "is-enabled",
        "--quiet",
        service,
        check=False,
        quiet=True
    ).returncode == 0


def install_packages(*packages):
    env = os.environ.copy()
    env["DEBIAN_FRONTEND"] = "noninteractive"

    run("apt-get", "update", env=env)

    run(
        "apt-get",
        "install",
        "-y",
        *packages,
        env=env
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
        package
        for cmd, package in tools.items()
        if not shutil.which(cmd)
    ]

    if missing:
        install_packages(*missing, "ca-certificates")


# ==========================================================
# 文件管理
# ==========================================================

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

    if not path.is_file():
        fail(f"不是普通文件：{path}")

    info = path.stat()

    return (
        path.read_text(encoding="utf-8"),
        info.st_mode & 0o777,
        info.st_gid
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


def clear_exports():
    for path in [
        BASE / "mihomo-nodes.json",
        BASE / "sing-box-nodes.json"
    ]:
        remove_file(path)


# ==========================================================
# 节点数据库
# ==========================================================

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
    if DATA.is_symlink():
        fail("拒绝读取符号链接形式的节点数据库")

    if not DATA.exists():
        if SB_MARK.exists() or SITE_MARK.exists():
            fail("节点数据库丢失，请先检查历史备份")

        save_data({
            "ss": [],
            "reality": [],
            "website": None
        })

    try:
        data = json.loads(
            DATA.read_text(encoding="utf-8")
        )
    except Exception:
        fail("nodes.json 损坏，请检查或恢复备份")

    if not isinstance(data, dict):
        fail("数据库格式错误")

    for group in ["ss", "reality"]:
        if not isinstance(data.get(group), list):
            fail(f"{group} 数据格式错误")

        for node in data[group]:
            if not isinstance(node, dict):
                fail(f"{group} 节点格式错误")

    data.setdefault("website", None)

    if (
        data["website"] is not None
        and not isinstance(data["website"], dict)
    ):
        fail("网站数据格式错误")

    os.chmod(DATA, 0o600)

    return data


def domain_of(data):
    return (data.get("website") or {}).get("domain", "")


def valid_domain(domain):
    if not isinstance(domain, str):
        return False

    pattern = (
        r"(?=.{1,253}$)"
        r"(?:[a-zA-Z0-9]"
        r"(?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+"
        r"[a-zA-Z]{2,63}"
    )

    return bool(re.fullmatch(pattern, domain))


# ==========================================================
# 网络与端口检查
# ==========================================================

def public_ip():
    result = output(
        "curl",
        "-4fsS",
        "--max-time",
        "10",
        "https://api.ipify.org"
    )

    try:
        return str(ipaddress.IPv4Address(result))
    except ValueError:
        fail("无法获得有效公网 IPv4")


def check_dns(domain):
    ip = public_ip()

    try:
        addresses = {
            result[4][0]
            for result in socket.getaddrinfo(
                domain,
                None,
                socket.AF_INET
            )
        }
    except socket.gaierror:
        fail("域名 IPv4 解析失败")

    print("服务器公网 IPv4：", ip)
    print("域名 IPv4 解析：", ", ".join(sorted(addresses)))

    if addresses != {ip}:
        fail(
            "域名解析不匹配，请检查 A 记录"
        )

    try:
        ipv6 = {
            result[4][0]
            for result in socket.getaddrinfo(
                domain,
                None,
                socket.AF_INET6
            )
        }
    except socket.gaierror:
        ipv6 = set()

    if ipv6:
        fail(
            "检测到 AAAA 记录，当前脚本仅支持 IPv4"
        )


def port_used(port):
    for option in ["-ltn", "-lun"]:
        result = output(
            "ss",
            "-H",
            option,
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
    print("0) 取消")

    choice = input("请选择 [1]: ").strip() or "1"

    if choice == "0":
        return None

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
# sing-box 安装
# ==========================================================

def ensure_sb():
    if SB_DIR.is_symlink():
        fail("sing-box 配置目录不能是符号链接")

    if shutil.which("sing-box"):
        if not SB_MARK.is_file() or SB_MARK.is_symlink():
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

    source = Path(
        "/etc/apt/sources.list.d/sagernet.sources"
    )

    if key.is_symlink() or source.is_symlink():
        fail("软件源路径异常")

    if not source.exists() and not key.exists():
        key.parent.mkdir(
            mode=0o755,
            parents=True,
            exist_ok=True
        )

        result = output(
            "curl",
            "-fsSL",
            "--max-time",
            "30",
            "https://sing-box.app/gpg.key"
        )

        if "BEGIN PGP PUBLIC KEY BLOCK" not in result:
            fail("APT 软件源公钥格式异常")

        atomic_write(key, result + "\n", 0o644)

        atomic_write(
            source,
            "Types: deb\n"
            "URIs: https://deb.sagernet.org/\n"
            "Suites: *\n"
            "Components: *\n"
            "Enabled: yes\n"
            "Signed-By: /etc/apt/keyrings/sagernet.asc\n",
            0o644
        )

        atomic_write(
            BASE / "installed-sagernet-repo",
            "1\n"
        )

    elif not source.exists() or not key.exists():
        fail("已有不完整的 SagerNet APT 软件源")

    install_packages("sing-box")

    if not shutil.which("sing-box"):
        fail("sing-box 安装失败")

    atomic_write(SB_MARK, "1\n")

    run("systemctl", "enable", "sing-box")

    print("sing-box 安装完成")


def require_managed_sb():
    if not SB_MARK.is_file() or SB_MARK.is_symlink():
        fail("sing-box 未安装或不属于本项目")

    if not shutil.which("sing-box"):
        fail("未找到 sing-box 程序")

    if CONFIG.is_symlink() or not CONFIG.is_file():
        fail("sing-box 配置不存在或异常")

    if SB_DIR.is_symlink():
        fail("sing-box 配置目录异常")


# ==========================================================
# sing-box 配置生成
# ==========================================================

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
    group = output(
        "systemctl",
        "show",
        "sing-box",
        "-p",
        "Group",
        "--value"
    )

    if group:
        if group.isdigit():
            return int(group)

        return grp.getgrnam(group).gr_gid

    user = output(
        "systemctl",
        "show",
        "sing-box",
        "-p",
        "User",
        "--value"
    )

    if not user or user == "root":
        return 0

    if user.isdigit():
        return pwd.getpwuid(int(user)).pw_gid

    return pwd.getpwnam(user).pw_gid


def validate_nodes(data):
    ports = set()
    ids = set()

    for kind in ["ss", "reality"]:
        if not isinstance(data.get(kind), list):
            fail("节点列表格式错误")

        for node in data[kind]:
            if not isinstance(node, dict):
                fail("节点数据格式错误")

            node_id = node.get("id")
            port = node.get("port")

            if not isinstance(node_id, str) or not node_id:
                fail("节点 ID 无效")

            if node_id in ids:
                fail("存在重复节点 ID")

            if type(port) is not int:
                fail("节点端口类型错误")

            if not (1024 <= port <= 65535 or port == 443):
                fail("节点端口超出范围")

            if port == 8443:
                fail("8443 为 Nginx 保留端口")

            if kind == "ss" and port == 443:
                fail("SS 节点不能使用 443 端口")

            if port in ports:
                fail("存在重复端口")

            ids.add(node_id)
            ports.add(port)

            if kind == "ss":
                method = node.get("method")
                password = node.get("password")

                if method not in METHODS:
                    fail("不支持的 Shadowsocks 加密方式")

                if not isinstance(password, str) or not password:
                    fail("节点密码不能为空")

                if method in KEY_LENGTHS:
                    validate_2022_password(method, password)

            else:
                for field in [
                    "uuid",
                    "sni",
                    "private_key",
                    "public_key",
                    "sid"
                ]:
                    if (
                        not isinstance(node.get(field), str)
                        or not node[field]
                    ):
                        fail(f"REALITY 字段无效：{field}")

                try:
                    uuid.UUID(node["uuid"])
                except ValueError:
                    fail("REALITY UUID 格式错误")

                if not valid_domain(node["sni"]):
                    fail("REALITY SNI 格式错误")

                if not re.fullmatch(
                    r"(?:[a-fA-F0-9]{2}){1,8}",
                    node["sid"]
                ):
                    fail("REALITY Short ID 格式错误")


def commit_data(candidate):
    validate_nodes(candidate)

    ensure_sb()

    if SB_DIR.is_symlink():
        fail("sing-box 配置目录异常")

    SB_DIR.mkdir(
        mode=0o755,
        parents=True,
        exist_ok=True
    )

    config = render_config(candidate)

    content = json.dumps(
        config,
        indent=2,
        ensure_ascii=False
    ) + "\n"

    old_config = backup_file(CONFIG)
    old_data = backup_file(DATA)

    was_active = active("sing-box")
    was_enabled = enabled("sing-box")

    has_nodes = bool(
        candidate["ss"] or candidate["reality"]
    )

    print("正在检查 sing-box 配置……")

    with tempfile.TemporaryDirectory(
        dir=str(BASE)
    ) as temporary:

        test_config = Path(temporary) / "config.json"

        atomic_write(test_config, content)

        run(
            "sing-box",
            "check",
            "-c",
            test_config
        )

    try:
        gid = sb_group()

        atomic_write(
            CONFIG,
            content,
            0o640 if gid else 0o600,
            gid
        )

        if has_nodes:
            run("systemctl", "enable", "sing-box")
            run("systemctl", "restart", "sing-box")

            time.sleep(1.5)

            if not active("sing-box"):
                fail("sing-box 服务启动失败")

        else:
            print("当前已无节点，正在停止 sing-box")

            run("systemctl", "stop", "sing-box")

            if active("sing-box"):
                fail("sing-box 服务停止失败")

        save_data(candidate)

        saved = load_data()

        if saved != candidate:
            fail("数据库写入结果与预期不一致")

        actual = json.loads(
            CONFIG.read_text(encoding="utf-8")
        )

        if actual != config:
            fail("sing-box 配置写入结果与预期不一致")

    except BaseException:
        print("操作失败，正在恢复原配置……")

        try:
            restore_file(CONFIG, old_config)
            restore_file(DATA, old_data)

            if was_enabled:
                run(
                    "systemctl",
                    "enable",
                    "sing-box",
                    check=False
                )
            else:
                run(
                    "systemctl",
                    "disable",
                    "sing-box",
                    check=False
                )

            if was_active:
                result = run(
                    "systemctl",
                    "restart",
                    "sing-box",
                    check=False
                )
            else:
                result = run(
                    "systemctl",
                    "stop",
                    "sing-box",
                    check=False
                )

            if result.returncode != 0:
                print("警告：原服务状态恢复失败，请检查日志")
            else:
                print("原配置已恢复")

        except Exception as exc:
            print("自动恢复失败：", exc)
            print("请检查历史备份")

        raise

    try:
        clear_exports()
    except OSError as exc:
        print("警告：旧导出文件清理失败：", exc)

    print("节点配置已保存")


# ==========================================================
# Shadowsocks 加密方式及密码
# ==========================================================

def choose_method():
    title("选择 Shadowsocks 加密方式")

    for index, method in enumerate(METHODS, 1):
        print(f"{index}) {method}")

    print("0) 取消")

    choice = input("请选择 [1]: ").strip() or "1"

    if choice == "0":
        return None

    if choice not in ["1", "2", "3", "4", "5"]:
        fail("无效加密方式")

    return METHODS[int(choice) - 1]


def generate_password(method):
    if method in KEY_LENGTHS:
        return base64.b64encode(
            secrets.token_bytes(KEY_LENGTHS[method])
        ).decode("ascii")

    if method not in METHODS:
        fail("不支持的加密方式")

    return secrets.token_hex(24)


def validate_2022_password(method, password):
    length = KEY_LENGTHS.get(method)

    if length is None:
        fail("不是支持的 SS 2022 加密方式")

    try:
        decoded = base64.b64decode(
            password,
            validate=True
        )
    except (ValueError, binascii.Error):
        fail("不是有效的标准 Base64 密钥")

    if len(decoded) != length:
        fail(
            f"Base64 解码后的密钥必须为 {length} 字节"
        )

    canonical = base64.b64encode(
        decoded
    ).decode("ascii")

    if canonical != password:
        fail("Base64 密钥格式不规范")


def read_hidden_password(prompt):
    try:
        with warnings.catch_warnings():
            warnings.simplefilter(
                "error",
                getpass.GetPassWarning
            )

            return getpass.getpass(prompt)

    except getpass.GetPassWarning:
        fail(
            "当前终端无法隐藏密码输入，"
            "请使用交互式终端操作"
        )


def custom_password(method):
    title("Shadowsocks 自定义密码")

    if method not in METHODS:
        fail("不支持的加密方式")

    print("当前加密方式：", method)
    print("密码输入过程中不会显示字符")
    print("直接回车取消操作")
    print()

    if method in KEY_LENGTHS:
        length = KEY_LENGTHS[method]

        print("当前使用 Shadowsocks 2022")
        print("必须输入有效的标准 Base64 随机密钥")
        print(f"解码后必须为 {length} 字节")
        print("不能直接使用普通字符串密码")

    else:
        print("支持自定义字符串密码")
        print("密码长度：12～256 个字符")
        print("不允许首尾空格或控制字符")
        print("建议使用高强度随机密码")

    print("-" * 48)

    while True:
        password = read_hidden_password(
            "请输入新密码: "
        )

        if not password:
            print("已取消密码设置")
            return None

        if method in KEY_LENGTHS:
            try:
                validate_2022_password(
                    method,
                    password
                )
            except SkyError as exc:
                print("密码格式错误：", exc)
                continue

        else:
            if len(password) < 12:
                print("密码不能少于 12 个字符")
                continue

            if len(password) > 256:
                print("密码不能超过 256 个字符")
                continue

            if password != password.strip():
                print("密码首尾不能包含空格")
                continue

            if not password.isprintable():
                print("密码不能包含控制字符")
                continue

        confirm = read_hidden_password(
            "请再次输入新密码: "
        )

        if not confirm:
            print("已取消密码设置")
            return None

        if password != confirm:
            print("两次密码输入不一致，请重新输入")
            continue

        print("密码格式检查通过")

        return password


def choose_password(method):
    title("选择密码设置方式")

    print("1) 自动生成随机密码（推荐）")
    print("2) 自定义密码")
    print("0) 取消")

    choice = input("请选择 [1]: ").strip() or "1"

    if choice == "0":
        return None

    if choice == "1":
        return generate_password(method)

    if choice == "2":
        return custom_password(method)

    fail("无效选择")


def generate_keys():
    text = output(
        "sing-box",
        "generate",
        "reality-keypair"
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
            "git",
            "clone",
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
            fail("网站根目录不能为符号链接")

        for item in src.rglob("*"):
            if item.is_symlink():
                fail("网站仓库包含符号链接，拒绝部署")

        shutil.copytree(
            src,
            new,
            ignore=shutil.ignore_patterns(
                ".git",
                ".gitignore",
                ".github",
                ".env",
                ".env.*",
                "*.pem",
                "*.key",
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
    if NGINX_CONF.is_symlink():
        fail("Nginx 配置不能为符号链接")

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
                "systemctl",
                "reload",
                "nginx",
                check=False
            )

        raise


def prepare_acme():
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
            "--noproxy",
            "*",
            "-fsS",
            "--max-time",
            "10",
            "--resolve",
            f"{domain}:80:127.0.0.1",
            f"http://{domain}/.well-known/acme-challenge/{token}"
        )

        if result != token:
            fail("ACME 本地目录验证失败")

    finally:
        remove_file(path)

    print("ACME 本地访问测试通过")


def check_https(domain=None):
    if not domain:
        domain = domain_of(load_data())

    if not valid_domain(domain):
        fail("请先部署网站")

    run(
        "curl",
        "--noproxy",
        "*",
        "-fsS",
        "--max-time",
        "12",
        "--resolve",
        f"{domain}:8443:127.0.0.1",
        f"https://{domain}:8443/",
        "-o",
        "/dev/null"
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
    if HOOK.is_symlink():
        fail("证书部署钩子不能为符号链接")

    if HOOK.exists():
        old = HOOK.read_text()

        if "# Managed by SkyBox v2" not in old:
            fail("发现非本版本的证书部署钩子")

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
        "--webroot-path",
        str(ACME),
        "--preferred-challenges",
        "http",
        "--cert-name",
        domain,
        "--non-interactive",
        "--agree-tos",
        "--keep-until-expiring",
        "-d",
        domain,
    ]

    if email:
        if "@" not in email:
            fail("邮箱格式错误")

        args.extend(["--email", email])
    else:
        args.append("--register-unsafely-without-email")

    run(*args)

    for filename in ["fullchain.pem", "privkey.pem"]:
        if not (LE / domain / filename).is_file():
            fail(f"未找到证书文件：{filename}")


def site_install():
    data = load_data()

    if domain_of(data):
        fail("网站已经部署，请使用更新网站功能")

    if PENDING.is_symlink():
        fail("部署状态文件异常")

    pending = (
        PENDING.read_text().strip()
        if PENDING.exists()
        else ""
    )

    domain = input(
        f"输入域名 [{pending}]: "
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
            pending
            and NGINX_CONF.is_file()
            and not NGINX_CONF.is_symlink()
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
        print("已取消部署")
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

    clear_exports()

    title("网站部署成功")

    print("域名：", domain)
    print("Web 服务：Nginx")
    print("HTTPS：127.0.0.1:8443")
    print("证书验证：Webroot")
    print("自动续签：已启用")
    print("建议立即执行模拟续签测试")


def managed_domain():
    data = load_data()
    domain = domain_of(data)

    if not valid_domain(domain):
        fail("尚未部署网站")

    if data["website"].get("engine") != "nginx":
        fail("当前网站不是本项目管理的 Nginx 网站")

    if not SITE_MARK.is_file() or SITE_MARK.is_symlink():
        fail("缺少有效的网站管理标记")

    if SITE_MARK.read_text().strip() != domain:
        fail("网站管理标记与域名不一致")

    return domain


# ==========================================================
# 证书管理
# ==========================================================

def certificate_info():
    domain = managed_domain()

    cert = LE / domain / "fullchain.pem"

    if not cert.exists():
        fail("证书文件不存在")

    title("网站和证书信息")

    print("域名：", domain)
    print("网站引擎：Nginx")
    print("网站目录：", SITE)
    print("证书目录：", LE / domain)

    run(
        "openssl",
        "x509",
        "-in",
        cert,
        "-noout",
        "-subject",
        "-issuer",
        "-startdate",
        "-enddate"
    )

    end = output(
        "openssl",
        "x509",
        "-in",
        cert,
        "-noout",
        "-enddate"
    ).split("=", 1)[1]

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
        "certbot",
        "renew",
        "--cert-name",
        domain,
        "--dry-run",
        "--non-interactive"
    )

    print("证书模拟续签成功")


def manual_renewal():
    domain = managed_domain()

    print("检查证书是否需要续签……")

    run(
        "certbot",
        "renew",
        "--cert-name",
        domain,
        "--non-interactive"
    )

    check_https(domain)

    print("证书续签检查完成")


def renewal_status():
    title("自动续签状态")

    run(
        "systemctl",
        "status",
        "certbot.timer",
        "--no-pager",
        check=False
    )

    run(
        "systemctl",
        "list-timers",
        "certbot.timer",
        "--all",
        "--no-pager",
        check=False
    )

    print()
    print("证书部署钩子：", HOOK)

    print(
        "钩子状态：",
        "正常"
        if HOOK.is_file()
        and not HOOK.is_symlink()
        and os.access(HOOK, os.X_OK)
        else "不存在或不可执行"
    )


def update_managed_site():
    domain = managed_domain()

    site_update()

    check_https(domain)


def reload_managed_nginx():
    domain = managed_domain()

    reload_nginx()

    check_https(domain)


# ==========================================================
# 节点创建
# ==========================================================

def new_node_id(kind, data):
    existing = {
        n["id"]
        for n in data["ss"] + data["reality"]
    }

    for _ in range(100):
        node_id = kind + "-" + secrets.token_hex(4)

        if node_id not in existing:
            return node_id

    fail("无法生成唯一节点 ID")


def new_ss():
    data = load_data()

    port = choose_port("ss", data)

    if port is None:
        print("已取消新增节点")
        return

    method = choose_method()

    if method is None:
        print("已取消新增节点")
        return

    password = choose_password(method)

    if password is None:
        print("已取消新增节点")
        return

    node = {
        "id": new_node_id("ss", data),
        "port": port,
        "method": method,
        "password": password
    }

    data["ss"].append(node)

    commit_data(data)

    title("Shadowsocks 节点创建成功")

    print("节点 ID：", node["id"])
    print("节点端口：", node["port"])
    print("加密方式：", node["method"])

    if ask("是否显示分享链接及二维码？"):
        show_one("ss", node)


def new_reality():
    domain = managed_domain()

    check_https(domain)

    ensure_sb()

    data = load_data()

    port = choose_port("reality", data)

    if port is None:
        print("已取消新增节点")
        return

    private, public = generate_keys()

    node = {
        "id": new_node_id("reality", data),
        "port": port,
        "uuid": str(uuid.uuid4()),
        "private_key": private,
        "public_key": public,
        "sid": secrets.token_hex(8),
        "sni": domain
    }

    data["reality"].append(node)

    commit_data(data)

    title("VLESS-REALITY 节点创建成功")

    print("节点 ID：", node["id"])
    print("节点端口：", node["port"])

    if ask("是否显示分享链接及二维码？"):
        show_one("reality", node)


# ==========================================================
# 节点列表及节点选择
# ==========================================================

def list_nodes(kind=None, data=None):
    if data is None:
        data = load_data()

    title("已安装节点")

    print(
        f"{'序号':<6}"
        f"{'节点 ID':<22}"
        f"{'类型':<12}"
        f"{'端口':<10}"
        f"加密方式 / SNI"
    )

    print("-" * 78)

    found = False

    for group in ["ss", "reality"]:
        if kind and group != kind:
            continue

        for index, n in enumerate(data[group], 1):
            found = True

            detail = (
                n["method"]
                if group == "ss"
                else n["sni"]
            )

            print(
                f"{index:<8}"
                f"{n['id']:<24}"
                f"{group.upper():<14}"
                f"{n['port']:<12}"
                f"{detail}"
            )

    if not found:
        print("暂无节点")

    print("-" * 78)

    if kind:
        print("节点总数：", len(data[kind]))
    else:
        print("SS 节点：", len(data["ss"]))
        print("REALITY 节点：", len(data["reality"]))

    return found


def select_node(kind, data):
    if kind not in ("ss", "reality"):
        fail("节点类型不正确")

    nodes = data[kind]

    name = (
        "Shadowsocks"
        if kind == "ss"
        else "VLESS-REALITY"
    )

    if not nodes:
        fail(f"当前没有可操作的 {name} 节点")

    list_nodes(kind, data)

    print("支持输入节点序号或完整节点 ID")
    print("输入 0 返回上一级菜单")

    while True:
        value = input(
            "请选择节点: "
        ).strip()

        if value == "0":
            return None

        if not value:
            print("请输入节点序号或节点 ID")
            continue

        for node in nodes:
            if node["id"] == value:
                return node

        if re.fullmatch(r"[0-9]{1,9}", value):
            index = int(value)

            if 1 <= index <= len(nodes):
                return nodes[index - 1]

        print("节点不存在，请重新选择")


# ==========================================================
# 分享链接及二维码
# ==========================================================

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
                quote(method, safe="")
                + ":"
                + quote(password, safe="")
            )
        else:
            raw = f"{method}:{password}".encode("utf-8")

            user = base64.urlsafe_b64encode(
                raw
            ).decode("ascii").rstrip("=")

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

    print("节点 ID：", node["id"])
    print("服务器：", host)
    print("端口：", node["port"])

    if kind == "ss":
        print("加密方式：", node["method"])

    print()
    print(link)

    print()
    print("节点二维码：")

    if shutil.which("qrencode"):
        result = run(
            "qrencode",
            "-t",
            "ANSIUTF8",
            stdin_text=link,
            check=False
        )

        if result.returncode != 0:
            print("二维码生成失败，请使用分享链接")

    print()
    print("分享链接包含节点凭据，请妥善保管")


def show_all():
    data = load_data()

    if not list_nodes(data=data):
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


# ==========================================================
# 单个节点删除
# v2.2 两个菜单入口统一调用
# ==========================================================

def delete_one_node(kind):
    if kind not in ("ss", "reality"):
        fail("节点类型不正确")

    data = load_data()

    node = select_node(kind, data)

    if node is None:
        print("已取消删除")
        return

    require_managed_sb()

    name = (
        "Shadowsocks"
        if kind == "ss"
        else "VLESS-REALITY"
    )

    node_id = node["id"]
    port = node["port"]

    title("确认删除指定节点")

    print("节点类型：", name)
    print("节点 ID：", node_id)
    print("节点端口：", port)

    if kind == "ss":
        print("加密方式：", node["method"])
    else:
        print("SNI 域名：", node["sni"])

    print("-" * 48)
    print("仅删除以上指定节点")
    print("其他节点保持不变")
    print("网站和证书保持不变")
    print("删除前将自动备份配置")

    if not ask("确认删除该节点？"):
        print("已取消删除")
        return

    matches = [
        item
        for item in data[kind]
        if item["id"] == node_id
    ]

    if len(matches) != 1:
        fail("节点 ID 重复或不存在，已停止删除")

    current_config = json.loads(
        CONFIG.read_text(encoding="utf-8")
    )

    if current_config != render_config(data):
        fail(
            "当前 sing-box 配置与数据库不一致，"
            "为避免误删其他配置，已停止删除"
        )

    print("正在备份当前配置……")

    directory = backup_config()

    candidate = copy.deepcopy(data)

    candidate[kind] = [
        item
        for item in candidate[kind]
        if item["id"] != node_id
    ]

    if len(candidate[kind]) != len(data[kind]) - 1:
        fail("删除数量异常，已停止操作")

    print("正在提交新的节点配置……")

    commit_data(candidate)

    print("正在检查删除结果……")

    updated = load_data()

    if any(
        item["id"] == node_id
        for item in updated[kind]
    ):
        fail("节点仍存在于数据库，请检查配置")

    if updated != candidate:
        fail("数据库保存结果与预期不一致")

    actual_config = json.loads(
        CONFIG.read_text(encoding="utf-8")
    )

    if actual_config != render_config(candidate):
        fail("sing-box 配置与数据库不一致")

    title("节点删除成功")

    print("已删除节点：", node_id)
    print("原节点端口：", port)
    print("剩余 SS 节点：", len(updated["ss"]))
    print("剩余 REALITY 节点：", len(updated["reality"]))
    print("配置备份：", directory)

    if not updated["ss"] and not updated["reality"]:
        print("当前已无节点，sing-box 服务已停止")
    else:
        print("其他节点配置已保留")


# ==========================================================
# 节点修改
# ==========================================================

def modify_node(kind, action):
    if action == "delete":
        delete_one_node(kind)
        return

    data = load_data()

    node = select_node(kind, data)

    if node is None:
        print("已取消操作")
        return

    if action == "show":
        show_one(kind, node)
        return

    if action == "port":
        port = choose_port(kind, data)

        if port is None:
            print("已取消修改端口")
            return

        node["port"] = port

    elif action == "cipher":
        if kind != "ss":
            fail("仅 Shadowsocks 支持修改加密方式")

        method = choose_method()

        if method is None:
            print("已取消修改")
            return

        if method == node["method"]:
            print("加密方式没有发生变化")
            return

        print("原加密方式：", node["method"])
        print("新加密方式：", method)
        print("修改加密方式后需要重新设置密码")

        password = choose_password(method)

        if password is None:
            print("已取消修改")
            return

        if not ask("确认修改加密方式及密码？"):
            print("已取消修改")
            return

        node["method"] = method
        node["password"] = password

    elif action == "password":
        if kind != "ss":
            fail("仅 Shadowsocks 支持修改密码")

        print("节点 ID：", node["id"])
        print("加密方式：", node["method"])

        if not ask("重新生成随机密码后旧链接将失效，确认？"):
            print("已取消修改密码")
            return

        node["password"] = generate_password(
            node["method"]
        )

    elif action == "custom_password":
        if kind != "ss":
            fail("仅 Shadowsocks 支持自定义密码")

        print("节点 ID：", node["id"])
        print("节点端口：", node["port"])

        password = custom_password(
            node["method"]
        )

        if password is None:
            return

        if password == node["password"]:
            print("新密码与原密码相同，无需修改")
            return

        print()
        print("即将修改节点密码")
        print("节点 ID：", node["id"])
        print("节点端口：", node["port"])
        print("加密方式：", node["method"])
        print("修改后原分享链接将失效")

        if not ask("确认使用自定义密码？"):
            print("已取消修改密码")
            return

        node["password"] = password

    elif action == "uuid":
        if not ask("重新生成 UUID 后旧链接失效，确认？"):
            print("已取消操作")
            return

        node["uuid"] = str(uuid.uuid4())

    elif action == "keys":
        if not ask("重新生成密钥对后旧链接失效，确认？"):
            print("已取消操作")
            return

        private, public = generate_keys()

        node["private_key"] = private
        node["public_key"] = public

    elif action == "sid":
        if not ask("重新生成 Short ID 后旧链接失效，确认？"):
            print("已取消操作")
            return

        node["sid"] = secrets.token_hex(8)

    elif action == "sni":
        domain = managed_domain()

        sni = input(
            "输入新 SNI 域名: "
        ).strip().lower()

        if not valid_domain(sni):
            fail("域名不合法")

        cert = LE / domain / "fullchain.pem"

        result = output(
            "openssl",
            "x509",
            "-in",
            cert,
            "-noout",
            "-checkhost",
            sni
        )

        if "does match certificate" not in result:
            fail("新 SNI 与证书不匹配")

        check_https(sni)

        node["sni"] = sni

    else:
        fail("不支持的操作")

    print("正在保存节点配置……")

    commit_data(data)

    messages = {
        "custom_password": "自定义密码修改成功",
        "password": "随机密码生成成功",
        "cipher": "加密方式修改成功",
        "port": "节点端口修改成功",
        "uuid": "UUID 修改成功",
        "keys": "密钥对重新生成成功",
        "sid": "Short ID 重新生成成功",
        "sni": "SNI 修改成功",
    }

    print(messages.get(action, "节点修改成功"))

    if ask("是否显示更新后的分享链接？"):
        show_one(kind, node)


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
    print("0) 返回")

    choice = input("请选择: ").strip()

    if choice == "0":
        return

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

    list_nodes(data=data)

    ports = {80, 443, 8443}

    ports.update(
        n["port"]
        for n in data["ss"] + data["reality"]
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
        "-u",
        "sing-box",
        "-u",
        "nginx",
        "-u",
        "certbot.service",
        "--no-pager",
        "-n",
        "100",
        check=False
    )


def restart_services():
    data = load_data()

    if SITE_MARK.exists():
        managed_domain()
        reload_nginx()
        print("Nginx 已重新加载")

    if (
        SB_MARK.exists()
        and CONFIG.exists()
        and (data["ss"] or data["reality"])
    ):
        require_managed_sb()

        run(
            "sing-box",
            "check",
            "-c",
            CONFIG
        )

        run("systemctl", "restart", "sing-box")

        time.sleep(1.5)

        if not active("sing-box"):
            fail("sing-box 重启失败")

        print("sing-box 已重新启动")

    status()


# ==========================================================
# 备份与恢复
# ==========================================================

def backup_root():
    if BACKUPS.is_symlink():
        fail("备份目录不能是符号链接")

    BACKUPS.mkdir(
        mode=0o700,
        parents=True,
        exist_ok=True
    )

    if BACKUPS.stat().st_uid != 0:
        fail("备份目录必须属于 root")

    os.chmod(BACKUPS, 0o700)


def new_backup_dir():
    backup_root()

    stamp = datetime.datetime.now().strftime(
        "%Y%m%d-%H%M%S"
    )

    directory = BACKUPS / (
        stamp + "-" + secrets.token_hex(3)
    )

    directory.mkdir(mode=0o700)

    return directory


def backup_config():
    directory = new_backup_dir()

    for path in [
        DATA,
        CONFIG,
        NGINX_CONF,
        HOOK,
        SITE_MARK
    ]:
        if path.is_symlink():
            fail(f"拒绝备份符号链接：{path}")

        if path.is_file():
            target = directory / path.name

            shutil.copyfile(path, target)

            os.chmod(target, 0o600)

    print("配置备份完成：", directory)
    print("备份包含节点凭据，请勿公开")
    print("不包含证书账户和网站资源")

    return directory


def backup_list():
    backup_root()

    return sorted(
        [
            p
            for p in BACKUPS.iterdir()
            if p.is_dir()
            and not p.is_symlink()
            and p.stat().st_uid == 0
            and re.fullmatch(
                r"\d{8}-\d{6}-[a-f0-9]{6}",
                p.name
            )
        ],
        reverse=True
    )


def show_backup_list():
    items = backup_list()

    if not items:
        print("暂无备份")
        return

    for index, item in enumerate(items, 1):
        print(f"{index}) {item}")


def select_backup():
    items = backup_list()

    if not items:
        fail("暂无备份")

    for i, path in enumerate(items, 1):
        print(f"{i}) {path.name}")

    value = input("选择备份编号，0 返回: ").strip()

    if value == "0":
        return None

    if not re.fullmatch(r"[0-9]{1,9}", value):
        fail("编号无效")

    index = int(value)

    if not 1 <= index <= len(items):
        fail("编号无效")

    return items[index - 1]


def restore_nodes():
    title("恢复节点配置")

    directory = select_backup()

    if directory is None:
        return

    path = directory / "nodes.json"

    if not path.is_file() or path.is_symlink():
        fail("此备份没有有效节点数据库")

    if path.stat().st_uid != 0:
        fail("备份文件必须属于 root")

    saved = json.loads(
        path.read_text(encoding="utf-8")
    )

    if not isinstance(saved, dict):
        fail("备份格式不正确")

    validate_nodes(saved)

    current = load_data()

    if saved["reality"]:
        domain = managed_domain()

        if domain_of(saved) != domain:
            fail("备份网站域名与当前网站不一致")

        check_https(domain)

    candidate = copy.deepcopy(current)

    candidate["ss"] = saved["ss"]
    candidate["reality"] = saved["reality"]

    validate_nodes(candidate)

    print("即将恢复 SS 数量：", len(saved["ss"]))
    print("即将恢复 REALITY 数量：", len(saved["reality"]))
    print("当前网站配置不会被覆盖")

    if not ask("确认覆盖现有节点配置？"):
        print("已取消恢复")
        return

    backup_config()

    commit_data(candidate)

    print("节点恢复完成")


def delete_backup():
    directory = select_backup()

    if directory is None:
        return

    if (directory / "website").exists():
        fail("包含网站资源的备份请手动检查后删除")

    if (directory / "acme").exists():
        fail("包含 ACME 资源的备份请手动检查后删除")

    if (directory / "previous.deb").exists():
        fail("包含回滚安装包，请手动检查后删除")

    print("即将删除：", directory)

    if input("输入 DELETE 确认: ").strip() != "DELETE":
        print("已取消")
        return

    shutil.rmtree(directory)

    print("备份已删除")


# ==========================================================
# sing-box 更新管理
# ==========================================================

def sb_version():
    require_managed_sb()

    return output(
        "dpkg-query",
        "-W",
        "-f=${Version}",
        "sing-box"
    )


def sb_versions():
    current = sb_version()

    print("正在刷新 APT 软件包信息……")

    run("apt-get", "update")

    env = os.environ.copy()
    env["LC_ALL"] = "C"

    result = run(
        "apt-cache",
        "policy",
        "sing-box",
        env=env,
        capture=True
    )

    match = re.search(
        r"^\s*Candidate:\s*(\S+)",
        result.stdout,
        re.M
    )

    if not match or match.group(1) == "(none)":
        fail("没有找到可用的 sing-box 软件包")

    candidate = match.group(1)

    print("当前版本：", current)
    print("候选版本：", candidate)

    return current, candidate


def newer_version(candidate, current):
    return run(
        "dpkg",
        "--compare-versions",
        candidate,
        "gt",
        current,
        check=False
    ).returncode == 0


def check_sb_update():
    title("检查 sing-box 更新")

    current, candidate = sb_versions()

    if newer_version(candidate, current):
        print("发现可用更新")
    else:
        print("当前没有可用更新")


def validate_deb(path, version=None):
    if path.is_symlink() or not path.is_file():
        fail("安装包不存在或路径异常")

    package = output(
        "dpkg-deb",
        "-f",
        path,
        "Package"
    )

    actual = output(
        "dpkg-deb",
        "-f",
        path,
        "Version"
    )

    arch = output(
        "dpkg-deb",
        "-f",
        path,
        "Architecture"
    )

    if package != "sing-box":
        fail("安装包名称不匹配")

    if version is not None and actual != version:
        fail("安装包版本不匹配")

    if arch != output("dpkg", "--print-architecture"):
        fail("安装包架构不匹配")

    return actual


def download_deb(version, target):
    with tempfile.TemporaryDirectory() as tmp:
        run(
            "apt-get",
            "download",
            "sing-box=" + version,
            cwd=tmp
        )

        files = list(Path(tmp).glob("*.deb"))

        if len(files) != 1:
            fail("安装包下载异常")

        validate_deb(files[0], version)

        shutil.copyfile(files[0], target)

        os.chmod(target, 0o600)


def check_deb_config(package):
    with tempfile.TemporaryDirectory(
        dir=str(BASE)
    ) as tmp:

        run(
            "dpkg-deb",
            "-x",
            package,
            tmp
        )

        binaries = [
            p
            for p in Path(tmp).rglob("sing-box")
            if p.is_file()
            and not p.is_symlink()
            and os.access(p, os.X_OK)
        ]

        if len(binaries) != 1:
            fail("无法识别安装包中的 sing-box 程序")

        print("正在检查新版本配置兼容性……")

        run(
            binaries[0],
            "check",
            "-c",
            CONFIG
        )

    print("配置兼容性检查通过")


def apply_sb_package(package, version, old_config, was_active):
    validate_deb(package, version)

    env = os.environ.copy()
    env["DEBIAN_FRONTEND"] = "noninteractive"

    run(
        "apt-get",
        "-y",
        "--no-remove",
        "--allow-downgrades",
        "-o",
        "Dpkg::Options::=--force-confold",
        "install",
        str(package.resolve()),
        env=env
    )

    restore_file(CONFIG, old_config)

    run("systemctl", "daemon-reload")

    if sb_version() != version:
        fail("安装后的软件包版本不正确")

    run("sing-box", "check", "-c", CONFIG)

    if was_active:
        run("systemctl", "restart", "sing-box")

        time.sleep(2)

        if not active("sing-box"):
            fail("sing-box 启动失败")

    else:
        run("systemctl", "stop", "sing-box")


def change_sb_version(target, version):
    current = sb_version()

    validate_deb(target, version)

    check_deb_config(target)

    directory = backup_config()

    previous = directory / "previous.deb"

    print("正在备份当前版本安装包……")

    try:
        download_deb(current, previous)

    except Exception as exc:
        fail(
            "无法获取当前版本安装包，"
            f"为保证能够回滚，本次更新已取消：{exc}"
        )

    old_config = backup_file(CONFIG)
    was_active = active("sing-box")

    try:
        apply_sb_package(
            target,
            version,
            old_config,
            was_active
        )

    except BaseException:
        print("版本切换失败，正在尝试自动回滚……")

        try:
            apply_sb_package(
                previous,
                current,
                old_config,
                was_active
            )

            print("已恢复原版本：", current)

        except BaseException as exc:
            print("自动回滚失败：", exc)
            print("请手动检查系统服务")
            print("备份目录：", directory)

        raise

    atomic_write(
        directory / "upgraded-to",
        version + "\n"
    )

    print("版本切换成功")
    print("原版本：", current)
    print("现版本：", version)
    print("原配置和节点凭据已保留")


def update_sb():
    title("更新 sing-box")

    current, candidate = sb_versions()

    if not newer_version(candidate, current):
        print("当前没有可用更新")
        return

    if re.search(
        r"(alpha|beta|rc|dev|nightly)",
        candidate,
        re.I
    ):
        fail("检测到非稳定版本，拒绝自动更新")

    print("更新期间节点可能短暂中断")

    if not ask("确认更新 sing-box？"):
        return

    with tempfile.TemporaryDirectory(
        dir=str(BASE)
    ) as tmp:

        target = Path(tmp) / "new.deb"

        download_deb(candidate, target)

        change_sb_version(target, candidate)


def rollback_sb():
    title("回退 sing-box 版本")

    current = sb_version()

    for directory in backup_list():
        previous = directory / "previous.deb"
        marker = directory / "upgraded-to"

        if not previous.is_file() or previous.is_symlink():
            continue

        if not marker.is_file() or marker.is_symlink():
            continue

        if marker.read_text().strip() != current:
            continue

        version = validate_deb(previous)

        if not newer_version(current, version):
            continue

        print("当前版本：", current)
        print("回退版本：", version)
        print("备份目录：", directory)

        if not ask("确认回退 sing-box？"):
            return

        change_sb_version(previous, version)

        return

    fail("没有找到适用于当前版本的回滚安装包")


# ==========================================================
# 管理脚本更新及快捷命令
# ==========================================================

def validate_manager_script(path):
    if path.is_symlink() or not path.is_file():
        fail("脚本路径不存在或异常")

    content = path.read_text(encoding="utf-8")

    if "# SKYBOX-NGINX-V2" not in content:
        fail("不是 SkyBox Nginx 管理脚本")

    run("bash", "-n", path)

    marker = "3<<'SKYBOX_PYTHON'\n"

    if marker not in content:
        fail("脚本结构不正确")

    body = content.split(marker, 1)[1]

    if not body.rstrip().endswith("SKYBOX_PYTHON"):
        fail("脚本内容不完整")

    body = body.rstrip().rsplit(
        "\nSKYBOX_PYTHON",
        1
    )[0]

    try:
        compile(body, str(path), "exec")

    except SyntaxError as exc:
        fail(f"Python 语法错误：{exc}")

    match = re.search(
        r'^VERSION = "([^"]+)"',
        body,
        re.M
    )

    if not match:
        fail("无法识别脚本版本")

    return content, match.group(1)


def install_shortcuts():
    if not SELF.is_file():
        return

    text = SELF.read_text(encoding="utf-8")

    if "# SKYBOX-NGINX-V2" not in text:
        return

    for name in ["sk", "skybox"]:
        target = Path("/usr/local/bin") / name

        if target.is_symlink():
            print("跳过已有符号链接：", target)
            continue

        if target.exists():
            try:
                old = target.read_text(encoding="utf-8")
            except Exception:
                print("跳过非文本快捷命令：", target)
                continue

            is_legacy = (
                "BASE=/etc/skybox" in old
                and "SkyBox 节点管理" in old
            )

            if (
                "# SKYBOX-NGINX-V2" not in old
                and not is_legacy
            ):
                print("跳过其他程序的快捷命令：", target)
                continue

            if old == text:
                continue

        atomic_write(target, text, 0o700)


def update_manager():
    title("更新 SkyBox 管理脚本")

    print("此操作仅更新 sk 和 skybox 快捷命令")
    print("不修改节点、网站和证书")

    value = input("输入新版脚本的本机路径: ").strip()

    if not value:
        return

    path = Path(value).expanduser()

    content, new_version = validate_manager_script(path)

    print("当前版本：", VERSION)
    print("文件版本：", new_version)
    print("请确认文件来源可信，语法检查不代表安全审计")

    if not ask("确认更新管理脚本？"):
        return

    targets = [
        Path("/usr/local/bin/sk"),
        Path("/usr/local/bin/skybox")
    ]

    for target in targets:
        if target.is_symlink():
            fail(f"快捷命令为符号链接：{target}")

        if target.exists():
            if "# SKYBOX-NGINX-V2" not in target.read_text():
                fail(f"发现其他程序：{target}")

    old = {
        target: backup_file(target)
        for target in targets
    }

    try:
        for target in targets:
            atomic_write(target, content, 0o700)

    except BaseException:
        for target in targets:
            restore_file(target, old[target])

        raise

    print("管理脚本已更新，请重新运行 sk")

    sys.exit(0)


# ==========================================================
# 删除与卸载
# ==========================================================

def confirm_delete(message):
    print()
    print(message)

    if input("输入 DELETE 确认: ").strip() != "DELETE":
        print("操作已取消")
        return False

    return True


def delete_nodes(kind=None):
    data = load_data()

    if kind == "ss":
        count = len(data["ss"])

        message = (
            f"删除全部 {count} 个 SS 节点，"
            "保留 REALITY 和网站"
        )

    elif kind == "reality":
        count = len(data["reality"])

        message = (
            f"删除全部 {count} 个 REALITY 节点，"
            "保留 SS 和网站"
        )

    elif kind is None:
        count = len(data["ss"]) + len(data["reality"])

        message = (
            f"删除全部 {count} 个节点，"
            "保留网站和 sing-box"
        )

    else:
        fail("节点类型不正确")

    if count == 0:
        print("没有需要删除的节点")
        return

    require_managed_sb()

    if json.loads(CONFIG.read_text()) != render_config(data):
        fail("sing-box 配置与数据库不一致，拒绝覆盖")

    if not confirm_delete(message):
        return

    backup_config()

    candidate = copy.deepcopy(data)

    if kind is None:
        candidate["ss"] = []
        candidate["reality"] = []
    else:
        candidate[kind] = []

    commit_data(candidate)

    print("指定范围的节点已删除")


def archive_site(directory):
    if SITE.is_symlink():
        fail("网站目录不能是符号链接")

    if not SITE.is_dir():
        fail("网站目录不存在")

    destination = directory / "website"

    if SITE.stat().st_dev != directory.stat().st_dev:
        fail("网站和备份目录不在同一文件系统，请手动备份")

    os.rename(SITE, destination)

    print("原网站文件已移至：", destination)

    return destination


def remove_site_code():
    domain = managed_domain()

    print("域名：", domain)
    print("网站目录：", SITE)
    print("原网站文件移至备份目录")
    print("保留 Nginx、证书及全部节点")
    print("网站将替换为简单的静态页面")

    if not confirm_delete("确认移除网站代码？"):
        return

    directory = backup_config()

    saved = archive_site(directory)

    try:
        SITE.mkdir(mode=0o755)

        atomic_write(
            SITE / "index.html",
            "<!doctype html><html><head>"
            "<meta charset='utf-8'>"
            "<title>OK</title></head>"
            "<body>OK</body></html>\n",
            0o644
        )

        check_https(domain)

    except BaseException:
        if SITE.is_dir() and not SITE.is_symlink():
            remove_file(SITE / "index.html")
            SITE.rmdir()

        os.rename(saved, SITE)

        raise

    print("网站代码已移除，HTTPS 服务已保留")


def website_preflight(domain):
    if SITE.is_symlink() or ACME.is_symlink():
        fail("网站目录异常")

    if NGINX_CONF.is_symlink() or HOOK.is_symlink():
        fail("项目配置不能是符号链接")

    if not NGINX_CONF.is_file():
        fail("网站 Nginx 配置不存在")

    if NGINX_CONF.read_text() != nginx_config(domain, True):
        fail("网站 Nginx 配置已修改，请手动检查")

    if HOOK.exists():
        hook_text = HOOK.read_text()

        if (
            "# Managed by SkyBox v2" not in hook_text
            or str(LE / domain) not in hook_text
        ):
            fail("证书钩子不属于当前网站")

    renewal = (
        Path("/etc/letsencrypt/renewal")
        / (domain + ".conf")
    )

    if renewal.exists():
        if renewal.is_symlink():
            fail("证书续签配置异常")

        if str(ACME) not in renewal.read_text():
            fail("证书验证目录不属于本项目")

    if (LE / domain).exists():
        if not shutil.which("certbot"):
            fail("未找到 Certbot")

    backup_root()

    for path in [SITE, ACME]:
        if path.exists():
            if not path.is_dir():
                fail(f"目录异常：{path}")

            if path.stat().st_dev != BACKUPS.stat().st_dev:
                fail("网站和备份目录不在同一文件系统")

    run("nginx", "-t")


def remove_website():
    data = load_data()

    if data["reality"]:
        fail(
            "存在 REALITY 节点，不能删除 HTTPS 和证书。"
            "请先删除 REALITY 节点，"
            "或选择仅移除网站代码"
        )

    domain = managed_domain()

    website_preflight(domain)

    print("网站域名：", domain)
    print("删除本项目 Nginx 配置和证书")
    print("网站文件将移至备份目录")
    print("保留所有 SS 节点")
    print("请确认其他服务没有使用该域名的证书")

    if not confirm_delete("确认删除网站及证书？"):
        return

    backup_config()

    remove_managed_website(domain)


def remove_managed_website(domain):
    website_preflight(domain)

    data = load_data()

    if data["reality"]:
        fail("还有 REALITY 节点依赖网站")

    directory = new_backup_dir()

    old_nginx = backup_file(NGINX_CONF)
    old_hook = backup_file(HOOK)

    moved = []

    try:
        remove_file(NGINX_CONF)

        run("nginx", "-t")

        if active("nginx"):
            reload_nginx()

        remove_file(HOOK)

        for source, name in [
            (SITE, "website"),
            (ACME, "acme")
        ]:
            if source.exists():
                destination = directory / name

                os.rename(source, destination)

                moved.append((source, destination))

        if (LE / domain).exists():
            run(
                "certbot",
                "delete",
                "--cert-name",
                domain,
                "--non-interactive"
            )

    except BaseException:
        for source, destination in reversed(moved):
            if destination.exists() and not source.exists():
                os.rename(destination, source)

        if (LE / domain / "fullchain.pem").exists():
            restore_file(NGINX_CONF, old_nginx)
            restore_file(HOOK, old_hook)

            if active("nginx"):
                run(
                    "systemctl",
                    "reload",
                    "nginx",
                    check=False
                )
        else:
            print("证书可能已删除，请手动检查网站配置")

        raise

    data["website"] = None

    save_data(data)

    remove_file(SITE_MARK)
    remove_file(PENDING)

    clear_exports()

    print("网站及证书已删除")
    print("原网站资源备份：", directory)
    print("未卸载 Nginx 和 Certbot")


def check_sb_uninstall(data):
    require_managed_sb()

    expected = render_config(data)

    if json.loads(CONFIG.read_text()) != expected:
        fail("sing-box 配置已被其他程序修改，拒绝卸载")

    for item in SB_DIR.glob("*.json"):
        if item != CONFIG:
            fail("检测到额外 sing-box 配置，拒绝卸载")


def uninstall_sb(confirmed=False):
    data = load_data()

    check_sb_uninstall(data)

    if not confirmed:
        print("SS 节点：", len(data["ss"]))
        print("REALITY 节点：", len(data["reality"]))
        print("卸载 sing-box 软件包和本项目节点配置")
        print("保留网站、证书及管理脚本")

        if not confirm_delete("确认卸载 sing-box？"):
            return

        backup_config()

    run(
        "systemctl",
        "disable",
        "--now",
        "sing-box"
    )

    run("dpkg", "--remove", "sing-box")

    remove_file(CONFIG)
    remove_file(SB_MARK)

    data["ss"] = []
    data["reality"] = []

    save_data(data)

    clear_exports()

    print("sing-box 和本项目节点已卸载")
    print("网站及证书保持不变")


def full_uninstall():
    title("完整卸载 SkyBox 项目")

    data = load_data()

    if PENDING.exists():
        fail("存在未完成的网站部署，请先处理部署状态")

    domain = domain_of(data)

    if domain:
        managed_domain()
        website_preflight(domain)

    elif (
        SITE_MARK.exists()
        or NGINX_CONF.exists()
        or HOOK.exists()
    ):
        fail("网站管理状态不一致，请手动检查")

    if (
        data["ss"] or data["reality"]
    ) and not SB_MARK.exists():
        fail("节点数据库与安装标记不一致")

    if SB_MARK.exists():
        check_sb_uninstall(data)

    print("即将删除：")
    print(f"  SS 节点：{len(data['ss'])} 个")
    print(f"  REALITY 节点：{len(data['reality'])} 个")
    print("  网站：", domain or "未部署")
    print("  本项目的网站配置和证书")
    print("  本项目安装的 sing-box")
    print("  节点数据库及客户端导出文件")
    print("  sk、skybox 快捷命令")

    print()
    print("将保留：")
    print("  Nginx、Certbot 和其他公共依赖")
    print("  软件源及系统日志")
    print("  历史备份和原网站文件备份")
    print("  手动下载的 skybox.sh 文件")
    print("  其他网站及其配置")

    if domain:
        print()
        print("请确认其他服务没有使用该网站证书")

    if not ask("确认继续完整卸载？"):
        return

    if not confirm_delete("此操作会使全部节点失效"):
        return

    directory = backup_config()

    if SB_MARK.exists():
        uninstall_sb(confirmed=True)

    if domain:
        remove_managed_website(domain)

    for name in ["sk", "skybox"]:
        target = Path("/usr/local/bin") / name

        if target.is_file() and not target.is_symlink():
            try:
                content = target.read_text()
            except UnicodeError:
                continue

            if "# SKYBOX-NGINX-V2" in content:
                remove_file(target)

    clear_exports()

    for item in [
        DATA,
        SB_MARK,
        NGINX_MARK,
        CERTBOT_MARK,
        SITE_MARK,
        PENDING,
        BASE / "installed-sagernet-repo"
    ]:
        remove_file(item)

    if BASE.exists():
        if not any(BASE.iterdir()):
            BASE.rmdir()
        else:
            print("保留未识别的项目文件：", BASE)

    print("SkyBox 项目卸载完成")
    print("配置备份：", directory)
    print("备份中包含历史凭据，请妥善保管")

    sys.exit(0)


# ==========================================================
# 安全执行
# ==========================================================

def safe_action(function, *args):
    try:
        function(*args)

    except KeyboardInterrupt:
        print("\n操作已取消")

    except EOFError:
        raise

    except (
        SkyError,
        OSError,
        ValueError,
        TypeError,
        subprocess.SubprocessError,
        KeyError,
        IndexError
    ) as exc:
        print()
        print("-" * 48)
        print("操作失败：", exc)
        print("-" * 48)


# ==========================================================
# Shadowsocks / REALITY 节点管理菜单
# ==========================================================

def node_menu(kind):
    name = (
        "Shadowsocks"
        if kind == "ss"
        else "VLESS-REALITY"
    )

    while True:
        data = load_data()

        title(f"{name} 节点管理")

        print("当前节点数量：", len(data[kind]))
        print("-" * 48)

        print("1) 新增节点")
        print("2) 查看已安装节点")
        print("3) 修改端口")

        if kind == "ss":
            print("4) 修改加密方式")
            print("5) 重新生成随机密码")
            print("6) 自定义修改密码")

        else:
            print("4) 修改 SNI")
            print("5) 重新生成 UUID")
            print("6) 重新生成密钥对")
            print("7) 重新生成 Short ID")

        print("8) 查看节点分享链接及二维码")
        print(f"9) 删除指定 {name} 节点")
        print("0) 返回主菜单")

        print("-" * 48)

        choice = input("请选择: ").strip()

        if choice == "0":
            return

        if choice == "1":
            safe_action(
                new_ss if kind == "ss"
                else new_reality
            )
            continue

        if choice == "2":
            safe_action(list_nodes, kind)
            continue

        if choice == "9":
            safe_action(delete_one_node, kind)
            continue

        actions = {
            "3": "port",
            "8": "show"
        }

        if kind == "ss":
            actions.update({
                "4": "cipher",
                "5": "password",
                "6": "custom_password"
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
            print("无效选择，请重新输入")


# ==========================================================
# 网站管理菜单
# ==========================================================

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
                "未知" if website else "未安装"
            )
        )

        print(
            "Nginx 状态：",
            "运行中" if active("nginx") else "未运行"
        )

        print(
            "自动续签：",
            "运行中"
            if active("certbot.timer")
            else "未运行"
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
        print("9) 删除网站及证书（保留 SS 节点）")
        print("0) 返回主菜单")

        print("-" * 48)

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
            "9": remove_website
        }

        if choice in actions:
            safe_action(actions[choice])
        else:
            print("无效选择")


# ==========================================================
# 更新管理菜单
# ==========================================================

def update_menu():
    while True:
        title("更新管理")

        print("当前 SkyBox 版本：", VERSION)
        print("-" * 48)

        print("1) 检查 sing-box 版本")
        print("2) 更新 sing-box 至稳定版")
        print("3) 更新 SkyVault Drive 网站")
        print("4) 更新 SkyBox 管理脚本")
        print("5) 回退 sing-box 至上一版本")
        print("0) 返回主菜单")

        print("-" * 48)

        choice = input("请选择: ").strip()

        if choice == "0":
            return

        actions = {
            "1": check_sb_update,
            "2": update_sb,
            "3": update_managed_site,
            "4": update_manager,
            "5": rollback_sb
        }

        if choice in actions:
            safe_action(actions[choice])
        else:
            print("无效选择")


# ==========================================================
# 备份与恢复菜单
# ==========================================================

def backup_menu():
    while True:
        title("备份与恢复")

        print("1) 立即备份配置")
        print("2) 查看历史备份")
        print("3) 恢复节点配置")
        print("4) 删除指定配置备份")
        print("0) 返回主菜单")

        print("-" * 48)

        choice = input("请选择: ").strip()

        if choice == "0":
            return

        actions = {
            "1": backup_config,
            "2": show_backup_list,
            "3": restore_nodes,
            "4": delete_backup
        }

        if choice in actions:
            safe_action(actions[choice])
        else:
            print("无效选择")


# ==========================================================
# 删除与卸载菜单
# ==========================================================

def delete_menu():
    while True:
        data = load_data()

        title("删除与卸载管理")

        print("SS 节点：", len(data["ss"]))
        print("REALITY 节点：", len(data["reality"]))
        print("网站：", domain_of(data) or "未部署")

        print("-" * 48)

        print("1) 删除指定 Shadowsocks 节点")
        print("2) 删除指定 VLESS-REALITY 节点")
        print("3) 删除全部 Shadowsocks 节点")
        print("4) 删除全部 VLESS-REALITY 节点")
        print("5) 删除全部节点（保留网站和 sing-box）")
        print("6) 移除网站代码（保留证书和 Nginx）")
        print("7) 删除网站及证书（保留 SS 节点）")
        print("8) 卸载 sing-box 及全部节点（保留网站）")
        print("9) 完整卸载 SkyBox 项目")
        print("0) 返回主菜单")

        print("-" * 48)

        choice = input("请选择: ").strip()

        if choice == "0":
            return

        if choice == "1":
            safe_action(delete_one_node, "ss")
            continue

        if choice == "2":
            safe_action(delete_one_node, "reality")
            continue

        if choice == "3":
            safe_action(delete_nodes, "ss")
            continue

        if choice == "4":
            safe_action(delete_nodes, "reality")
            continue

        actions = {
            "5": delete_nodes,
            "6": remove_site_code,
            "7": remove_website,
            "8": uninstall_sb,
            "9": full_uninstall
        }

        if choice in actions:
            safe_action(actions[choice])
        else:
            print("无效选择")


# ==========================================================
# 主菜单
# ==========================================================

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

        if SB_MARK.exists():
            print(
                "sing-box：",
                "运行中"
                if active("sing-box")
                else "已安装，未运行"
            )
        else:
            print("sing-box：未安装")

        print("-" * 48)

        print("1) Shadowsocks 节点管理")
        print("2) SkyVault Drive 网站管理")
        print("3) VLESS-REALITY 节点管理")
        print("4) 查看分享链接 / 导出配置")
        print("5) 查看服务状态")
        print("6) 查看运行日志")
        print("7) 重启或重新加载服务")
        print("8) 更新管理")
        print("9) 备份与恢复")
        print("10) 删除与卸载管理")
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
            safe_action(update_menu)

        elif choice == "9":
            safe_action(backup_menu)

        elif choice == "10":
            safe_action(delete_menu)

        else:
            print("无效选择，请重新输入")


if __name__ == "__main__":
    try:
        main()

    except (KeyboardInterrupt, EOFError):
        print("\n已退出")

    except Exception as exc:
        print("程序启动失败：", exc)
        sys.exit(1)

SKYBOX_PYTHON
