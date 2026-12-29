#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
REPO_URL='https://github.com/zaojiapaiwuhao/skyvault-drive.git'
SITE_DIR='/var/www/skyvault-drive'
BASE='/etc/skyvault-drive'
STATE="$BASE/state.env"
CADDYFILE='/etc/caddy/Caddyfile'
SB_CONFIG='/etc/sing-box/config.json'
trap 'echo "错误：第 $LINENO 行执行失败。请查看上方提示。" >&2' ERR
[[ $EUID -eq 0 ]] || { echo '请使用 sudo bash skyvault-drive.sh'; exit 1; }
command -v apt-get >/dev/null || { echo '仅支持 Debian / Ubuntu'; exit 1; }
command -v systemctl >/dev/null || { echo '需要 systemd'; exit 1; }
mkdir -p "$BASE"
chmod 700 "$BASE"
[[ ! -f "$STATE" ]] || source "$STATE"
pause(){ read -r -p '按回车继续...' _ || true; }
ask_yes(){ local a; read -r -p "$1 [y/N]: " a; [[ "$a" =~ ^[Yy]$ ]]; }
valid_domain(){ [[ "$1" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]; }
port_busy(){ ss -H -ltn "sport = :$1" 2>/dev/null | grep -q .; }
install_deps(){ apt-get update; DEBIAN_FRONTEND=noninteractive apt-get install -y curl git jq openssl ca-certificates certbot caddy iproute2 python3; }
install_shortcut(){ local src; src="$(readlink -f "$0")"; [[ -f "$src" ]] || return; if [[ "$src" != /usr/local/bin/sk ]]; then install -m 700 "$src" /usr/local/bin/sk; fi; if [[ "$src" != /usr/local/bin/skyvault-drive ]]; then install -m 700 "$src" /usr/local/bin/skyvault-drive; fi; }
site_update(){
  local tmp backup
  tmp="$(mktemp -d)"; backup="$(mktemp -d)";
  if ! git clone --depth=1 "$REPO_URL" "$tmp/repo"; then rm -rf "$tmp" "$backup"; return 1; fi
  local src="$tmp/repo/public"
  [[ -f "$src/index.html" ]] || src="$tmp/repo"
  if [[ ! -f "$src/index.html" ]]; then echo '仓库缺少 index.html'; rm -rf "$tmp" "$backup"; return 1; fi
  mkdir -p "$SITE_DIR"
  cp -a "$SITE_DIR/." "$backup/" 2>/dev/null || true
  if ! cp -a "$src/." "$tmp/staged"; then rm -rf "$tmp" "$backup"; return 1; fi
  if ! (find "$SITE_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + && cp -a "$tmp/staged/." "$SITE_DIR/"); then
    find "$SITE_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
    cp -a "$backup/." "$SITE_DIR/"; echo '已尝试恢复旧网站'; rm -rf "$tmp" "$backup"; return 1
  fi
  chmod -R a+rX "$SITE_DIR"; rm -rf "$tmp" "$backup"
  echo '网站更新完成。'
}
install_singbox(){
  if command -v sing-box >/dev/null; then return; fi
  echo '从 sing-box 官方安装脚本安装。'
  local tmp; tmp="$(mktemp)"
  curl -fsSL https://sing-box.app/install.sh -o "$tmp"
  bash "$tmp"; rm -f "$tmp"
  command -v sing-box >/dev/null || { echo 'sing-box 安装失败'; return 1; }
}
check_dns(){
  local ip resolved
  ip="$(curl -4fsS --max-time 8 https://api.ipify.org || true)"
  resolved="$(getent ahostsv4 "$1" | awk '{print $1}' | sort -u || true)"
  echo "VPS IPv4: ${ip:-未知}；域名 IPv4: ${resolved:-未知}"
  [[ -n "$ip" ]] && grep -Fxq "$ip" <<< "$resolved"
}
setup(){
  if [[ -f "$STATE" || -f "$SB_CONFIG" ]]; then echo '发现已有配置。为避免覆盖，拒绝重复初始化。'; return; fi
  echo '需要域名灰云解析至本机；云防火墙放行 TCP 80/443 和 TCP+UDP 8388。'
  local domain
  read -r -p '请输入节点域名（如 drive.example.com）: ' domain
  valid_domain "$domain" || { echo '域名格式不正确'; return; }
  if port_busy 80 || port_busy 443 || port_busy 8388 || port_busy 8443; then
    echo '80、443、8388 或 8443 端口已被占用，停止以保护现有服务。'; return
  fi
  [[ ! -s "$CADDYFILE" ]] || { echo '检测到现有 Caddyfile，拒绝覆盖。'; return; }
  if ! check_dns "$domain"; then echo '域名解析不匹配。请在 Cloudflare 设置 DNS only，并等待生效。'; return; fi
  ask_yes '确认安装并配置服务？' || return
  install_deps
  if ! check_dns "$domain"; then echo '安装依赖后 DNS 检查仍未通过'; return 1; fi
  site_update
  install_singbox
  echo '申请 HTTPS 证书（HTTP-01，80 端口）...'
  certbot certonly --standalone --preferred-challenges http --non-interactive --agree-tos --register-unsafely-without-email -d "$domain"
  local cert="/etc/letsencrypt/live/$domain/fullchain.pem"
  local key="/etc/letsencrypt/live/$domain/privkey.pem"
  [[ -s "$cert" && -s "$key" ]] || { echo '证书文件不存在'; return 1; }
  mkdir -p /etc/caddy /etc/sing-box /etc/letsencrypt/renewal-hooks/deploy "$BASE/tls"
  install -m 640 -o root -g caddy "$cert" "$BASE/tls/fullchain.pem"
  install -m 640 -o root -g caddy "$key" "$BASE/tls/privkey.pem"
  chown root:caddy "$BASE" "$BASE/tls"
  chmod 750 "$BASE" "$BASE/tls"
  cat > "$CADDYFILE" <<EOF
https://$domain:8443 {
    bind 127.0.0.1
    tls $BASE/tls/fullchain.pem $BASE/tls/privkey.pem
    root * $SITE_DIR
    encode zstd gzip
    file_server
}
EOF
  caddy fmt --overwrite "$CADDYFILE"
  caddy validate --config "$CADDYFILE" --adapter caddyfile
  cat > /etc/letsencrypt/renewal-hooks/deploy/skyvault-caddy-reload.sh <<EOF
#!/usr/bin/env bash
set -e
install -m 640 -o root -g caddy /etc/letsencrypt/live/$domain/fullchain.pem $BASE/tls/fullchain.pem
install -m 640 -o root -g caddy /etc/letsencrypt/live/$domain/privkey.pem $BASE/tls/privkey.pem
systemctl reload caddy
EOF
  chmod 755 /etc/letsencrypt/renewal-hooks/deploy/skyvault-caddy-reload.sh
  local uuid keys priv pub sid sskey
  uuid="$(sing-box generate uuid)"
  keys="$(sing-box generate reality-keypair)"
  priv="$(awk '/PrivateKey:/{print $2}' <<< "$keys")"
  pub="$(awk '/PublicKey:/{print $2}' <<< "$keys")"
  sid="$(openssl rand -hex 8)"
  sskey="$(sing-box generate rand --base64 32)"
  [[ -n "$uuid" && -n "$priv" && -n "$pub" && -n "$sid" && -n "$sskey" ]] || { echo '密钥生成失败'; return 1; }
  jq -n --arg domain "$domain" --arg uuid "$uuid" --arg priv "$priv" --arg sid "$sid" --arg sskey "$sskey" '{log:{level:"warn"},inbounds:[{type:"vless",tag:"vless-reality",listen:"0.0.0.0",listen_port:443,users:[{uuid:$uuid,flow:"xtls-rprx-vision"}],tls:{enabled:true,server_name:$domain,reality:{enabled:true,handshake:{server:"127.0.0.1",server_port:8443},private_key:$priv,short_id:[$sid]}}},{type:"shadowsocks",tag:"ss",listen:"0.0.0.0",listen_port:8388,method:"2022-blake3-aes-256-gcm",password:$sskey}],outbounds:[{type:"direct",tag:"direct"}]}' > "$SB_CONFIG"
  chmod 600 "$SB_CONFIG"
  sing-box check -c "$SB_CONFIG"
  printf 'DOMAIN=%q\nUUID=%q\nPUBLIC_KEY=%q\nSHORT_ID=%q\nSS_KEY=%q\n' "$domain" "$uuid" "$pub" "$sid" "$sskey" > "$STATE"
  chmod 600 "$STATE"
  systemctl enable --now caddy
  systemctl restart caddy
  systemctl enable --now sing-box
  systemctl restart sing-box
  systemctl enable --now certbot.timer 2>/dev/null || true
  echo '本地 HTTPS 握手测试：'
  curl -fsS --resolve "$domain:8443:127.0.0.1" "https://$domain:8443/" -o /dev/null && echo 'Caddy HTTPS 正常'
  if systemctl is-active --quiet sing-box; then echo 'sing-box 正在运行'; else echo 'sing-box 未运行，请查看日志'; fi
  install_shortcut
  show_links
}
show_links(){
  [[ -f "$STATE" ]] || { echo '尚未完成初始化'; return; }
  source "$STATE"
  local host vless ss
  host="$DOMAIN"
  vless="vless://${UUID}@${host}:443?encryption=none&security=reality&sni=${DOMAIN}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&flow=xtls-rprx-vision#SkyVault-Reality"
  ss="ss://$(printf '2022-blake3-aes-256-gcm:%s' "$SS_KEY" | base64 -w0)@${host}:8388#SkyVault-SS"
  echo; echo 'VLESS-REALITY 分享链接：'; echo "$vless"
  echo; echo 'Shadowsocks 分享链接：'; echo "$ss"
  echo; echo '注意：链接包含访问凭据，请勿公开。'
}
status(){
  echo '服务状态：'
  for svc in caddy sing-box certbot.timer; do printf '%s: ' "$svc"; systemctl is-active "$svc" || true; done
  echo '端口：'; ss -ltnup | grep -E '(:80 |:443 |:8388 |:8443 )' || true
  [[ ! -f "$STATE" ]] || { source "$STATE"; echo "域名：$DOMAIN"; echo "证书到期："; openssl x509 -in "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" -noout -enddate || true; }
}
logs(){ journalctl -u sing-box -u caddy --no-pager -n 60; }
remove_all(){
  echo '只删除本脚本配置的站点和节点，不自动卸载系统 Caddy、sing-box 或清空其他证书。'
  [[ -f "$STATE" ]] || { echo '没有找到本脚本的安装记录，拒绝删除。'; return; }
  ask_yes '确认停止服务并删除本脚本配置？' || return
  source "$STATE"
  systemctl stop sing-box caddy || true
  rm -f "$SB_CONFIG" "$CADDYFILE" /etc/letsencrypt/renewal-hooks/deploy/skyvault-caddy-reload.sh
  rm -rf "$SITE_DIR" "$BASE/tls"
  rm -f "$STATE"
  echo "已删除网站及服务配置。证书仍保留在 /etc/letsencrypt，可自行用 certbot delete --cert-name $DOMAIN 删除。"
}
while true; do
  echo; echo '===== SkyVault Drive + sing-box ====='
  echo '1) 首次安装网站 + HTTPS + VLESS-REALITY + SS'
  echo '2) 更新 SkyVault Drive 网站'
  echo '3) 查看节点分享链接'
  echo '4) 查看服务状态'
  echo '5) 查看日志'
  echo '6) 重启 Caddy 和 sing-box'
  echo '7) 删除本脚本配置（保留证书和软件包）'
  echo '0) 退出'
  read -r -p '请选择: ' choice || exit 0
  case "$choice" in
    1) setup; pause;;
    2) site_update; pause;;
    3) show_links; pause;;
    4) status; pause;;
    5) logs; pause;;
    6) systemctl restart caddy sing-box; pause;;
    7) remove_all; pause;;
    0) exit 0;;
    *) echo '无效选择';;
  esac
done
