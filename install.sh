#!/usr/bin/env bash
# vps-proxy installer: VLESS + XHTTP + TLS behind nginx, with a decoy website.
# Run as root on a clean Debian 12+/Ubuntu 22.04+ VPS:
#   bash install.sh
# Every question can be answered in advance with an environment variable
# (see README, section "Установка без вопросов").
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR=/etc/vps-proxy
STATE_FILE=$STATE_DIR/state.env
CERT_DIR=$STATE_DIR/cert
XRAY_CONFIG=/usr/local/etc/xray/config.json
XRAY_BIN=/usr/local/bin/xray
XRAY_PORT=10443
XRAY_CDN_PORT=10444   # CDN_ENCRYPTION=yes: inbound for the CDN profile, VLESS Encryption on
WARP_PORT=40000
SITE_ROOT=/var/www/vps-proxy
SUB_ROOT=/var/www/vps-proxy-sub
ACME_ROOT=/var/www/acme
NGINX_CONF=/etc/nginx/sites-available/vps-proxy.conf
ACME_HOME=/root/.acme.sh
XRAY_INSTALL_URL=https://github.com/XTLS/Xray-install/raw/main/install-release.sh

c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_bold=$'\e[1m'; c_off=$'\e[0m'
info() { printf '%s==>%s %s\n' "$c_grn" "$c_off" "$*"; }
warn() { printf '%s[!]%s %s\n' "$c_yel" "$c_off" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$c_red" "$c_off" "$*" >&2; exit 1; }
trap 'die "Ошибка в строке $LINENO: $BASH_COMMAND. Исправьте причину и запустите установку ещё раз: шаги безопасно повторять, ключи сохранятся. Сменить домен/токен: RECONFIGURE=1 bash install.sh"' ERR

# ---------- helpers ----------

have_tty() { [[ -r /dev/tty && -w /dev/tty ]] && { : </dev/tty; } 2>/dev/null; }

# ask VAR "question" "default": keeps VAR if it is already set in the environment.
ask() {
  local var=$1 question=$2 default=${3-} answer
  if [[ -n "${!var+x}" ]]; then return 0; fi
  if [[ "${NONINTERACTIVE:-0}" == 1 ]] || ! have_tty; then
    printf -v "$var" '%s' "$default"; return 0
  fi
  if [[ -n "$default" ]]; then
    read -r -p "$question [$default]: " answer </dev/tty || true
  else
    read -r -p "$question: " answer </dev/tty || true
  fi
  printf -v "$var" '%s' "${answer:-$default}"
}

ask_secret() {
  local var=$1 question=$2 answer
  if [[ -n "${!var+x}" ]]; then return 0; fi
  if [[ "${NONINTERACTIVE:-0}" == 1 ]] || ! have_tty; then printf -v "$var" '%s' ""; return 0; fi
  read -r -s -p "$question: " answer </dev/tty || true
  echo >/dev/tty
  printf -v "$var" '%s' "$answer"
}

is_yes() { [[ "${1,,}" =~ ^(y|yes|д|да|1|true)$ ]]; }

ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]; }

apt_get() {
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 -y -q "$@"
}

is_ipv4() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }

save_state() {
  install -d -m 700 "$STATE_DIR"
  local tmp; tmp=$(mktemp "$STATE_DIR/.state.XXXXXX")
  {
    echo "# vps-proxy settings. Written by install.sh, read by proxyctl."
    local v
    for v in MODE HOST CDN_HOST SERVER_IP XHTTP_PATH SUB_PATH RU_TRAFFIC CLIENT_ROUTING CF_TOKEN CF_ZONE_ID CDN_ENCRYPTION CDN_PATH VLESS_DEC VLESS_ENC INSTALLED_AT; do
      printf '%s=%q\n' "$v" "${!v-}"
    done
  } >"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$STATE_FILE"
}

# ---------- Cloudflare API ----------

cf_api() { # method path [json]
  local out
  # The token goes through a header file, so it never shows up in the process list.
  out=$(curl -sS -X "$1" "${CF_API_BASE:-https://api.cloudflare.com/client/v4}$2" \
    -H @<(printf 'Authorization: Bearer %s\n' "$CF_TOKEN") -H 'Content-Type: application/json' \
    ${3:+--data "$3"}) || return 1
  if [[ "$(jq -r '.success' <<<"$out" 2>/dev/null || true)" != true ]]; then
    warn "Cloudflare API: $(jq -c '.errors' <<<"$out" 2>/dev/null || echo "$out")"
    return 1
  fi
  printf '%s' "$out"
}

cf_find_zone() { # domain -> zone id; walks up the labels: a.b.example.com -> b.example.com -> example.com
  local name=$1 id
  while [[ "$name" == *.* ]]; do
    id=$(cf_api GET "/zones?name=$name" | jq -r '.result[0].id // empty') || return 1
    if [[ -n "$id" ]]; then printf '%s' "$id"; return 0; fi
    name=${name#*.}
  done
  return 1
}

cf_upsert_a_record() { # name proxied(true|false)
  local name=$1 proxied=$2 rec rec_id body
  rec=$(cf_api GET "/zones/$CF_ZONE_ID/dns_records?type=A&name=$name") || return 1
  rec_id=$(jq -r '.result[0].id // empty' <<<"$rec")
  body=$(jq -nc --arg n "$name" --arg ip "$SERVER_IP" --argjson p "$proxied" \
    '{type:"A", name:$n, content:$ip, ttl:1, proxied:$p, comment:"vps-proxy"}')
  if [[ -n "$rec_id" ]]; then
    cf_api PUT "/zones/$CF_ZONE_ID/dns_records/$rec_id" "$body" >/dev/null || return 1
  else
    cf_api POST "/zones/$CF_ZONE_ID/dns_records" "$body" >/dev/null || return 1
  fi
  local aaaa
  aaaa=$(cf_api GET "/zones/$CF_ZONE_ID/dns_records?type=AAAA&name=$name" | jq -r '.result | length')
  if [[ "${aaaa:-0}" != 0 ]]; then
    warn "У $name есть AAAA-запись (IPv6). Если она ведёт не на этот сервер — удалите её в панели Cloudflare."
  fi
}

# ---------- steps ----------

check_system() {
  [[ $EUID -eq 0 ]] || die "Запустите от root: sudo bash install.sh"
  [[ -r /etc/os-release ]] || die "Не удалось определить систему."
  # shellcheck disable=SC1091
  . /etc/os-release
  case "$ID" in
    debian) ver_ge "${VERSION_ID:-0}" 12 || die "Нужен Debian 12 или новее (сейчас $PRETTY_NAME)." ;;
    ubuntu) ver_ge "${VERSION_ID:-0}" 22.04 || die "Нужна Ubuntu 22.04 или новее (сейчас $PRETTY_NAME)." ;;
    *) die "Поддерживаются только Debian 12+ и Ubuntu 22.04+ (сейчас $PRETTY_NAME)." ;;
  esac
  case "$(uname -m)" in x86_64|aarch64) ;; *) die "Поддерживаются только процессоры x86_64 и arm64." ;; esac
  command -v systemctl >/dev/null || die "Нужен systemd."
  [[ -f "$SCRIPT_DIR/proxyctl" ]] || die "Рядом с install.sh нет файла proxyctl. Скачайте репозиторий целиком (см. README)."
}

install_packages() {
  info "Ставлю пакеты (nginx, jq, qrencode, ufw, fail2ban)…"
  apt_get update
  apt_get install --no-install-recommends \
    ca-certificates curl jq openssl nginx qrencode ufw fail2ban python3-systemd cron unzip gnupg lsb-release iproute2 idn2
}

detect_ip() {
  if [[ -z "${SERVER_IP:-}" ]]; then
    SERVER_IP=$(curl -4 -fsS --max-time 10 https://api.ipify.org || curl -4 -fsS --max-time 10 https://ifconfig.me || true)
  fi
  is_ipv4 "${SERVER_IP:-}" || die "Не удалось узнать внешний IPv4 сервера. Укажите его явно: SERVER_IP=1.2.3.4 bash install.sh"
  info "Внешний IP сервера: $SERVER_IP"
}

check_ports() {
  command -v ss >/dev/null || return 0
  local port users
  for port in 80 443; do
    users=$(ss -Htlnp "sport = :$port" 2>/dev/null | grep -oE '"[^"]+"' | tr -d '"' | sort -u | tr '\n' ' ' || true)
    if [[ -n "$users" && "$users" != "nginx " ]]; then
      die "Порт $port уже занят: $users. Нужен чистый VPS или освободите порт."
    fi
  done
}

choose_mode() {
  if [[ ${MODE:-} == ip ]]; then
    die "Режим без домена больше не поддерживается: подключение без имени сайта (SNI) заметнее, а сервер не может отклонять чужие подключения. Заведите домен (подойдёт бесплатный поддомен DuckDNS — см. README) и запустите: RECONFIGURE=1 bash install.sh"
  fi
  if [[ -n "${MODE:-}" && -n "${HOST:-}" ]]; then
    info "Повторный запуск: оставляю адрес $HOST (режим $MODE)."
    return
  fi
  echo
  echo "${c_bold}Адрес сервера — домен.${c_off} Лучше всего свой домен на Cloudflare: тогда у каждого будет ещё и"
  echo "запасной профиль через Cloudflare CDN. Подойдёт и бесплатный поддомен (DuckDNS, Dynu), который уже указывает на $SERVER_IP."
  echo
  ask DOMAIN "Домен или поддомен для прокси (например sync.example.com)" ""
  DOMAIN=${DOMAIN,,}; DOMAIN=${DOMAIN#http://}; DOMAIN=${DOMAIN#https://}; DOMAIN=${DOMAIN%%/*}; DOMAIN=${DOMAIN%.}
  if [[ -z "$DOMAIN" ]]; then
    die "Нужен домен: без него подключение заметнее и сервер не может отклонять чужие подключения. Нет своего — заведите бесплатный поддомен (DuckDNS, 2 минуты, см. README, шаг 2) и запустите установку ещё раз."
  fi
  if is_ipv4 "$DOMAIN"; then
    die "Нужен домен, а не IP-адрес. Нет своего — заведите бесплатный поддомен (DuckDNS, 2 минуты, см. README, шаг 2)."
  fi
  if [[ "$DOMAIN" == *[![:ascii:]]* ]] && command -v idn2 >/dev/null; then
    DOMAIN=$(LC_ALL=C.UTF-8 idn2 "$DOMAIN") || die "Не удалось разобрать домен: $DOMAIN"   # пример.рф -> xn--e1afmkfd.xn--p1ai
  fi
  [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+([a-z]{2,}|xn--[a-z0-9-]+)$ ]] || die "Это не похоже на домен: $DOMAIN"
  HOST=$DOMAIN
  ask_secret CF_TOKEN "API-токен Cloudflare (Enter — домен не на Cloudflare, A-запись создам сам вручную)"
  if [[ -n "$CF_TOKEN" ]]; then MODE=cloudflare; else MODE=domain; fi
}

setup_dns() {
  case "$MODE" in
    cloudflare)
      info "Cloudflare: ищу зону для $HOST…"
      CF_ZONE_ID=$(cf_find_zone "$HOST") || die "Токен не видит зону для $HOST. Проверьте, что домен добавлен в Cloudflare (статус Active) и у токена есть права Zone · DNS · Edit и Zone · Zone · Read на эту зону. Потом: RECONFIGURE=1 bash install.sh"
      local zone status
      zone=$(cf_api GET "/zones/$CF_ZONE_ID") || die "Не удалось прочитать зону в Cloudflare (права токена?)."
      status=$(jq -r '.result.status' <<<"$zone")
      if [[ $status != active ]]; then
        die "Домен $(jq -r '.result.name' <<<"$zone") добавлен в Cloudflare, но ещё не активен (статус: $status).
    У регистратора домена замените NS-серверы на:
      $(jq -r '.result.name_servers | join("\n      ")' <<<"$zone")
    Обычно это занимает 10–30 минут (иногда до суток); Cloudflare пришлёт письмо, когда домен станет Active.
    Потом запустите установку ещё раз той же командой."
      fi
      # Second name for the backup profile through Cloudflare CDN, always one level under the zone:
      # Cloudflare's free certificate covers only *.zone.
      local zone_name; zone_name=$(jq -r '.result.name' <<<"$zone")
      if [[ -z "${CDN_HOST:-}" ]]; then
        if [[ $HOST == "$zone_name" ]]; then CDN_HOST="cdn.$zone_name"; else CDN_HOST="${HOST%%.*}-cdn.$zone_name"; fi
      fi
      cf_upsert_a_record "$HOST" false || die "Не удалось создать A-запись $HOST → $SERVER_IP (права токена?). Потом: RECONFIGURE=1 bash install.sh"
      cf_upsert_a_record "$CDN_HOST" true || die "Не удалось создать A-запись $CDN_HOST (права токена?). Потом: RECONFIGURE=1 bash install.sh"
      info "DNS готов: $HOST → $SERVER_IP напрямую, $CDN_HOST → через Cloudflare CDN."
      # The CDN profile needs Cloudflare to talk HTTPS to the server ("Full" or "Full (strict)").
      # This setting is zone-wide, so it is changed only when it is "Off"/"Flexible", which break it anyway.
      local ssl_mode
      ssl_mode=$(cf_api GET "/zones/$CF_ZONE_ID/settings/ssl" 2>/dev/null | jq -r '.result.value // empty' || true)
      case "$ssl_mode" in
        full|strict) info "Cloudflare: режим SSL «$ssl_mode» подходит, не трогаю." ;;
        off|flexible)
          if cf_api PATCH "/zones/$CF_ZONE_ID/settings/ssl" '{"value":"strict"}' >/dev/null 2>&1; then
            info "Cloudflare: режим SSL был «$ssl_mode», включил «Full (strict)» (это настройка всего домена)."
          else
            CF_SSL_MANUAL=1
          fi ;;
        *) CF_SSL_MANUAL=1 ;;
      esac
      ;;
    domain)
      local resolved
      resolved=$(getent ahostsv4 "$HOST" | awk 'NR==1{print $1}' || true)
      if [[ "$resolved" != "$SERVER_IP" ]]; then
        die "Домен $HOST указывает на '${resolved:-ничего}', а должен на $SERVER_IP. Создайте A-запись у регистратора, подождите 5–10 минут и запустите установку ещё раз. Если домен на Cloudflare с «оранжевым облаком» — укажите токен (RECONFIGURE=1 bash install.sh) или переключите запись на «серое облако». Ошиблись в домене: RECONFIGURE=1 bash install.sh"
      fi
      ;;
  esac
}

tune_kernel() {
  info "Включаю BBR и буферы TCP…"
  cat >/etc/sysctl.d/99-vps-proxy.conf <<'EOF'
# vps-proxy: BBR keeps speed up on long lossy routes (typical for cross-border traffic).
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
EOF
  modprobe tcp_bbr 2>/dev/null || true
  sysctl -q -p /etc/sysctl.d/99-vps-proxy.conf || warn "Часть настроек ядра не применилась (на некоторых VPS это запрещено) — не страшно."
}

# The latest Xray release straight from GitHub's "latest/download" link: unlike the official
# installer's version lookup, it does not use the GitHub API, whose per-IP limit (403) shared
# hosting and CI addresses hit. The SHA2-256 from the release's .dgst file is checked.
download_xray_zip() { # destination
  local name url want got
  case "$(uname -m)" in
    x86_64) name=Xray-linux-64.zip ;;
    aarch64) name=Xray-linux-arm64-v8a.zip ;;
    *) return 1 ;;
  esac
  url="https://github.com/XTLS/Xray-core/releases/latest/download/$name"
  curl -fsSL --retry 4 --retry-delay 5 --retry-all-errors -o "$1" "$url" || return 1
  want=$(curl -fsSL --retry 4 --retry-delay 5 --retry-all-errors "$url.dgst" | awk -F'= *' '$1=="SHA2-256" {print $2; exit}' || true)
  got=$(sha256sum "$1" | cut -d' ' -f1)
  [[ -n $want && $got == "$want" ]]
}

install_xray() {
  info "Ставлю Xray-core (официальный скрипт XTLS/Xray-install)…"
  local script zip; script=$(mktemp); zip=$(mktemp --suffix=.zip)
  curl -fsSL --retry 4 --retry-delay 5 --retry-all-errors "$XRAY_INSTALL_URL" -o "$script"
  if download_xray_zip "$zip"; then
    bash "$script" install --local "$zip" --without-logfiles
  else
    warn "Прямая загрузка Xray не удалась — пробую обычным способом официального скрипта."
    bash "$script" install --without-logfiles
  fi
  rm -f "$zip"
  info "Обновляю базы geoip/geosite (полные версии)…"
  bash "$script" update-geodata || warn "Не удалось обновить geodata, оставляю встроенные."
  rm -f "$script"
}

# CDN_ENCRYPTION=yes: the CDN profile gets VLESS Encryption on top of TLS, so the CDN, which
# terminates TLS, sees only random bytes. Keys and path are made once and kept in state.env.
gen_cdn_encryption() {
  [[ $CDN_ENCRYPTION == yes ]] || return 0
  if [[ -z "${CDN_PATH:-}" ]]; then CDN_PATH="/api/$(openssl rand -hex 3)/$(openssl rand -hex 8)"; fi
  if [[ -n "${VLESS_DEC:-}" && -n "${VLESS_ENC:-}" ]]; then return 0; fi
  local out x25519
  out=$("$XRAY_BIN" vlessenc 2>/dev/null || true)
  # Two key pairs are printed; X25519 keeps links short (the handshake is post-quantum either way).
  x25519=$(awk '/^Authentication: X25519/ {f=1; next} /^Authentication:/ {f=0} f' <<<"$out")
  VLESS_DEC=$(sed -n 's/.*"decryption": *"\([^"]*\)".*/\1/p' <<<"$x25519" | sed -n 1p)
  VLESS_ENC=$(sed -n 's/.*"encryption": *"\([^"]*\)".*/\1/p' <<<"$x25519" | sed -n 1p)
  if [[ $VLESS_DEC != mlkem768x25519plus.native.* || $VLESS_ENC != mlkem768x25519plus.native.* ]]; then
    VLESS_DEC='' VLESS_ENC=''
    CDN_ENCRYPTION=no
    warn "Xray не выдал ключи шифрования (xray vlessenc). Запасной профиль остаётся без дополнительного шифрования, всё остальное работает. Сообщите об этом: https://github.com/ART1KZ/vps-proxy/issues"
    return 0
  fi
  # "random": the whole stream looks like random bytes, with no recognisable handshake.
  VLESS_DEC=${VLESS_DEC/.native./.random.}
  VLESS_ENC=${VLESS_ENC/.native./.random.}
}

gen_path() {
  if [[ -z "${XHTTP_PATH:-}" ]]; then
    XHTTP_PATH="/api/$(openssl rand -hex 3)/$(openssl rand -hex 8)"
  fi
  if [[ -z "${SUB_PATH:-}" ]]; then
    SUB_PATH="/$(openssl rand -hex 6)/"
  fi
}

pick() { local a=("$@"); printf '%s' "${a[RANDOM % ${#a[@]}]}"; }

# A small, ordinary-looking website, different on every install (name, colours, layout, wording),
# so servers built from this repo cannot be found by fetching "/" and matching one template.
# Replace /var/www/vps-proxy with your own site any time — the installer never overwrites it.
write_decoy_site() {
  install -d -m 755 "$SITE_ROOT" "$ACME_ROOT"
  if [[ -f "$SITE_ROOT/index.html" ]]; then return 0; fi
  local brand noun tagline accent bg fg font layout year about1 about2 cta email
  brand="$(pick Nord Lumen Atlas Quill Ember Harbor Pine Cobalt Fable Orbit Tidal Marble Kestrel Juniper Basalt Meridian)$(pick Works Labs Studio Cloud Systems Data Point Base Stack Forge Hub Line)"
  noun=$(pick "file sync" "photo backup" "team notes" "build cache" "document storage" "media library" "form builder" "status monitoring" "invoice archive" "design assets")
  tagline=$(pick "Simple $noun for small teams" "Your $noun, without the hassle" "Reliable $noun since $((2014 + RANDOM % 9))" "Private $noun for people who care" "Fast, quiet $noun")
  accent=$(pick "#2563eb" "#0d9488" "#7c3aed" "#db2777" "#ea580c" "#16a34a" "#0891b2" "#4f46e5" "#b45309")
  if (( RANDOM % 2 )); then bg="#ffffff"; fg="#1f2937"; else bg="#0f172a"; fg="#e2e8f0"; fi
  font=$(pick "system-ui,-apple-system,'Segoe UI',Roboto,sans-serif" "Georgia,'Times New Roman',serif" "'Helvetica Neue',Arial,sans-serif" "ui-rounded,'SF Pro Rounded',system-ui,sans-serif")
  year=$(date +%Y)
  about1=$(pick "We keep things small on purpose: fewer features, fewer surprises." "Built and run by a tiny team that answers its own email." "No trackers, no ads, no dark patterns." "Everything is encrypted in transit and at rest.")
  about2=$(pick "Accounts are invite-only while we finish the beta." "Sign in with the desktop or mobile app." "New sign-ups are paused for maintenance this month." "Contact us if your company needs a private instance.")
  cta=$(pick "Sign in" "Open app" "Customer login" "Get started")
  email="hello@$(tr '[:upper:]' '[:lower:]' <<<"$brand").$(pick com io net app)"
  layout=$((RANDOM % 3))

  local body
  case $layout in
    0) body="<header><b>$brand</b><nav><a href=\"#features\">Features</a><a href=\"#about\">About</a><a class=\"btn\" href=\"#\">$cta</a></nav></header>
<section class=\"hero\"><h1>$tagline</h1><p>$about1</p></section>
<section id=\"features\" class=\"grid\"><div><h3>Sync</h3><p>Changes show up everywhere in seconds.</p></div><div><h3>History</h3><p>Go back to any version from the last 30 days.</p></div><div><h3>Sharing</h3><p>Share a link, revoke it whenever you like.</p></div></section>
<section id=\"about\"><p>$about2</p></section>" ;;
    1) body="<main class=\"card\"><h1>$brand</h1><p class=\"muted\">$tagline</p><p>$about2</p><p><a class=\"btn\" href=\"#\">$cta</a></p></main>" ;;
    2) body="<header><b>$brand</b><a class=\"btn\" href=\"#\">$cta</a></header>
<section class=\"hero\"><h1>$tagline</h1></section>
<section><h2>Why $brand</h2><ul><li>$about1</li><li>Works on phones, tablets and computers.</li><li>$about2</li></ul></section>" ;;
  esac

  cat >"$SITE_ROOT/index.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="description" content="$tagline">
<title>$brand — $noun</title>
<style>
body{margin:0;font-family:$font;background:$bg;color:$fg;line-height:1.6}
header{display:flex;justify-content:space-between;align-items:center;padding:1.2rem 2rem}
nav a{margin-left:1.2rem;color:inherit;text-decoration:none}
.btn{background:$accent;color:#fff!important;padding:.5rem 1rem;border-radius:.5rem;text-decoration:none}
.hero{padding:4rem 2rem;max-width:48rem}
.hero h1{font-size:2.4rem;margin:0 0 1rem}
section{padding:1rem 2rem;max-width:60rem}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(14rem,1fr));gap:1.5rem}
.card{max-width:26rem;margin:15vh auto;padding:2rem;text-align:center}
.muted{opacity:.7}
footer{padding:2rem;opacity:.6;font-size:.9rem}
</style>
</head>
<body>
$body
<footer>&copy; $year $brand · <a href="mailto:$email" style="color:inherit">$email</a></footer>
</body>
</html>
EOF
  printf 'User-agent: *\nDisallow:\n' >"$SITE_ROOT/robots.txt"
}

nginx_version() { nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1; }

# One HTTPS virtual host. $1 = server_name (or "_"), $2 = "direct" | "cdn", $3 = extra listen flags.
# direct: clients speak HTTP/2 to nginx, nginx speaks h2c to Xray (grpc_pass).
# cdn:    Cloudflare talks to the origin over HTTP/1.1, so the tunnel goes through
#         proxy_pass with buffering off — the same as the author's production CDN vhost.
emit_vhost() {
  local name=$1 kind=$2 flags=$3 tunnel_path=$XHTTP_PATH upstream=vps_proxy_http
  if [[ $kind == cdn && ${CDN_ENCRYPTION:-no} == yes ]]; then tunnel_path=$CDN_PATH upstream=vps_proxy_cdn_enc; fi
  echo "server {"
  listen 443 " ssl$http2_listen$flags"
  echo "    server_name $name;"
  [[ -n "$http2_line" ]] && echo "$http2_line"
  cat <<EOF
    server_tokens off;

    ssl_certificate $CERT_DIR/fullchain.pem;
    ssl_certificate_key $CERT_DIR/key.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    root $SITE_ROOT;
    index index.html;

    # Long-lived connections: XHTTP sends many requests over one connection.
    client_header_timeout 1m;
    keepalive_timeout 24h;
    keepalive_requests 1000000;
$keepalive_time
    http2_max_concurrent_streams 2048;
    http2_body_preread_size 512k;

    location ^~ /.well-known/acme-challenge/ { root $ACME_ROOT; default_type text/plain; }

    # Subscriptions: one link per person that imports all their profiles. Random path, no listing.
    location ^~ $SUB_PATH {
        alias $SUB_ROOT/;
        default_type text/plain;
        add_header Cache-Control "no-store" always;
        # Name and refresh period of the subscription in Happ / v2RayTun.
        add_header profile-title "base64:$(printf 'vps-proxy · %s' "${CDN_HOST:-$HOST}" | base64 -w0)" always;
        add_header profile-update-interval 12 always;
        # Routing rules for the app that asked (see client-routing.conf); empty = no header.
        add_header routing \$vps_proxy_routing always;
        access_log off;
    }

    # The tunnel. Only clients that know this secret path reach Xray.
    location $tunnel_path {
        access_log off;
        client_max_body_size 0;
        client_body_timeout 24h;
EOF
  if [[ $kind == direct ]]; then
    cat <<EOF
        grpc_read_timeout 24h;
        grpc_send_timeout 24h;
        grpc_socket_keepalive on;
        grpc_buffer_size 2m;
        grpc_set_header Host \$host;
        grpc_pass grpc://vps_proxy_h2c;
EOF
  else
    cat <<EOF
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Connection "";
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 24h;
        proxy_send_timeout 24h;
        proxy_socket_keepalive on;
        proxy_pass http://$upstream;
EOF
  fi
  cat <<EOF
    }

    # Everyone else sees an ordinary website.
    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
}

# $1 = "bootstrap" (port 80 only, to get a certificate) or "full"
write_nginx() {
  local stage=$1 ver v6=0 http2_listen="" http2_line="" keepalive_time=""
  ver=$(nginx_version)
  [[ -f /proc/net/if_inet6 ]] && v6=1
  if ver_ge "$ver" 1.25.1; then http2_line="    http2 on;"; else http2_listen=" http2"; fi
  if ver_ge "$ver" 1.19.10; then keepalive_time="    keepalive_time 24h;"; fi
  # Before 1.19.7, HTTP/2 connections ignore keepalive_* and use these instead.
  if ! ver_ge "$ver" 1.19.7; then keepalive_time="    http2_idle_timeout 24h;
    http2_max_requests 1000000;"; fi

  listen() { # port extra
    echo "    listen $1$2;"
    if [[ $v6 == 1 ]]; then echo "    listen [::]:$1$2;"; fi
  }

  {
    echo "# Managed by vps-proxy (install.sh). Re-running the installer overwrites this file."
    echo "server {"
    listen 80 " default_server"
    echo "    server_name _;"
    echo "    server_tokens off;"
    echo "    location ^~ /.well-known/acme-challenge/ { root $ACME_ROOT; default_type text/plain; }"
    echo "    location / { return 301 https://\$host\$request_uri; }"
    echo "}"
    if [[ $stage == full ]]; then
      # Per-app routing rules for subscriptions; written by "proxyctl update-routing".
      echo "include $STATE_DIR/client-routing.conf;"
      # Separate pools: h2c and HTTP/1.1 connections to Xray must never be mixed.
      echo "upstream vps_proxy_h2c { server 127.0.0.1:$XRAY_PORT; keepalive 32; }"
      echo "upstream vps_proxy_http { server 127.0.0.1:$XRAY_PORT; keepalive 32; }"
      if [[ ${CDN_ENCRYPTION:-no} == yes ]]; then
        echo "upstream vps_proxy_cdn_enc { server 127.0.0.1:$XRAY_CDN_PORT; keepalive 32; }"
      fi
      # SNI is required: a handshake without our name (bare IP, scanners, foreign names)
      # gets no certificate and no page.
      echo "server {"
      listen 443 " ssl$http2_listen default_server"
      if ver_ge "$ver" 1.19.4; then
        echo "    ssl_reject_handshake on;"
      else
        echo "    ssl_certificate $CERT_DIR/dummy.pem;"
        echo "    ssl_certificate_key $CERT_DIR/dummy.key;"
        echo "    return 444;"
      fi
      echo "    server_name _;"
      echo "    server_tokens off;"
      echo "}"
      emit_vhost "$HOST" direct ""
      if [[ -n "${CDN_HOST:-}" ]]; then emit_vhost "$CDN_HOST" cdn ""; fi
    fi
  } >"$NGINX_CONF.new"

  if [[ -f "$NGINX_CONF" ]]; then cp -p "$NGINX_CONF" "$NGINX_CONF.prev"; fi
  mv "$NGINX_CONF.new" "$NGINX_CONF"
  ln -sf "$NGINX_CONF" /etc/nginx/sites-enabled/vps-proxy.conf
  rm -f /etc/nginx/sites-enabled/default
  if ! nginx -t 2>/tmp/vps-proxy-nginx.err; then
    cat /tmp/vps-proxy-nginx.err >&2
    if [[ -f "$NGINX_CONF.prev" ]]; then mv "$NGINX_CONF.prev" "$NGINX_CONF"; else rm -f /etc/nginx/sites-enabled/vps-proxy.conf; fi
    die "nginx не принял конфигурацию (прежняя оставлена). Если на сервере уже есть другие сайты — нужен чистый VPS."
  fi
  rm -f "$NGINX_CONF.prev"
  systemctl enable --now nginx >/dev/null 2>&1
  systemctl reload nginx
}

# True if the installed certificate covers HOST and is valid for at least one more day.
cert_ok() {
  [[ -s "$CERT_DIR/fullchain.pem" && -s "$CERT_DIR/key.pem" ]] || return 1
  openssl x509 -checkend 86400 -noout -in "$CERT_DIR/fullchain.pem" >/dev/null 2>&1 || return 1
  local name check
  for name in "$HOST" ${CDN_HOST:+"$CDN_HOST"}; do
    check=(-checkhost "$name")
    grep -q ' does match' <<<"$(openssl x509 -noout "${check[@]}" -in "$CERT_DIR/fullchain.pem" 2>/dev/null || true)" || return 1
  done
}

# Returns non-zero if Let's Encrypt refused; the caller decides whether that is fatal.
issue_cert() {
  install -d -m 700 "$CERT_DIR"
  if [[ ! -f "$CERT_DIR/dummy.pem" ]]; then
    openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 3650 \
      -subj "/CN=localhost" -keyout "$CERT_DIR/dummy.key" -out "$CERT_DIR/dummy.pem" 2>/dev/null
  fi

  if [[ "${TEST_SELF_SIGNED:-0}" == 1 ]]; then
    if cert_ok; then return 0; fi
    warn "TEST_SELF_SIGNED=1: выпускаю самоподписанный сертификат. Только для тестов!"
    local san="DNS:$HOST${CDN_HOST:+,DNS:$CDN_HOST}"
    openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 30 \
      -subj "/CN=$HOST" -addext "subjectAltName=$san" \
      -keyout "$CERT_DIR/key.pem" -out "$CERT_DIR/fullchain.pem" 2>/dev/null
    return
  fi

  if [[ ! -x "$ACME_HOME/acme.sh" ]]; then
    info "Ставлю acme.sh (выпуск и продление сертификатов Let's Encrypt)…"
    local tmp; tmp=$(mktemp -d)
    if ! curl -fsSL https://github.com/acmesh-official/acme.sh/archive/refs/heads/master.tar.gz | tar xz -C "$tmp" \
       || ! (cd "$tmp"/acme.sh-master && ./acme.sh --install --home "$ACME_HOME" ${ACME_EMAIL:+--accountemail "$ACME_EMAIL"} >/dev/null); then
      rm -rf "$tmp"
      warn "Не удалось скачать или установить acme.sh (нет доступа к GitHub?). Запустите установку ещё раз чуть позже."
      return 1
    fi
    rm -rf "$tmp"
  fi
  local acme=("$ACME_HOME/acme.sh" --home "$ACME_HOME" --server letsencrypt)
  "${acme[@]}" --upgrade >/dev/null 2>&1 || true

  info "Выпускаю сертификат Let's Encrypt для $HOST…"
  local rc=0
  case "$MODE" in
    cloudflare)
      CF_Token=$CF_TOKEN CF_Zone_ID=$CF_ZONE_ID "${acme[@]}" --issue --dns dns_cf -d "$HOST" -d "$CDN_HOST" --keylength ec-256 || rc=$?
      ;;
    domain)
      "${acme[@]}" --issue --webroot "$ACME_ROOT" -d "$HOST" --keylength ec-256 || rc=$?
      ;;
  esac
  # rc 2 = certificate is still valid, nothing to do.
  if [[ $rc != 0 && $rc != 2 ]]; then
    case "$MODE" in
      cloudflare) warn "Let's Encrypt не выдал сертификат (см. вывод выше). Частая причина: домен в Cloudflare ещё не Active (NS у регистратора не сменились) или у токена нет прав на DNS." ;;
      domain) warn "Let's Encrypt не выдал сертификат (см. вывод выше). Частые причины: порт 80 закрыт в панели хостера; у домена есть AAAA-запись (IPv6), ведущая не сюда." ;;
    esac
    return 1
  fi

  "${acme[@]}" --install-cert -d "$HOST" --ecc \
    --fullchain-file "$CERT_DIR/fullchain.pem" --key-file "$CERT_DIR/key.pem" \
    --reloadcmd "systemctl reload nginx" >/dev/null
}

write_xray_config() {
  local clients='[]'
  if [[ -s "$XRAY_CONFIG" ]]; then
    clients=$(jq -c '[.inbounds[]? | select(.tag=="xhttp-in") | .settings.clients[]?]' "$XRAY_CONFIG") \
      || die "Не могу прочитать $XRAY_CONFIG (он повреждён?). Чтобы не потерять ключи пользователей, ничего не меняю. Почините файл или удалите его, чтобы начать с нуля."
    cp -p "$XRAY_CONFIG" "$XRAY_CONFIG.bak"
  fi

  # Russian sites should not reach the server at all (client routing sends them direct).
  # RU_TRAFFIC decides what happens to the ones that still do: they are never sent from the
  # server's own IP, so Russian services cannot see (and report) it.
  local warp_out='[]' ru_rules='[]' self_rule='[]' ru_target=""
  case "$RU_TRAFFIC" in
    warp)
      warp_out=$(jq -nc --argjson p "$WARP_PORT" '[{tag:"warp", protocol:"socks", settings:{servers:[{address:"127.0.0.1", port:$p}]}}]')
      ru_target=warp ;;
    *) ru_target=block ;;
  esac
  if [[ -n $ru_target ]]; then
    # WARP's local proxy carries TCP only: Russian UDP is always blocked, TCP goes to $ru_target.
    ru_rules=$(jq -nc --arg t "$ru_target" '[
      {type:"field", network:"udp", domain:["geosite:category-ru", "regexp:\\.(ru|su|xn--p1ai)$"], outboundTag:"block"},
      {type:"field", network:"udp", ip:["geoip:ru"], outboundTag:"block"},
      {type:"field", domain:["geosite:category-ru", "regexp:\\.(ru|su|xn--p1ai)$"], outboundTag:$t},
      {type:"field", ip:["geoip:ru"], outboundTag:$t}]')
  fi
  self_rule=$(jq -nc --arg h "$HOST" --arg c "${CDN_HOST:-}" '[{type:"field", domain:(["full:"+$h] + (if $c != "" then ["full:"+$c] else [] end)), outboundTag:"block"}]')

  local tmp; tmp=$(mktemp --suffix=.json)  # Xray picks the config format by extension
  # CDN_ENCRYPTION=yes adds a second inbound for the CDN profile: same users, own path, VLESS Encryption.
  jq -n \
    --argjson port "$XRAY_PORT" --arg path "$XHTTP_PATH" --argjson clients "$clients" \
    --argjson cdn_port "$XRAY_CDN_PORT" --arg cdn_path "${CDN_PATH:-}" --arg dec "${VLESS_DEC:-}" \
    --arg cdn_enc "${CDN_ENCRYPTION:-no}" \
    --argjson warp_out "$warp_out" --argjson ru_rules "$ru_rules" --argjson self_rule "$self_rule" '
  def xhttp_in($tag; $port; $path; $dec):
    {tag: $tag, listen: "127.0.0.1", port: $port, protocol: "vless",
     settings: {clients: $clients, decryption: $dec},
     streamSettings: {network: "xhttp", security: "none",
       xhttpSettings: {path: $path, mode: "auto"}},
     sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}};
  {
    log: {loglevel: "warning", access: "none"},
    inbounds: ([xhttp_in("xhttp-in"; $port; $path; "none")]
      + (if $cdn_enc == "yes" then [xhttp_in("xhttp-cdn-in"; $cdn_port; $cdn_path; $dec)] else [] end)),
    outbounds: ([
      {tag: "direct", protocol: "freedom", streamSettings: {sockopt: {domainStrategy: "UseIPv4"}}},
      {tag: "block", protocol: "blackhole"}
    ] + $warp_out),
    routing: {
      domainStrategy: "IPIfNonMatch",
      rules: ([
        {type: "field", ip: ["geoip:private"], outboundTag: "block"},
        {type: "field", protocol: ["bittorrent"], outboundTag: "block"},
        {type: "field", network: "udp", port: "443", outboundTag: "block"}
      ] + $self_rule + $ru_rules)
    }
  }' >"$tmp"

  /usr/local/bin/xray run -test -format json -config "$tmp" >/tmp/vps-proxy-xray-test.log 2>&1 || { cat /tmp/vps-proxy-xray-test.log >&2; die "Xray не принял сгенерированный конфиг."; }
  install -m 640 -o root -g "$(getent group xray >/dev/null && echo xray || echo root)" "$tmp" "$XRAY_CONFIG"
  rm -f "$tmp"
  systemctl enable xray >/dev/null 2>&1
  systemctl restart xray
}

install_warp() {
  [[ $RU_TRAFFIC == warp ]] || return 0
  if ! command -v warp-cli >/dev/null; then
    info "Ставлю Cloudflare WARP (выход для российских сайтов)…"
    local codename; codename=$(lsb_release -cs)
    if curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg | gpg --yes --dearmor -o /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg \
      && echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ $codename main" \
           >/etc/apt/sources.list.d/cloudflare-client.list \
      && apt_get update && apt_get install cloudflare-warp; then
      :
    else
      rm -f /etc/apt/sources.list.d/cloudflare-client.list
      warn "WARP не поставился (для $codename может не быть пакета). Российские сайты, пришедшие на сервер, будут блокироваться (RU_TRAFFIC=block)."
      RU_TRAFFIC=block; return 0
    fi
  fi
  systemctl enable --now warp-svc >/dev/null 2>&1 || true
  for _ in $(seq 1 15); do warp-cli --accept-tos status >/dev/null 2>&1 && break; sleep 1; done
  if ! { warp-cli --accept-tos registration show >/dev/null 2>&1 || warp-cli --accept-tos registration new >/dev/null; } \
     || ! warp-cli --accept-tos mode proxy >/dev/null \
     || ! warp-cli --accept-tos proxy port "$WARP_PORT" >/dev/null \
     || ! warp-cli --accept-tos connect >/dev/null; then
    warn "WARP не настроился (Cloudflare иногда отказывает в регистрации с IP дата-центров). Продолжаю без него: российские сайты, пришедшие на сервер, будут блокироваться. Попробовать снова: RU_TRAFFIC=warp bash install.sh"
    RU_TRAFFIC=block; return 0
  fi
  for _ in $(seq 1 20); do
    # "|| true": a failed probe is expected while WARP connects; it must not trip the ERR trap.
    if grep -q '^warp=on' <<<"$(curl -fsS --max-time 5 -x "socks5h://127.0.0.1:$WARP_PORT" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"; then
      info "WARP работает."; return 0
    fi
    sleep 2
  done
  warn "WARP установлен, но не отвечает. Пока российские сайты, пришедшие на сервер, будут блокироваться. Попробовать снова: RU_TRAFFIC=warp bash install.sh"
  RU_TRAFFIC=block
}

setup_firewall() {
  if [[ "${SKIP_FIREWALL:-0}" == 1 ]]; then warn "SKIP_FIREWALL=1: firewall не трогаю."; return; fi
  info "Настраиваю firewall (ufw) и fail2ban…"
  local p ssh_ports
  # Every place an SSH port can come from: sshd config, live sshd sockets, our own SSH session, and 22.
  ssh_ports=$( {
      sshd -T 2>/dev/null | awk '$1=="port"{print $2}'
      ss -Htlnp 2>/dev/null | awk '/"sshd"/ {n=split($4,a,":"); print a[n]}'
      systemctl show ssh.socket -p Listen --value 2>/dev/null | grep -oE '[0-9]+ \(Stream\)' | grep -oE '^[0-9]+'
      if [[ -n "${SSH_CONNECTION:-}" ]]; then echo "${SSH_CONNECTION##* }"; fi
      echo 22
    } | grep -E '^[0-9]+$' | sort -un || true)
  for p in $ssh_ports; do ufw allow "$p/tcp" comment 'ssh' >/dev/null; done
  ufw allow 80/tcp comment 'http (certificates)' >/dev/null
  ufw allow 443/tcp comment 'https (proxy + site)' >/dev/null
  ufw --force enable >/dev/null || warn "ufw не включился — проверьте firewall в панели хостера."

  cat >/etc/fail2ban/jail.d/vps-proxy.local <<'EOF'
# vps-proxy: ban SSH password guessers. systemd backend works on Debian 12 without rsyslog.
[sshd]
enabled = true
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
  systemctl enable fail2ban >/dev/null 2>&1 || true
  systemctl restart fail2ban || warn "fail2ban не запустился — не критично для прокси."
}

install_proxyctl() {
  install -m 755 "$SCRIPT_DIR/proxyctl" /usr/local/bin/proxyctl
  cat >/etc/systemd/system/vps-proxy-geodata.service <<'EOF'
[Unit]
Description=vps-proxy: update Xray geodata and client routing rules
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/proxyctl update-geodata
EOF
  cat >/etc/systemd/system/vps-proxy-geodata.timer <<'EOF'
[Unit]
Description=vps-proxy: weekly geodata and routing update

[Timer]
OnCalendar=weekly
RandomizedDelaySec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now vps-proxy-geodata.timer >/dev/null 2>&1 || true
}

self_test() {
  info "Проверяю, что всё отвечает…"
  local code k=()
  if [[ "${TEST_SELF_SIGNED:-0}" == 1 ]]; then k=(-k); fi
  code=$(curl -s -o /dev/null -w '%{http_code}' "${k[@]}" --resolve "$HOST:443:127.0.0.1" --max-time 10 "https://$HOST/" || true)
  [[ $code == 200 ]] || warn "Сайт-заглушка ответил кодом $code вместо 200."
  systemctl is-active --quiet xray || die "Xray не запустился: journalctl -u xray -n 50"
  systemctl is-active --quiet nginx || die "nginx не запустился: journalctl -u nginx -n 50"
}

main() {
  local cdn_enc_applied=no   # CDN_ENCRYPTION that the running config uses (from state.env)
  check_system
  # Re-run: keep host, secret path and users. Variables given on the command line win over the saved ones.
  if [[ -f "$STATE_FILE" ]]; then
    local v overrides=()
    for v in RU_TRAFFIC CLIENT_ROUTING CF_TOKEN CDN_ENCRYPTION; do
      [[ -n "${!v+x}" ]] && overrides+=("$v=${!v}")
    done
    local ip_override=${SERVER_IP-}
    # shellcheck disable=SC1090
    . "$STATE_FILE"
    cdn_enc_applied=${CDN_ENCRYPTION:-no}
    for v in "${overrides[@]}"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
    # The saved IP may belong to the old server (state copied when moving): detect it again.
    SERVER_IP=$ip_override
    if [[ "${RECONFIGURE:-0}" == 1 ]]; then
      info "RECONFIGURE=1: спрошу домен и токен заново (секретный путь и пользователи сохранятся)."
      MODE='' HOST='' CDN_HOST='' CF_ZONE_ID=''
      [[ " ${overrides[*]-} " == *" CF_TOKEN="* ]] || unset CF_TOKEN
    fi
  fi
  check_ports
  install_packages
  detect_ip
  choose_mode
  if [[ $MODE != cloudflare ]]; then CDN_HOST=""; fi   # the CDN profile needs Cloudflare
  RU_TRAFFIC=${RU_TRAFFIC:-block}
  case "$RU_TRAFFIC" in warp|block) ;; *) die "RU_TRAFFIC может быть block или warp (сейчас: $RU_TRAFFIC)." ;; esac
  CLIENT_ROUTING=${CLIENT_ROUTING:-yes}
  if is_yes "$CLIENT_ROUTING"; then CLIENT_ROUTING=yes; else CLIENT_ROUTING=no; fi
  if is_yes "${CDN_ENCRYPTION:-no}"; then CDN_ENCRYPTION=yes; else CDN_ENCRYPTION=no; fi
  if [[ $CDN_ENCRYPTION == yes && -z "${CDN_HOST:-}" ]]; then
    warn "CDN_ENCRYPTION=yes шифрует запасное подключение через Cloudflare CDN, а оно есть только у домена на Cloudflare. Пропускаю."
    CDN_ENCRYPTION=no
  fi
  # Until the new Xray config is written, state.env keeps the value that is really in use:
  # a run that stops halfway must not make proxyctl hand out links the server does not serve yet.
  local cdn_enc_want=$CDN_ENCRYPTION
  CDN_ENCRYPTION=${cdn_enc_applied:-no}
  : "${CF_TOKEN:=}" "${CF_ZONE_ID:=}"
  INSTALLED_AT=${INSTALLED_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  gen_path

  setup_dns
  save_state   # only after DNS checks: a wrong domain or token is not remembered
  tune_kernel
  install_xray
  install_warp
  save_state
  write_decoy_site
  install -d -m 755 "$SUB_ROOT"
  install_proxyctl
  info "Скачиваю правила маршрутизации для приложений (российские сайты — напрямую)…"
  /usr/local/bin/proxyctl update-routing --no-reload
  CDN_ENCRYPTION=$cdn_enc_want
  gen_cdn_encryption   # needs Xray; falls back to "no" with a warning if it cannot make keys
  save_state
  write_xray_config
  if cert_ok; then
    # Re-run with a working certificate: keep serving while renewing.
    write_nginx full
    issue_cert || warn "Сертификат не обновился, но текущий ещё действует — прокси работает. acme.sh попробует снова сам."
  else
    write_nginx bootstrap
    issue_cert || die "Без сертификата прокси не запустится. Исправьте причину выше и запустите установку ещё раз."
  fi
  write_nginx full
  setup_firewall
  self_test

  local first_user
  if [[ "$(jq '[.inbounds[] | select(.tag=="xhttp-in") | .settings.clients[]] | length' "$XRAY_CONFIG")" == 0 ]]; then
    ask FIRST_USER "Имя первого пользователя (латиницей, например masha)" "me"
    first_user=${FIRST_USER:-me}
    if [[ ! $first_user =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,31}$ ]]; then
      warn "Имя «$first_user» не подходит (только латиница, цифры, . _ -). Назову «me»; другие имена: proxyctl add <имя>."
      first_user=me
    fi
    /usr/local/bin/proxyctl add "$first_user" >/dev/null
  else
    first_user=$(jq -r '[.inbounds[] | select(.tag=="xhttp-in") | .settings.clients[]][0].email' "$XRAY_CONFIG")
  fi

  /usr/local/bin/proxyctl sync >/dev/null   # subscriptions follow address/path changes

  echo
  info "${c_bold}Готово!${c_off} Подключение для «$first_user»:"
  echo
  /usr/local/bin/proxyctl link "$first_user"
  echo
  if [[ "${CF_SSL_MANUAL:-0}" == 1 ]]; then
    warn "Токену не хватило прав включить в Cloudflare режим SSL «Full (strict)». Сделайте это один раз вручную:"
    warn "dash.cloudflare.com → домен → SSL/TLS → Overview → Full (strict). Без этого запасной профиль через CDN не заработает."
    echo
  fi
  echo "Дальше:"
  echo "  proxyctl add <имя>     — подключение для ещё одного человека (у каждого своё)"
  echo "  proxyctl list          — кто есть"
  echo "  proxyctl status        — проверить, что всё работает"
  echo "  proxyctl help          — все команды"
}

main "$@"
