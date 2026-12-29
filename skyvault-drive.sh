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
choose_ss(){
  local mode input choice candidate attempts=0
  echo 'SS 端口：1) 随机 10000-60000（默认）  2) 手动输入  3) 固定 8388'
  read -r -p '请选择 [1]: ' mode
  mode="${mode:-1}"
  case "$mode" in
    1) while (( attempts < 200 )); do
         candidate="$(shuf -i 10000-60000 -n 1)"
         if ! port_busy "$candidate" && ! ss -H -lun "sport = :$candidate" | grep -q .; then SS_PORT="$candidate"; break; fi
         ((attempts+=1))
       done
       [[ -n "${SS_PORT:-}" ]] || { echo '没有找到可用端口'; return 1; } ;;
    2) read -r -p '输入端口 (1024-65535): ' input
       [[ "$input" =~ ^[0-9]{4,5}$ ]] && (( 10#$input >= 1024 && 10#$input <= 65535 )) || { echo '端口不合法'; return 1; }
       SS_PORT="$((10#$input))" ;;
    3) SS_PORT=8388 ;;
    *) echo '无效选择'; return 1 ;;
  esac
  [[ "$SS_PORT" != 443 && "$SS_PORT" != 8443 ]] || { echo '端口被 REALITY 或 Caddy 保留'; return 1; }
  if port_busy "$SS_PORT" || ss -H -lun "sport = :$SS_PORT" | grep -q .; then echo 'TCP 或 UDP 端口已占用'; return 1; fi
  echo 'SS 加密：1) 2022-blake3-aes-128-gcm（默认） 2) 2022-blake3-aes-256-gcm'
  echo '         3) aes-128-gcm 4) aes-256-gcm 5) chacha20-ietf-poly1305'
  read -r -p '请选择 [1]: ' choice
  case "${choice:-1}" in
    1) SS_METHOD='2022-blake3-aes-128-gcm'; SS_KEY="$(sing-box generate rand --base64 16)" ;;
    2) SS_METHOD='2022-blake3-aes-256-gcm'; SS_KEY="$(sing-box generate rand --base64 32)" ;;
    3) SS_METHOD='aes-128-gcm'; SS_KEY="$(openssl rand -hex 24)" ;;
    4) SS_METHOD='aes-256-gcm'; SS_KEY="$(openssl rand -hex 24)" ;;
    5) SS_METHOD='chacha20-ietf-poly1305'; SS_KEY="$(openssl rand -hex 24)" ;;
    *) echo '无效加密方式'; return 1 ;;
  esac
  echo "SS 将使用端口 $SS_PORT，加密方式 $SS_METHOD"
}
setup(){
  if [[ -f "$STATE" || -f "$SB_CONFIG" ]]; then echo '发现已有配置。为避免覆盖，拒绝重复初始化。'; return; fi
  echo '需要域名灰云解析至本机；云防火墙放行 TCP 80/443 和稍后选择的 SS TCP/UDP 端口。'
  local domain
  read -r -p '请输入节点域名（如 drive.example.com）: ' domain
  valid_domain "$domain" || { echo '域名格式不正确'; return; }
  if dpkg-query -W -f='${db:Status-Abbrev}' caddy 2>/dev/null | grep -q "^ii" || command -v sing-box >/dev/null 2>&1 || dpkg-query -W -f='${db:Status-Abbrev}' certbot 2>/dev/null | grep -q "^ii"; then
    echo "发现已有 Caddy、Certbot 或 sing-box；为保证完全卸载不影响其他项目，拒绝接管已有软件。"; return
  fi
  if port_busy 80 || port_busy 443 || port_busy 8443; then
    echo '80、443 或 8443 端口已被占用，停止以保护现有服务。'; return
  fi
  [[ ! -s "$CADDYFILE" ]] || { echo '检测到现有 Caddyfile，拒绝覆盖。'; return; }
  if ! check_dns "$domain"; then echo '域名解析不匹配。请在 Cloudflare 设置 DNS only，并等待生效。'; return; fi
  ask_yes '确认安装并配置服务？' || return
  install_deps
  touch "$BASE/installed-by-skybox"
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
  local uuid keys priv pub sid
  uuid="$(sing-box generate uuid)"
  keys="$(sing-box generate reality-keypair)"
  priv="$(awk '/PrivateKey:/{print $2}' <<< "$keys")"
  pub="$(awk '/PublicKey:/{print $2}' <<< "$keys")"
  sid="$(openssl rand -hex 8)"
  choose_ss || return 1
  [[ -n "$uuid" && -n "$priv" && -n "$pub" && -n "$sid" && -n "$SS_KEY" ]] || { echo '密钥生成失败'; return 1; }
  jq -n --arg domain "$domain" --arg uuid "$uuid" --arg priv "$priv" --arg sid "$sid" --arg sskey "$SS_KEY" --arg method "$SS_METHOD" --argjson ssport "$SS_PORT" '{log:{level:"warn"},inbounds:[{type:"vless",tag:"vless-reality",listen:"0.0.0.0",listen_port:443,users:[{uuid:$uuid,flow:"xtls-rprx-vision"}],tls:{enabled:true,server_name:$domain,reality:{enabled:true,handshake:{server:"127.0.0.1",server_port:8443},private_key:$priv,short_id:[$sid]}}},{type:"shadowsocks",tag:"ss",listen:"0.0.0.0",listen_port:$ssport,method:$method,password:$sskey}],outbounds:[{type:"direct",tag:"direct"}]}' > "$SB_CONFIG"
  chmod 600 "$SB_CONFIG"
  sing-box check -c "$SB_CONFIG"
  printf 'DOMAIN=%q\nUUID=%q\nPUBLIC_KEY=%q\nSHORT_ID=%q\nSS_KEY=%q\nSS_METHOD=%q\nSS_PORT=%q\nREALITY_SNI=%q\n' "$domain" "$uuid" "$pub" "$sid" "$SS_KEY" "$SS_METHOD" "$SS_PORT" "$domain" > "$STATE"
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
change_reality_sni(){
  [[ -f "$STATE" && -f "$SB_CONFIG" ]] || { echo '尚未部署 REALITY 节点'; return; }
  source "$STATE"
  local current="${REALITY_SNI:-$DOMAIN}" new cert="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
  local temp backup
  echo "当前 SNI：$current"
  read -r -p '请输入新的 SNI 域名（留空取消）: ' new
  [[ -n "$new" ]] || return 0
  valid_domain "$new" || { echo '域名格式不正确'; return 1; }
  [[ -s "$cert" ]] || { echo '找不到网站证书'; return 1; }
  if ! openssl x509 -in "$cert" -noout -checkhost "$new" | grep -q 'does match certificate'; then
    echo '新 SNI 不在当前网站证书的有效域名中。请先为该域名部署有效证书。'; return 1
  fi
  if ! echo | openssl s_client -connect 127.0.0.1:8443 -servername "$new" -verify_hostname "$new" -verify_return_error 2>/dev/null | grep -q 'Verify return code: 0 (ok)'; then
    echo '本机 Caddy 未能通过新 SNI 的 HTTPS 证书验证，拒绝修改。'; return 1
  fi
  ask_yes "将 REALITY SNI 从 $current 改为 $new？客户端链接将变化" || return
  temp="$(mktemp)"; backup="$(mktemp)"
  cp -a "$SB_CONFIG" "$backup"
  jq --arg sni "$new" '(.inbounds[] | select(.type=="vless") | .tls.server_name) = $sni' "$SB_CONFIG" > "$temp"
  chmod 600 "$temp"
  if ! sing-box check -c "$temp"; then rm -f "$temp" "$backup"; echo '配置校验失败，未修改'; return 1; fi
  cp "$temp" "$SB_CONFIG"
  if ! systemctl restart sing-box || ! systemctl is-active --quiet sing-box; then
    cp "$backup" "$SB_CONFIG"; systemctl restart sing-box || true
    rm -f "$temp" "$backup"; echo '启动失败，已恢复原配置'; return 1
  fi
  printf 'REALITY_SNI=%q\n' "$new" >> "$STATE"
  chmod 600 "$STATE"
  rm -f "$temp" "$backup"
  echo 'SNI 修改成功。请重新导入下面的新链接：'
  show_links
}
reality_menu(){
  while true; do
    echo; echo '===== VLESS-REALITY 管理 ====='
    echo '1) 查看 REALITY 当前 SNI'
    echo '2) 修改 SNI（验证网站 HTTPS 证书后更新）'
    echo '3) 查看分享链接'
    echo '0) 返回主菜单'
    local choice
    read -r -p '请选择: ' choice
    case "$choice" in
      1) if [[ -f "$STATE" ]]; then source "$STATE"; echo "当前 SNI：${REALITY_SNI:-$DOMAIN}"; else echo '未安装'; fi ;;
      2) change_reality_sni || true ;;
      3) show_links ;;
      0) return ;;
      *) echo '无效选择' ;;
    esac
  done
}
show_links(){
  [[ -f "$STATE" ]] || { echo '尚未完成初始化'; return; }
  source "$STATE"
  local host vless ss
  host="$DOMAIN"
  vless="vless://${UUID}@${host}:443?encryption=none&security=reality&sni=${REALITY_SNI:-$DOMAIN}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&flow=xtls-rprx-vision#SkyVault-Reality"
  ss="ss://$(printf '%s:%s' "${SS_METHOD:-2022-blake3-aes-256-gcm}" "$SS_KEY" | base64 -w0)@${host}:${SS_PORT:-8388}#SkyVault-SS"
  echo; echo 'VLESS-REALITY 分享链接：'; echo "$vless"
  echo; echo 'Shadowsocks 分享链接：'; echo "$ss"
  echo; echo '注意：链接包含访问凭据，请勿公开。'
}
status(){
  echo '服务状态：'
  for svc in caddy sing-box certbot.timer; do printf '%s: ' "$svc"; systemctl is-active "$svc" || true; done
  [[ ! -f "$STATE" ]] || { source "$STATE"; echo "SS 端口：${SS_PORT:-8388}；加密：${SS_METHOD:-2022-blake3-aes-256-gcm}"; }
  echo '端口：'; ss -ltnup | grep -E '(:80 |:443 |:8388 |:8443 )' || true
  [[ ! -f "$STATE" ]] || { source "$STATE"; echo "域名：$DOMAIN"; echo "证书到期："; openssl x509 -in "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" -noout -enddate || true; }
}
logs(){ journalctl -u sing-box -u caddy --no-pager -n 60; }
remove_all(){
  echo '警告：完全卸载 SkyBox，包括网站、节点、证书、软件和快捷命令。不可恢复。'
  [[ -f "$BASE/installed-by-skybox" ]] || {
    echo '缺少本脚本安装标记，为避免误删其他服务，拒绝完全卸载。'; return;
  }
  ask_yes '确认完全卸载？' || return
  local confirm domain=''
  read -r -p '请输入 DELETE 再次确认：' confirm
  [[ "$confirm" == DELETE ]] || { echo '已取消'; return; }
  if [[ -f "$STATE" ]]; then source "$STATE"; domain="${DOMAIN:-}"; fi
  systemctl disable --now sing-box caddy 2>/dev/null || true
  if [[ -n "$domain" ]]; then
    certbot delete --cert-name "$domain" --non-interactive || echo '证书删除失败，请检查 certbot 日志'
  fi
  rm -f /etc/letsencrypt/renewal-hooks/deploy/skyvault-caddy-reload.sh
  apt-get purge -y sing-box caddy certbot || echo '部分软件卸载失败，请查看上方错误'
  rm -rf -- "$SITE_DIR" "$BASE" /etc/sing-box /etc/caddy
  rm -f /usr/local/bin/sk /usr/local/bin/skyvault-drive /usr/local/bin/skyvault-update
  rm -f /etc/apt/sources.list.d/sing-box.list /etc/apt/sources.list.d/sagernet.list
  rm -f /etc/apt/sources.list.d/caddy-stable.list /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  systemctl daemon-reload
  echo 'SkyBox 清理完成。以下检查应显示无配置/无服务：'
  for path in "$SITE_DIR" "$BASE" /etc/sing-box/config.json /etc/caddy/Caddyfile /usr/local/bin/sk; do
    [[ -e "$path" ]] && echo "仍存在：$path" || echo "已删除：$path"
  done
  for svc in sing-box caddy; do systemctl is-active "$svc" 2>/dev/null || true; done
  echo '说明：共享系统依赖、系统日志、APT 缓存不会强制清空，避免破坏 VPS。'
  exit 0
}

while true; do
  echo; echo '===== SkyVault Drive + sing-box ====='
  echo '1) 首次安装网站 + HTTPS + VLESS-REALITY + SS'
  echo '2) 更新 SkyVault Drive 网站'
  echo '3) 查看节点分享链接'
  echo '4) 查看服务状态'
  echo '5) 查看日志'
  echo '6) 重启 Caddy 和 sing-box'
  echo '7) 完全卸载（网站 + 节点 + 证书 + 软件）'
  echo '8) VLESS-REALITY 管理（查看 / 修改 SNI）'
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
    8) reality_menu;;
    0) exit 0;;
    *) echo '无效选择';;
  esac
done
