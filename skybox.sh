#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
BASE=/etc/skybox
DATA=$BASE/nodes.json
CONFIG=/etc/sing-box/config.json
SITE=/var/www/skyvault-drive
CADDY=/etc/caddy/Caddyfile
REPO_URL=https://github.com/zaojiapaiwuhao/skyvault-drive.git
mkdir -p "$BASE"; chmod 700 "$BASE"
[[ $EUID -eq 0 ]] || { echo '请用 sudo bash skybox.sh 运行'; exit 1; }
command -v apt-get >/dev/null && command -v systemctl >/dev/null || { echo '仅支持 systemd 的 Debian/Ubuntu'; exit 1; }
trap 'echo "操作失败（第 $LINENO 行），请查看上方错误。" >&2' ERR
say(){ printf '\n%s\n' "$*"; }
ask(){ local a; read -r -p "$1 [y/N]: " a; [[ "$a" =~ ^[Yy]$ ]]; }
input(){ read -r -p "$1" REPLY; }
valid_domain(){ [[ $1 =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]; }
port_used(){ ss -H -ltn "sport = :$1" 2>/dev/null | grep -q . || ss -H -lun "sport = :$1" 2>/dev/null | grep -q .; }
valid_port(){ [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
random_port(){ local p i; for ((i=0;i<300;i++)); do p=$(shuf -i 10000-60000 -n 1); if ! port_used "$p" && [[ $p != 8443 && $p != 443 ]]; then echo "$p"; return; fi; done; return 1; }
install_pkg(){ apt-get update; DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"; }
init_data(){ if [[ ! -s $DATA ]]; then echo '{"ss":[],"reality":[],"website":null}' > "$DATA"; chmod 600 "$DATA"; fi; }
get(){ jq -r "$1" "$DATA"; }
count(){ jq -r ".$1|length" "$DATA"; }
# All changes are staged and checked before replacing live config.
render_config(){
  local src=$1 dst=$2
  jq '{log:{level:"warn"},inbounds:([.ss[]|{type:"shadowsocks",tag:.id,listen:"0.0.0.0",listen_port:.port,method:.method,password:.password}]+[.reality[]|{type:"vless",tag:.id,listen:"0.0.0.0",listen_port:.port,users:[{uuid:.uuid,flow:"xtls-rprx-vision"}],tls:{enabled:true,server_name:.sni,reality:{enabled:true,handshake:{server:"127.0.0.1",server_port:8443},private_key:.private_key,short_id:[.sid]}}}]),outbounds:[{type:"direct",tag:"direct"}]}' "$src" > "$dst"
}
commit_data(){
  local candidate=$1 cfg backup
  cfg=$(mktemp); backup=$(mktemp)
  render_config "$candidate" "$cfg"
  sing-box check -c "$cfg" || { rm -f "$cfg" "$backup"; echo '配置校验失败，未保存'; return 1; }
  [[ ! -f $CONFIG ]] || cp -a "$CONFIG" "$backup"
  mkdir -p /etc/sing-box
  cp "$cfg" "$CONFIG"; chmod 600 "$CONFIG"
  if ! systemctl restart sing-box || ! systemctl is-active --quiet sing-box; then
    if [[ -s $backup ]]; then cp "$backup" "$CONFIG"; systemctl restart sing-box || true; fi
    rm -f "$cfg" "$backup"; echo '服务启动失败，已尝试回滚'; return 1
  fi
  cp "$candidate" "$DATA"; chmod 600 "$DATA"
  rm -f "$cfg" "$backup"
  echo '已保存并重启 sing-box。'
}
change_data(){ local tmp; tmp=$(mktemp); jq "$@" "$DATA" > "$tmp" && commit_data "$tmp"; local rc=$?; rm -f "$tmp"; return "$rc"; }
ensure_sb(){
  init_data
  if command -v sing-box >/dev/null; then
    if [[ -f $CONFIG && ! -f $BASE/installed-sing-box && $(count ss) == 0 && $(count reality) == 0 ]]; then echo "检测到现有 sing-box 配置，拒绝接管"; return 1; fi
    return
  fi
  if [[ -e $CONFIG ]]; then echo '发现已有 sing-box 配置，拒绝覆盖'; return 1; fi
  install_pkg curl ca-certificates jq openssl iproute2 git qrencode python3
  local f; f=$(mktemp); curl -fsSL https://sing-box.app/install.sh -o "$f"; bash "$f"; rm -f "$f"
  command -v sing-box >/dev/null || return 1
  touch "$BASE/installed-sing-box"
  systemctl enable sing-box
}
ensure_tools(){ command -v jq >/dev/null && command -v qrencode >/dev/null && command -v openssl >/dev/null && command -v ss >/dev/null || install_pkg jq qrencode openssl iproute2 curl git ca-certificates python3; }
choose_port(){
  local default=$1 mode p
  say '端口：1) 随机（默认） 2) 手动输入 3) 使用默认端口'
  input '请选择 [1]: '; mode=${REPLY:-1}
  case $mode in
    1) p=$(random_port) || return 1;;
    2) input '请输入端口 1024-65535: '; p=$REPLY;;
    3) p=$default;;
    *) echo '无效选择'; return 1;;
  esac
  valid_port "$p" && (( p >= 1024 || p == 443 )) || { echo '端口不合法'; return 1; }
  [[ $p != 8443 ]] || { echo '8443 为网站保留'; return 1; }
  if port_used "$p" || jq -e --argjson p "$p" '[.ss[],.reality[]]|any(.port==$p)' "$DATA" >/dev/null; then echo '端口已被占用'; return 1; fi
  PORT=$p
}
choose_method(){
  say '加密：1) 2022-blake3-aes-128-gcm（默认） 2) 2022-blake3-aes-256-gcm'
  echo '      3) aes-128-gcm 4) aes-256-gcm 5) chacha20-ietf-poly1305'
  input '请选择 [1]: '
  case ${REPLY:-1} in
    1) METHOD=2022-blake3-aes-128-gcm; PASS=$(sing-box generate rand --base64 16);;
    2) METHOD=2022-blake3-aes-256-gcm; PASS=$(sing-box generate rand --base64 32);;
    3) METHOD=aes-128-gcm; PASS=$(openssl rand -hex 24);;
    4) METHOD=aes-256-gcm; PASS=$(openssl rand -hex 24);;
    5) METHOD=chacha20-ietf-poly1305; PASS=$(openssl rand -hex 24);;
    *) echo '无效加密方式'; return 1;;
  esac
}
new_ss(){
  ensure_sb; ensure_tools; choose_port 8388; [[ $PORT != 443 ]] || { echo '443 留给 REALITY'; return 1; }; choose_method
  local id; id="ss-$(openssl rand -hex 4)"
  change_data --arg id "$id" --arg method "$METHOD" --arg password "$PASS" --argjson port "$PORT" '.ss += [{id:$id,port:$port,method:$method,password:$password}]'
  echo "新节点：$id"; show_one ss "$id"
}
website_domain(){ get '.website.domain // empty'; }
site_update(){
  local tmp src
  tmp=$(mktemp -d)
  if ! git clone --depth=1 "$REPO_URL" "$tmp/repo"; then rm -rf "$tmp"; return 1; fi
  src="$tmp/repo/public"; [[ -f $src/index.html ]] || src="$tmp/repo"
  [[ -f $src/index.html ]] || { echo '网站仓库缺少 index.html'; rm -rf "$tmp"; return 1; }
  mkdir -p "$SITE"; cp -a "$src/." "$tmp/new"; chmod -R a+rX "$tmp/new"
  if [[ -d $SITE && -n $(ls -A "$SITE") ]]; then mv "$SITE" "$tmp/old"; else rmdir "$SITE" 2>/dev/null || true; fi
  mv "$tmp/new" "$SITE" || { [[ ! -d $tmp/old ]] || mv "$tmp/old" "$SITE"; return 1; }
  rm -rf "$tmp"; echo '网站更新完成'
}
site_install(){
  init_data
  if [[ $(website_domain) != '' ]]; then echo '网站已部署，请使用更新功能'; return; fi
  if [[ -s $CADDY || -d /etc/letsencrypt/live && -n $(ls -A /etc/letsencrypt/live 2>/dev/null) ]]; then echo '发现已有 Caddy/证书配置，拒绝覆盖'; return 1; fi
  if port_used 80 || port_used 8443; then echo '80 或 8443 端口已占用'; return 1; fi
  input '输入 Cloudflare 灰云解析到本机的域名: '; local domain=$REPLY
  valid_domain "$domain" || { echo '域名不合法'; return 1; }
  local ip dns
  ip=$(curl -4fsS --max-time 8 https://api.ipify.org); dns=$(getent ahostsv4 "$domain" | awk '{print $1}' | sort -u)
  grep -Fxq "$ip" <<< "$dns" || { echo "DNS 不匹配。公网 IP：$ip；解析：$dns"; return 1; }
  ask '确认部署网站并申请证书？' || return
  ensure_tools
  if ! command -v caddy >/dev/null; then install_pkg caddy; touch "$BASE/installed-caddy"; fi
  if ! command -v certbot >/dev/null; then install_pkg certbot; touch "$BASE/installed-certbot"; fi
  site_update
  systemctl stop caddy 2>/dev/null || true
  certbot certonly --standalone --preferred-challenges http --non-interactive --agree-tos --register-unsafely-without-email -d "$domain"
  mkdir -p "$BASE/tls" /etc/caddy /etc/letsencrypt/renewal-hooks/deploy
  install -m 640 -o root -g caddy "/etc/letsencrypt/live/$domain/fullchain.pem" "$BASE/tls/fullchain.pem"
  install -m 640 -o root -g caddy "/etc/letsencrypt/live/$domain/privkey.pem" "$BASE/tls/privkey.pem"
  chown root:caddy "$BASE" "$BASE/tls"; chmod 750 "$BASE" "$BASE/tls"
  cat > "$CADDY" <<EOF
https://$domain:8443 {
    bind 127.0.0.1
    tls $BASE/tls/fullchain.pem $BASE/tls/privkey.pem
    root * $SITE
    encode gzip zstd
    file_server
}
EOF
  caddy validate --config "$CADDY" --adapter caddyfile
  cat > /etc/letsencrypt/renewal-hooks/deploy/skybox-reload.sh <<EOF
#!/usr/bin/env bash
set -e
install -m 640 -o root -g caddy /etc/letsencrypt/live/$domain/fullchain.pem $BASE/tls/fullchain.pem
install -m 640 -o root -g caddy /etc/letsencrypt/live/$domain/privkey.pem $BASE/tls/privkey.pem
systemctl reload caddy
EOF
  chmod 755 /etc/letsencrypt/renewal-hooks/deploy/skybox-reload.sh
  systemctl enable --now caddy; systemctl restart caddy
  systemctl enable --now certbot.timer 2>/dev/null || true
  local tmp; tmp=$(mktemp); jq --arg d "$domain" '.website={domain:$d}' "$DATA" > "$tmp"; cp "$tmp" "$DATA"; rm -f "$tmp"
  echo "网站已部署：$domain，HTTPS 仅监听本机 8443"
}
check_site(){
  local d; d=$(website_domain)
  [[ -n $d ]] || { echo '请先使用网站菜单部署 SkyVault Drive'; return 1; }
  curl -fsS --resolve "$d:8443:127.0.0.1" "https://$d:8443/" -o /dev/null || { echo '本地 HTTPS 检查失败'; return 1; }
}
new_reality(){
  init_data; check_site || return 1
  ensure_sb; ensure_tools
  choose_port 443
  local domain id uuid keys priv pub sid
  domain=$(website_domain); id="reality-$(openssl rand -hex 4)"
  uuid=$(sing-box generate uuid); keys=$(sing-box generate reality-keypair)
  priv=$(awk '/PrivateKey:/{print $2}' <<< "$keys"); pub=$(awk '/PublicKey:/{print $2}' <<< "$keys")
  sid=$(openssl rand -hex 8)
  [[ -n $uuid && -n $priv && -n $pub ]] || return 1
  change_data --arg id "$id" --arg uuid "$uuid" --arg priv "$priv" --arg pub "$pub" --arg sid "$sid" --arg sni "$domain" --argjson port "$PORT" '.reality += [{id:$id,uuid:$uuid,private_key:$priv,public_key:$pub,sid:$sid,sni:$sni,port:$port}]'
  show_one reality "$id"
}
list_nodes(){
  init_data
  jq -r '([.ss[]|[.id,"SS",(.port|tostring),.method]]+[.reality[]|[.id,"REALITY",(.port|tostring),.sni]])[]|@tsv' "$DATA" | column -t -s $'\t' 2>/dev/null || jq -r '.ss[],.reality[]|"\(.id)  \(.port)"' "$DATA"
}
select_node(){
  local kind=$1
  list_nodes
  input '请输入要操作的节点 ID: '; NODE=$REPLY
  jq -e --arg id "$NODE" --arg k "$kind" '.[$k]|any(.id==$id)' "$DATA" >/dev/null || { echo '节点不存在或类型不匹配'; return 1; }
}
link_one(){
  local kind=$1 id=$2 host d
  d=$(website_domain); host=$d
  if [[ -z $host ]]; then host=$(curl -4fsS --max-time 8 https://api.ipify.org); fi
  if [[ $kind == ss ]]; then
    local method password port
    method=$(jq -r --arg id "$id" '.ss[]|select(.id==$id)|.method' "$DATA")
    password=$(jq -r --arg id "$id" '.ss[]|select(.id==$id)|.password' "$DATA")
    port=$(jq -r --arg id "$id" '.ss[]|select(.id==$id)|.port' "$DATA")
    printf 'ss://%s@%s:%s#%s\n' "$(printf '%s:%s' "$method" "$password" | base64 -w0)" "$host" "$port" "$id"
  else
    local row uuid port sni pub sid
    row=$(jq -r --arg id "$id" '.reality[]|select(.id==$id)|[.uuid,.port,.sni,.public_key,.sid]|@tsv' "$DATA")
    IFS=$'\t' read -r uuid port sni pub sid <<< "$row"
    printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp&flow=xtls-rprx-vision#%s\n' "$uuid" "$host" "$port" "$sni" "$pub" "$sid" "$id"
  fi
}
show_one(){ local link; link=$(link_one "$1" "$2"); echo "$link"; if command -v qrencode >/dev/null; then qrencode -t ANSIUTF8 "$link" || true; fi; }
show_all(){
  list_nodes
  echo; echo '全部节点分享链接（请保密）：'
  while IFS=$'\t' read -r kind id; do [[ -n $id ]] && link_one "$kind" "$id"; done < <(jq -r '(.ss[]|["ss",.id]),(.reality[]|["reality",.id])|@tsv' "$DATA")
}
modify_node(){
  local kind=$1 action=$2 id=$NODE tmp method pass port uuid keys priv pub sid sni
  case "$action" in
    port)
      if [[ $kind == reality ]]; then choose_port 443 || return; else choose_port 8388 || return; [[ $PORT != 443 ]] || return 1; fi
      change_data --arg k "$kind" --arg id "$id" --argjson p "$PORT" '(.[$k][]|select(.id==$id)|.port)=$p';;
    cipher)
      choose_method || return
      change_data --arg id "$id" --arg m "$METHOD" --arg p "$PASS" '(.ss[]|select(.id==$id))|=(.method=$m|.password=$p)';;
    password)
      method=$(jq -r --arg id "$id" '.ss[]|select(.id==$id)|.method' "$DATA")
      if [[ $method == 2022-blake3-aes-128-gcm ]]; then pass=$(sing-box generate rand --base64 16)
      elif [[ $method == 2022-blake3-aes-256-gcm ]]; then pass=$(sing-box generate rand --base64 32)
      else pass=$(openssl rand -hex 24); fi
      change_data --arg id "$id" --arg p "$pass" '(.ss[]|select(.id==$id)|.password)=$p';;
    uuid)
      uuid=$(sing-box generate uuid)
      change_data --arg id "$id" --arg u "$uuid" '(.reality[]|select(.id==$id)|.uuid)=$u';;
    keys)
      keys=$(sing-box generate reality-keypair); priv=$(awk '/PrivateKey:/{print $2}' <<< "$keys"); pub=$(awk '/PublicKey:/{print $2}' <<< "$keys")
      change_data --arg id "$id" --arg priv "$priv" --arg pub "$pub" '(.reality[]|select(.id==$id))|=(.private_key=$priv|.public_key=$pub)';;
    sid)
      sid=$(openssl rand -hex 8)
      change_data --arg id "$id" --arg sid "$sid" '(.reality[]|select(.id==$id)|.sid)=$sid';;
    sni)
      input '输入新 SNI 域名: '; sni=$REPLY
      valid_domain "$sni" || return 1
      local d; d=$(website_domain)
      openssl x509 -in "/etc/letsencrypt/live/$d/fullchain.pem" -noout -checkhost "$sni" | grep -q 'does match certificate' || { echo '证书不匹配；先部署该域名证书'; return 1; }
      echo | openssl s_client -connect 127.0.0.1:8443 -servername "$sni" -verify_hostname "$sni" -verify_return_error 2>/dev/null | grep -q 'Verify return code: 0 (ok)' || { echo 'Caddy HTTPS 验证失败'; return 1; }
      change_data --arg id "$id" --arg sni "$sni" '(.reality[]|select(.id==$id)|.sni)=$sni';;
    delete)
      ask "确认删除节点 $id？" || return
      change_data --arg k "$kind" --arg id "$id" '.[$k]|=map(select(.id!=$id))';;
  esac
}
node_menu(){
  local kind=$1 action MENU_CHOICE
  while true; do
    say "===== $kind 节点管理 ====="
    echo '1) 新增节点  2) 查看已安装节点  3) 修改端口'
    if [[ $kind == ss ]]; then echo '4) 修改加密方式  5) 重新生成密码'; else echo '4) 修改 SNI  5) 重新生成 UUID  6) 重新生成密钥  7) 修改 Short ID'; fi
    echo '8) 查看分享链接及二维码  9) 删除指定节点  0) 返回'
    input '请选择: '; MENU_CHOICE=$REPLY
    case $MENU_CHOICE in
      1) if [[ $kind == ss ]]; then new_ss; else new_reality; fi;;
      2) list_nodes;;
      3|4|5|6|7|8|9)
        select_node "$kind" || continue
        case "$MENU_CHOICE" in
          3) modify_node "$kind" port;;
          4) if [[ $kind == ss ]]; then modify_node ss cipher; else modify_node reality sni; fi;;
          5) if [[ $kind == ss ]]; then modify_node ss password; else modify_node reality uuid; fi;;
          6) if [[ $kind == reality ]]; then modify_node reality keys; else echo "SS 无此操作"; fi;;
          7) if [[ $kind == reality ]]; then modify_node reality sid; else echo "SS 无此操作"; fi;;
          8) show_one "$kind" "$NODE";;
          9) modify_node "$kind" delete;;
        esac;;
      0) return;;
      *) echo '无效选择';;
    esac
  done
}
website_menu(){
  while true; do
    say '===== SkyVault Drive 网站管理 ====='
    echo '1) 首次部署网站  2) 更新网站  3) 查看域名和证书'
    echo '4) 检查 HTTPS 握手  5) 删除网站  0) 返回'
    input '请选择: '
    case $REPLY in
      1) site_install;;
      2) site_update;;
      3) init_data; echo "域名：$(website_domain)"; local d; d=$(website_domain); [[ -z $d ]] || openssl x509 -in "/etc/letsencrypt/live/$d/fullchain.pem" -noout -enddate;;
      4) check_site && echo '本机 HTTPS 正常';;
      5)
        init_data
        if [[ $(count reality) != 0 ]]; then echo '仍有 REALITY 节点依赖网站，请先删除这些节点'; continue; fi
        ask '确认删除网站、Caddy 配置及本项目证书？' || continue
        local d; d=$(website_domain)
        [[ -n $d ]] || { echo '尚未部署'; continue; }
        systemctl stop caddy || true
        certbot delete --cert-name "$d" --non-interactive || true
        rm -rf "$SITE" "$BASE/tls"; rm -f "$CADDY" /etc/letsencrypt/renewal-hooks/deploy/skybox-reload.sh
        local tmp; tmp=$(mktemp); jq '.website=null' "$DATA" > "$tmp"; cp "$tmp" "$DATA"; rm -f "$tmp"
        echo '网站已删除';;
      0) return;;
    esac
  done
}
export_nodes(){
  init_data
  say '1) 全部分享链接  2) Mihomo/Clash Meta JSON  3) sing-box 客户端 JSON'
  input '请选择: '
  case $REPLY in
    1) show_all;;
    2)
      jq '{proxies:([.ss[]|{name:.id,type:"ss",server:"请替换为VPS公网IP或灰云域名",port:.port,cipher:.method,password:.password}]+[.reality[]|{name:.id,type:"vless",server:"请替换为VPS公网IP或灰云域名",port:.port,uuid:.uuid,network:"tcp",tls:true,servername:.sni,client_fingerprint:"chrome",flow:"xtls-rprx-vision",reality_opts:{"public-key":.public_key,"short-id":.sid}}])}' "$DATA";;
    3)
      jq '{outbounds:([.ss[]|{type:"shadowsocks",tag:.id,server:"请替换为VPS公网IP或灰云域名",server_port:.port,method:.method,password:.password}]+[.reality[]|{type:"vless",tag:.id,server:"请替换为VPS公网IP或灰云域名",server_port:.port,uuid:.uuid,flow:"xtls-rprx-vision",tls:{enabled:true,server_name:.sni,utls:{enabled:true,fingerprint:"chrome"},reality:{enabled:true,public_key:.public_key,short_id:.sid}}}])}' "$DATA";;
  esac
  echo '以上配置包含凭据，请妥善保管。'
}
status(){
  for svc in sing-box caddy certbot.timer; do printf '%s: ' "$svc"; systemctl is-active "$svc" 2>/dev/null || true; done
  list_nodes
  ss -ltnup | grep -E ':(443|8443|80)\b' || true
}
full_uninstall(){
  say '危险：将删除 SkyBox 节点、网站、证书、配置及本脚本安装的软件。'
  ask '确认彻底卸载？' || return
  input '请输入 DELETE 再次确认: '
  [[ $REPLY == DELETE ]] || { echo '已取消'; return; }
  local d=''; [[ ! -f $DATA ]] || d=$(website_domain)
  systemctl disable --now sing-box caddy 2>/dev/null || true
  if [[ -n $d ]]; then certbot delete --cert-name "$d" --non-interactive || true; fi
  rm -f /etc/letsencrypt/renewal-hooks/deploy/skybox-reload.sh
  if [[ -f $BASE/installed-sing-box ]]; then apt-get purge -y sing-box || true; fi
  if [[ -f $BASE/installed-caddy ]]; then apt-get purge -y caddy || true; fi
  if [[ -f $BASE/installed-certbot ]]; then apt-get purge -y certbot || true; fi
  if [[ -f $BASE/installed-sing-box ]]; then rm -rf /etc/sing-box; fi
  rm -rf "$SITE" "$BASE"
  # Only delete Caddy configuration created by this project.
  if [[ -f $CADDY ]] && grep -q "$SITE" "$CADDY"; then rm -f "$CADDY"; fi
  rm -f /usr/local/bin/sk /usr/local/bin/skybox
  echo '已清理 SkyBox。未强制清空系统日志、共享依赖或其他项目文件。'
  exit 0
}
install_shortcuts(){
  local self; self=$(readlink -f "$0")
  [[ -f $self ]] || return
  [[ $self == /usr/local/bin/sk ]] || install -m 700 "$self" /usr/local/bin/sk
  [[ $self == /usr/local/bin/skybox ]] || install -m 700 "$self" /usr/local/bin/skybox
}
ensure_tools
init_data
install_shortcuts
while true; do
  say '========== SkyBox 节点管理 =========='
  echo '1) Shadowsocks 节点管理'
  echo '2) SkyVault Drive 网站管理'
  echo '3) VLESS-REALITY 节点管理'
  echo '4) 查看全部节点 / 分享链接 / 导出配置'
  echo '5) 查看服务状态'
  echo '6) 查看运行日志'
  echo '7) 重启服务'
  echo '8) 完全卸载（节点 + 网站 + 证书 + 软件）'
  echo '0) 退出'
  input '请选择: '
  case $REPLY in
    1) node_menu ss;;
    2) website_menu;;
    3) node_menu reality;;
    4) export_nodes;;
    5) status;;
    6) journalctl -u sing-box -u caddy --no-pager -n 80;;
    7) systemctl restart sing-box caddy 2>/dev/null || true; status;;
    8) full_uninstall;;
    0) exit 0;;
    *) echo '无效选择';;
  esac
done
