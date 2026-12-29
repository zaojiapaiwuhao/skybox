#!/usr/bin/env python3

from pathlib import Path
import subprocess

src = Path("skybox.sh")
dst = Path("skybox-v2.1.sh")

if not src.is_file():
    raise SystemExit("当前目录找不到 skybox.sh")

text = src.read_text(encoding="utf-8")

if 'VERSION = "2.0"' not in text:
    raise SystemExit("需要使用你提供的原始 v2.0 脚本")

if dst.exists():
    raise SystemExit("skybox-v2.1.sh 已存在，请先移走旧文件")


def replace(old, new):
    global text

    count = text.count(old)

    if count != 1:
        raise SystemExit(
            f"匹配异常，预期 1 处，实际 {count} 处：{old[:80]}"
        )

    text = text.replace(old, new, 1)


def section(start, end, new):
    global text

    left = text.index(start)
    right = text.index(end, left + len(start))

    text = text[:left] + new + "\n\n" + text[right:]


# ==========================================================
# 版本及基础修复
# ==========================================================

replace("# SkyBox v2.0", "# SkyBox v2.1")
replace('VERSION = "2.0"', 'VERSION = "2.1"')

text = text.replace(
    r'SELF="$(readlink -f "\$0")"',
    'SELF="$(readlink -f "\$0")"'
)

replace(
    'CADDY_CONF = Path("/etc/caddy/Caddyfile")',
    'BACKUPS = Path("/var/backups/skybox")'
)

replace(
    'fail("网站已经部署，请使用更新或迁移功能")',
    'fail("网站已经部署，请使用更新网站功能")'
)

# ==========================================================
# 删除旧版 Caddy 迁移
# ==========================================================

section(
    "# 旧版 Caddy 迁移",
    "def managed_domain():",
    "# 证书管理\n# " + "=" * 58
)

replace(
    'fail("请先执行旧版 Caddy 迁移")',
    'fail("当前网站不是本项目管理的 Nginx 网站")'
)

replace(
    'data["website"].get("engine", "caddy")',
    'data["website"].get("engine", "未知")'
)

replace(
    '"旧版 Caddy" if website else "未安装"',
    '"未知" if website else "未安装"'
)

replace(
    '        print("10) 旧版 Caddy 迁移到 Nginx")\n',
    ''
)

replace(
    '            "9": delete_site,\n'
    '            "10": migrate_caddy',
    '            "9": remove_website'
)

replace(
    'print("9) 删除网站及证书")',
    'print("9) 删除网站及证书（保留 SS 节点）")'
)

# ==========================================================
# 删除原卸载逻辑，加入新版功能
# ==========================================================

section(
    "def backup_config():",
    "def install_shortcuts():",
    r'''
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
            p for p in BACKUPS.iterdir()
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


def select_backup():
    items = backup_list()

    if not items:
        fail("暂无备份")

    for i, path in enumerate(items, 1):
        print(f"{i}) {path.name}")

    value = input("选择备份编号，0 返回: ").strip()

    if value == "0":
        return None

    if not value.isdigit():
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

    saved = json.loads(path.read_text())

    if not isinstance(saved, dict):
        fail("备份格式不正确")

    for group in ["ss", "reality"]:
        if not isinstance(saved.get(group), list):
            fail("节点备份格式错误")

    current = load_data()

    ports = set()
    ids = set()

    for kind in ["ss", "reality"]:
        for node in saved[kind]:
            if not isinstance(node, dict):
                fail("节点数据异常")

            port = node.get("port")
            node_id = node.get("id")

            if type(port) is not int:
                fail("节点端口类型错误")

            if not (1024 <= port <= 65535 or port == 443):
                fail("节点端口超出范围")

            if port == 8443 or (kind == "ss" and port == 443):
                fail("节点使用了保留端口")

            if not isinstance(node_id, str) or not node_id:
                fail("节点 ID 错误")

            if port in ports or node_id in ids:
                fail("备份存在重复端口或节点 ID")

            ports.add(port)
            ids.add(node_id)

            if kind == "ss":
                if node.get("method") not in METHODS:
                    fail("不支持的加密方式")

                if not isinstance(node.get("password"), str):
                    fail("缺少节点密码")

            else:
                for field in [
                    "uuid", "sni", "private_key",
                    "public_key", "sid"
                ]:
                    if not isinstance(node.get(field), str):
                        fail(f"缺少 REALITY 字段：{field}")

                uuid.UUID(node["uuid"])

                if not valid_domain(node["sni"]):
                    fail("SNI 格式错误")

    if saved["reality"]:
        domain = managed_domain()

        if domain_of(saved) != domain:
            fail("备份网站域名与当前网站不一致")

        check_https(domain)

    candidate = copy.deepcopy(current)

    candidate["ss"] = saved["ss"]
    candidate["reality"] = saved["reality"]

    render_config(candidate)

    print("即将恢复 SS 数量：", len(saved["ss"]))
    print("即将恢复 REALITY 数量：", len(saved["reality"]))
    print("当前网站配置不会被覆盖")

    if not ask("确认覆盖现有节点配置？"):
        return

    backup_config()

    commit_data(candidate)

    clear_exports()

    print("节点恢复完成")


def backup_menu():
    while True:
        title("备份与恢复")

        print("1) 立即备份配置")
        print("2) 查看历史备份")
        print("3) 恢复节点配置")
        print("4) 删除指定配置备份")
        print("0) 返回主菜单")

        choice = input("请选择: ").strip()

        if choice == "0":
            return

        if choice == "1":
            safe_action(backup_config)

        elif choice == "2":
            items = backup_list()

            if not items:
                print("暂无备份")

            for item in items:
                print(item)

        elif choice == "3":
            safe_action(restore_nodes)

        elif choice == "4":
            safe_action(delete_backup)

        else:
            print("无效选择")


def delete_backup():
    directory = select_backup()

    if directory is None:
        return

    if (directory / "website").exists():
        fail("包含网站资源的备份请手动检查后删除")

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

def require_managed_sb():
    if not SB_MARK.is_file() or SB_MARK.is_symlink():
        fail("sing-box 未安装或不属于本项目")

    if not shutil.which("sing-box"):
        fail("未找到 sing-box 程序")

    if CONFIG.is_symlink() or not CONFIG.is_file():
        fail("sing-box 配置不存在或异常")

    if SB_DIR.is_symlink():
        fail("sing-box 配置目录异常")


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

    result = subprocess.run(
        ["apt-cache", "policy", "sing-box"],
        env=env,
        capture_output=True,
        text=True,
        check=True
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
        "dpkg", "--compare-versions",
        candidate, "gt", current,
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
        "dpkg-deb", "-f", path, "Package"
    )

    actual = output(
        "dpkg-deb", "-f", path, "Version"
    )

    arch = output(
        "dpkg-deb", "-f", path, "Architecture"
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
        subprocess.run(
            [
                "apt-get",
                "download",
                "sing-box=" + version
            ],
            cwd=tmp,
            check=True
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

        run("dpkg-deb", "-x", package, tmp)

        binaries = [
            p for p in Path(tmp).rglob("sing-box")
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
            "-c", CONFIG
        )

    print("配置兼容性检查通过")


def apply_sb_package(package, version, old_config, was_active):
    validate_deb(package, version)

    env = os.environ.copy()
    env["DEBIAN_FRONTEND"] = "noninteractive"

    subprocess.run(
        [
            "apt-get",
            "-y",
            "--no-remove",
            "--allow-downgrades",
            "-o", "Dpkg::Options::=--force-confold",
            "install",
            str(package.resolve())
        ],
        env=env,
        check=True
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

    check_deb_config(target)

    directory = backup_config()

    previous = directory / "previous.deb"

    print("正在备份当前版本安装包……")

    try:
        download_deb(current, previous)
    except Exception:
        fail(
            "无法获取当前版本安装包。"
            "为保证能够回滚，本次更新已取消"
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


def update_manager():
    title("更新 SkyBox 管理脚本")

    print("请先从自己的 GitHub 仓库下载新版 skybox.sh")
    print("此操作仅更新 sk 和 skybox 快捷命令")
    print("不修改节点、网站和证书")

    value = input("输入新版脚本的本机路径: ").strip()

    if not value:
        return

    path = Path(value).expanduser()

    if path.is_symlink() or not path.is_file():
        fail("脚本路径不存在或异常")

    content = path.read_text()

    if "# SKYBOX-NGINX-V2" not in content:
        fail("不是 SkyBox Nginx 管理脚本")

    run("bash", "-n", path)

    marker = "3<<'SKYBOX_PYTHON'\n"

    if marker not in content:
        fail("脚本结构不正确")

    body = content.split(marker, 1)[1]

    if not body.rstrip().endswith("SKYBOX_PYTHON"):
        fail("脚本内容不完整")

    body = body.rstrip().rsplit("\nSKYBOX_PYTHON", 1)[0]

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

    print("当前版本：", VERSION)
    print("文件版本：", match.group(1))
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


def update_menu():
    while True:
        title("更新管理")

        print("1) 检查 sing-box 版本")
        print("2) 更新 sing-box 至稳定版")
        print("3) 更新 SkyVault Drive 网站")
        print("4) 更新 SkyBox 管理脚本")
        print("5) 回退 sing-box 至上一版本")
        print("0) 返回主菜单")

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
# 快捷命令
# ==========================================================
'''
)

# ==========================================================
# 新版删除与卸载功能
# ==========================================================

section(
    "def full_uninstall():",
    "def safe_action(function, *args):",
    r'''
def clear_exports():
    for path in [
        BASE / "mihomo-nodes.json",
        BASE / "sing-box-nodes.json"
    ]:
        remove_file(path)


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
        message = f"删除全部 {count} 个 SS 节点，保留 REALITY 和网站"

    elif kind == "reality":
        count = len(data["reality"])
        message = f"删除全部 {count} 个 REALITY 节点，保留 SS 和网站"

    else:
        count = len(data["ss"]) + len(data["reality"])
        message = f"删除全部 {count} 个节点，保留网站和 sing-box"

    if count == 0:
        print("没有需要删除的节点")
        return

    require_managed_sb()

    if not confirm_delete(message):
        return

    backup_config()

    if kind is None:
        data["ss"] = []
        data["reality"] = []
    else:
        data[kind] = []

    commit_data(data)

    clear_exports()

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

    renewal = Path("/etc/letsencrypt/renewal") / (
        domain + ".conf"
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
                "certbot", "delete",
                "--cert-name", domain,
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
                    "systemctl", "reload", "nginx",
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


def uninstall_sb(confirmed=False):
    data = load_data()

    require_managed_sb()

    expected = render_config(data)

    if json.loads(CONFIG.read_text()) != expected:
        fail("sing-box 配置已被其他程序修改，拒绝卸载")

    for item in SB_DIR.glob("*.json"):
        if item != CONFIG:
            fail("检测到额外 sing-box 配置，拒绝卸载")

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
        "disable", "--now",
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

    if (data["ss"] or data["reality"]) and not SB_MARK.exists():
        fail("节点数据库与安装标记不一致")

    if SB_MARK.exists():
        require_managed_sb()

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

        choice = input("请选择: ").strip()

        if choice == "0":
            return

        actions = {
            "1": lambda: modify_node("ss", "delete"),
            "2": lambda: modify_node("reality", "delete"),
            "3": lambda: delete_nodes("ss"),
            "4": lambda: delete_nodes("reality"),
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
# 菜单
# ==========================================================
'''
)

# ==========================================================
# 删除已经被替代的旧网站删除函数
# ==========================================================

section(
    "def delete_site(force=False):",
    "def new_ss():",
    "# 节点创建、查看及修改"
)

# ==========================================================
# 修改节点删除提示
# ==========================================================

replace(
    '        print("9) 删除指定节点")',
    '        print(f"9) 删除指定 {name} 节点")'
)

replace(
    '''        if not ask(f"确认删除节点 {node['id']}？"):
            return

        data[kind].remove(node)''',
    '''        name = "Shadowsocks" if kind == "ss" else "VLESS-REALITY"

        print("节点类型：", name)
        print("节点 ID：", node["id"])
        print("节点端口：", node["port"])
        print("其他节点和网站将保留")

        if not ask("确认仅删除以上节点？"):
            return

        backup_config()

        data[kind].remove(node)'''
)

# 节点变更后清除可能已过期的导出文件
replace(
    '    print("节点配置已保存")',
    '    clear_exports()\n'
    '    print("节点配置已保存")'
)

# ==========================================================
# 修改主菜单
# ==========================================================

replace(
    '''        print("8) 卸载 SkyBox")
        print("9) 备份节点及服务配置")''',
    '''        print("8) 更新管理")
        print("9) 备份与恢复")
        print("10) 删除与卸载管理")'''
)

replace(
    '''        elif choice == "8":
            safe_action(full_uninstall)

        elif choice == "9":
            safe_action(backup_config)''',
    '''        elif choice == "8":
            safe_action(update_menu)

        elif choice == "9":
            safe_action(backup_menu)

        elif choice == "10":
            safe_action(delete_menu)'''
)

replace(
    '''        print(
            "网站：",
            domain_of(data) or "未部署"
        )

        print("-" * 48)''',
    '''        print(
            "网站：",
            domain_of(data) or "未部署"
        )

        print(
            "sing-box：",
            "已安装" if SB_MARK.exists() else "未安装"
        )

        print("-" * 48)'''
)

# ==========================================================
# 语法检查
# ==========================================================

if "caddy" in text.lower():
    raise SystemExit("仍然存在旧版 Caddy 相关代码")

marker = "3<<'SKYBOX_PYTHON'\n"

if marker not in text:
    raise SystemExit("未找到内嵌 Python 代码")

body = text.split(marker, 1)[1]
body = body.rsplit("\nSKYBOX_PYTHON", 1)[0]

compile(body, str(dst), "exec")

subprocess.run(
    ["bash", "-n"],
    input=text,
    text=True,
    check=True
)

with dst.open("x", encoding="utf-8") as file:
    file.write(text)

dst.chmod(0o700)

print()
print("=" * 50)
print("SkyBox v2.1 生成成功")
print("=" * 50)
print("原文件保留：", src)
print("新文件：", dst)
print("Bash 语法检查通过")
print("Python 语法检查通过")
print("请检查修改内容后再部署")
