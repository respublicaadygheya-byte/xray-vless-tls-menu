#!/usr/bin/env bash
# Xray Unified — VLESS TCP/Vision + XHTTP + Hysteria2, TLS/REALITY, users and subscriptions.
# Independent implementation combining the selected feature set from the three projects.
set -Eeuo pipefail
umask 077

BUILD="2026-12-09-unified-v1"
XRAY_VERSION="v26.11.9"
HY2_VERSION="app/v2.14.0"
ROOT_DIR="/usr/local/etc/xray"
CONFIG="$ROOT_DIR/config.json"
USERS_FILE="$ROOT_DIR/users.json"
SETTINGS_FILE="$ROOT_DIR/.unified-settings.json"
KEYS_FILE="$ROOT_DIR/.unified-keys.json"
TLS_DIR="$ROOT_DIR/tls"
CERT_FILE="$TLS_DIR/fullchain.pem"
KEY_FILE="$TLS_DIR/privkey.pem"
DOMAIN_FILE="$ROOT_DIR/server-address"
BIN_DIR="/usr/local/bin"
XRAY_BIN="$BIN_DIR/xray"
HY2_BIN="$BIN_DIR/hysteria"
HY2_DIR="/etc/hysteria"
HY2_CONFIG="$HY2_DIR/config.yaml"
WEB_ROOT="/var/www/framenest"
SUBS_ROOT="/var/www/xray-subscriptions"
SUBS_STATE="/etc/xray-unified/subscriptions.json"
NGINX_SITE="/etc/nginx/sites-available/xray-unified"
NGINX_LINK="/etc/nginx/sites-enabled/xray-unified"
BACKUP_ROOT="/root/xray-unified-backups"
MENU_BIN="$BIN_DIR/xray-menu"
SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f "$0")")" && pwd)"
CASCADE_LIB="/usr/local/lib/xray-tls-menu"
CASCADE_SETUP="$CASCADE_LIB/cascade-setup.sh"
CASCADE_GEO_UPDATE="$CASCADE_LIB/renew-geo.sh"

DOMAIN="" EMAIL=""
SEL_TCP=0 SEL_XHTTP=0 SEL_HY2=0
EXISTING_TCP=0 EXISTING_XHTTP=0 EXISTING_HY2=0
SECURITY="reality" SECURITY_TCP="reality" SECURITY_XHTTP="reality"
REALITY_MODE="local" MASK_LOCAL_PORT=8445
ACME_WEBROOT="/var/www/xray-acme"
ACME_SITE="/etc/nginx/sites-available/xray-unified-acme"
ACME_LINK="/etc/nginx/sites-enabled/xray-unified-acme"
BACKUP_DIR="" INSTALL_COMMITTED=0
REALITY_TARGET="" REALITY_SNI=""
REALITY_PRIVATE="" REALITY_PUBLIC="" LEGACY_SHORT_ID=""
FP="chrome" XHTTP_PATH="/"
TCP_PORT=443 XHTTP_PORT=8443 HY2_PORT=443 SUBS_PORT=9443
MEDIA_ENABLED=1 HY2_OBFS="no" HY2_OBFS_PASSWORD=""

info() { printf '\n[+] %s\n' "$*"; }
warn() { printf '\n[!] %s\n' "$*" >&2; }
die() {
  printf '\n[ОШИБКА] %s\n' "$*" >&2
  if [[ "$INSTALL_COMMITTED" == 0 && -n "$BACKUP_DIR" ]]; then
    warn "Выполняю откат из резервной копии $BACKUP_DIR"
    rollback_install || warn "Откат выполнен не полностью; резервная копия сохранена."
  fi
  exit 1
}
cleanup() {
  [[ -z "${HY2_TMP:-}" ]] || rm -f "$HY2_TMP"
  [[ -z "${HY2_HASHES:-}" ]] || rm -f "$HY2_HASHES"
  [[ -z "${CONFIG_CANDIDATE:-}" ]] || rm -f "$CONFIG_CANDIDATE"
}
trap cleanup EXIT

have() { command -v "$1" >/dev/null 2>&1; }
valid_domain() { [[ "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }
valid_client_name() { [[ "$1" =~ ^[A-Za-z0-9._-]{1,32}$ ]]; }
urlencode() { python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }
random_hex() { openssl rand -hex "$1"; }
new_uuid() {
  if [[ -x "$XRAY_BIN" ]]; then "$XRAY_BIN" uuid
  else python3 -c 'import uuid; print(uuid.uuid4())'
  fi
}
require_root() {
  if [[ "$EUID" -ne 0 ]]; then
    have sudo || die "Запусти установщик от root или установи sudo."
    exec sudo -E bash "$(readlink -f "$0")" "$@"
  fi
}
check_ubuntu() {
  [[ -r /etc/os-release ]] || die "Не найден /etc/os-release."
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "$ID" == ubuntu ]] || die "Поддерживается Ubuntu; обнаружено: $PRETTY_NAME."
}
port_in_use() {
  local proto="$1" port="$2"
  if [[ "$proto" == udp ]]; then
    ss -H -lun 2>/dev/null | awk -v p=":$port" '$4 ~ (p "$") { found=1 } END { exit !found }'
  else
    ss -H -ltn 2>/dev/null | awk -v p=":$port" '$4 ~ (p "$") { found=1 } END { exit !found }'
  fi
}
legacy_get() {
  local key="$1"
  awk -F': ' -v k="$key" '$1==k {print $2; exit}' "$ROOT_DIR/.settings" 2>/dev/null || true
}

backup_current() {
  local stamp src n=0 rel
  stamp="$(date -u +%Y%m%d_%H%M%S_%N)"
  BACKUP_DIR="$BACKUP_ROOT/$stamp"
  install -d -m 0700 "$BACKUP_DIR"
  : > "$BACKUP_DIR/manifest"
  : > "$BACKUP_DIR/absent"
  for src in "$CONFIG" "$USERS_FILE" "$ROOT_DIR/.keys" "$ROOT_DIR/.settings" \
    "$SETTINGS_FILE" "$KEYS_FILE" "$DOMAIN_FILE" "$TLS_DIR" "$HY2_CONFIG" "$ROOT_DIR/subscriptions" "$ROOT_DIR/subscription-domain" "$ROOT_DIR/subscription-scheme" \
    "$HY2_BIN" "$NGINX_SITE" "$NGINX_LINK" "$SUBS_STATE" "$WEB_ROOT" "$SUBS_ROOT" "$ACME_WEBROOT" \
    "/etc/letsencrypt/live/$DOMAIN" "/etc/letsencrypt/archive/$DOMAIN" "/etc/letsencrypt/renewal/$DOMAIN.conf" \
    /etc/letsencrypt/renewal-hooks/deploy/xray-deploy.sh \
    /etc/nginx/sites-available/default /etc/nginx/sites-enabled/default \
    /etc/nginx/sites-available/xray-unified-acme /etc/nginx/sites-enabled/xray-unified-acme \
    /etc/nginx/sites-available/xray-acme /etc/nginx/sites-enabled/xray-acme \
    /etc/nginx/sites-available/xray-subscriptions /etc/nginx/sites-enabled/xray-subscriptions \
    /etc/nginx/sites-available/xray-mask /etc/nginx/sites-enabled/xray-mask \
    /etc/nginx/sites-available/xray-media-portal /etc/nginx/sites-enabled/xray-media-portal \
    /etc/nginx/sites-available/framenest-placeholder /etc/nginx/sites-enabled/framenest-placeholder \
    /etc/systemd/system/xray.service /etc/systemd/system/hysteria-server.service \
    /etc/letsencrypt/renewal-hooks/deploy/xray-unified-deploy.sh; do
    printf '%s\n' "$src" >> "$BACKUP_DIR/manifest"
    if [[ -e "$src" || -L "$src" ]]; then
      rel="$(printf '%s' "$src" | sed 's#^/##')"
      mkdir -p "$BACKUP_DIR/$(dirname "$rel")"
      cp -a "$src" "$BACKUP_DIR/$rel" 2>/dev/null || die "Резервное копирование не удалось: $src"
      n=$((n+1))
    else
      printf '%s\n' "$src" >> "$BACKUP_DIR/absent"
    fi
  done
  : > "$BACKUP_DIR/service-state"; : > "$BACKUP_DIR/service-active"
  for svc in xray hysteria-server nginx certbot.timer; do
    systemctl is-enabled "$svc" >/dev/null 2>&1 && echo "$svc enabled" >> "$BACKUP_DIR/service-state" || echo "$svc disabled" >> "$BACKUP_DIR/service-state"
    systemctl is-active --quiet "$svc" 2>/dev/null && echo "$svc" >> "$BACKUP_DIR/service-active" || true
  done
  printf '%s\n' "$BACKUP_DIR" > "$BACKUP_ROOT/.last"
  info "Резервная копия: $BACKUP_DIR ($n объектов)"
}

rollback_install() {
  [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]] || return 1
  local src rel saved svc state
  while IFS= read -r src; do
    [[ -n "$src" ]] || continue
    rel="$(printf '%s' "$src" | sed 's#^/##')"
    saved="$BACKUP_DIR/$rel"
    if [[ -e "$saved" || -L "$saved" ]]; then
      if [[ -d "$saved" && ! -L "$saved" ]]; then
        rm -rf "$src"
        mkdir -p "$src"
        cp -a "$saved/." "$src/"
      else
        rm -f "$src"
        mkdir -p "$(dirname "$src")"
        cp -a "$saved" "$src"
      fi
    fi
  done < "$BACKUP_DIR/manifest"
  while IFS= read -r src; do
    [[ -n "$src" ]] && rm -rf "$src"
  done < "$BACKUP_DIR/absent"
  systemctl daemon-reload >/dev/null 2>&1 || true
  while read -r svc state; do
    [[ -n "$svc" ]] || continue
    if [[ "$state" == enabled ]]; then systemctl enable "$svc" >/dev/null 2>&1 || true
    else systemctl disable "$svc" >/dev/null 2>&1 || true; fi
  done < "$BACKUP_DIR/service-state"
  nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1 || true
  for svc in xray hysteria-server nginx; do
    if grep -Fxq "$svc" "$BACKUP_DIR/service-active"; then
      systemctl start "$svc" >/dev/null 2>&1 || true
    else
      systemctl stop "$svc" >/dev/null 2>&1 || true
    fi
  done
  return 0
}

ensure_xray_group() {
  if ! getent group xray >/dev/null 2>&1; then groupadd --system xray; fi
}

prepare_acme_webroot() {
  local domain="$1"
  local old_site="/etc/nginx/sites-available/xray-acme"
  local old_link="/etc/nginx/sites-enabled/xray-acme"
  local token body response active_site active_link challenge_file
  install -d -m 0755 "$ACME_WEBROOT/.well-known/acme-challenge"

  active_site=""
  active_link=""
  # Reuse this installer's own ACME vhost on subsequent menu runs.
  if [[ -L "$ACME_LINK" && -f "$ACME_SITE" ]] \
     && [[ "$(readlink -f "$ACME_LINK" 2>/dev/null || true)" == "$(readlink -f "$ACME_SITE" 2>/dev/null || true)" ]] \
     && grep -Fq '# Managed by Xray Unified ACME' "$ACME_SITE" \
     && grep -Fq "root $ACME_WEBROOT;" "$ACME_SITE" \
     && grep -Fq '.well-known/acme-challenge' "$ACME_SITE"; then
    active_site="$ACME_SITE"
    active_link="$ACME_LINK"
  # Reuse the known old project's ACME vhost when its ownership is proven.
  elif [[ -L "$old_link" && -f "$old_site" ]] \
     && [[ "$(readlink -f "$old_link" 2>/dev/null || true)" == "$(readlink -f "$old_site" 2>/dev/null || true)" ]] \
     && grep -Fq '# managed by xray-subscription' "$old_site" \
     && grep -Fq "root $ACME_WEBROOT;" "$old_site" \
     && grep -Fq '.well-known/acme-challenge' "$old_site"; then
    active_site="$old_site"
    active_link="$old_link"
  fi

  if [[ -n "$active_site" ]]; then
    if ! grep -Eq "^[[:space:]]*server_name[[:space:]]+$domain;" "$active_site"; then
      sed -i -E "s|^[[:space:]]*server_name[[:space:]].*;|    server_name $domain;|" "$active_site"
      nginx -t || die "Nginx отверг ACME vhost после смены домена."
    fi
    systemctl enable --now nginx
    systemctl reload nginx
    info "Переиспользую проверенный Nginx/ACME webroot: $active_site"
  else
    # Fresh Ubuntu installs start the stock Nginx welcome site on TCP/80.
    # Disable only the package-default symlink when its destination and
    # canonical default-server directives match the distro template.
    local default_site="/etc/nginx/sites-available/default"
    local default_link="/etc/nginx/sites-enabled/default"
    if [[ -L "$default_link" && -f "$default_site" ]] \
       && [[ "$(readlink -f "$default_link" 2>/dev/null || true)" == "$(readlink -f "$default_site" 2>/dev/null || true)" ]] \
       && grep -Eq '^[[:space:]]*listen[[:space:]]+80[[:space:]]+default_server;' "$default_site" \
       && grep -Fq 'root /var/www/html;' "$default_site" \
       && grep -Fq 'server_name _;' "$default_site"; then
      rm -f "$default_link"
      nginx -t || die "Nginx отверг конфигурацию после отключения стандартной welcome-страницы."
      # Restart rather than reload: old Nginx workers can gracefully retain
      # the previous listening socket while existing connections drain.
      systemctl restart nginx
      info "Отключён только стандартный Nginx welcome-site; пользовательские vhost не менялись."
    fi
    if port_in_use tcp 80; then
      die "TCP/80 занят неизвестным веб-сервером. Автоматически его не меняю; настрой доверенный ACME webroot."
    fi
    if [[ -e "$ACME_SITE" ]] && ! grep -Fq '# Managed by Xray Unified ACME' "$ACME_SITE"; then
      die "Путь $ACME_SITE занят чужим Nginx-конфигом; не перезаписываю."
    fi
    [[ ! -e "$ACME_LINK" || -L "$ACME_LINK" ]] || die "Путь $ACME_LINK занят несимлинком; не перезаписываю."
    cat > "$ACME_SITE" <<EOF
# Managed by Xray Unified ACME
server {
    listen 80;
    listen [::]:80;
    server_name $domain;
    root $ACME_WEBROOT;
    location ^~ /.well-known/acme-challenge/ {
        default_type text/plain;
        try_files \$uri =404;
    }
    location / { return 404; }
}
EOF
    ln -sfn "$ACME_SITE" "$ACME_LINK"
    nginx -t || die "nginx -t не прошёл после подготовки ACME webroot."
    systemctl enable --now nginx
    systemctl reload nginx
  fi

  # Verify the exact HTTP-01 path before asking Certbot to modify any lineage.
  token="xray-unified-check-$(openssl rand -hex 8)"
  body="xray-unified-acme-ok"
  challenge_file="$ACME_WEBROOT/.well-known/acme-challenge/$token"
  printf '%s' "$body" > "$challenge_file"
  chmod 0644 "$challenge_file"
  response="$(curl -4 --noproxy '*' -fsS --connect-timeout 5 --max-time 10 \
    --resolve "$domain:80:127.0.0.1" \
    "http://$domain/.well-known/acme-challenge/$token" 2>/dev/null || true)"
  rm -f "$ACME_WEBROOT/.well-known/acme-challenge/$token"
  [[ "$response" == "$body" ]] || die "Проверка HTTP-01 webroot не прошла для $domain. Certbot не запускался."
}


disable_managed_nginx_sites() {
  local avail="/etc/nginx/sites-available" enabled="/etc/nginx/sites-enabled"
  local name site link target changed=0
  for name in xray-media-portal xray-mask xray-subscriptions framenest-placeholder; do
    site="$avail/$name"; link="$enabled/$name"
    [[ -L "$link" && -f "$site" ]] || continue
    target="$(readlink -f "$link" 2>/dev/null || true)"
    [[ -n "$target" && "$target" == "$(readlink -f "$site" 2>/dev/null || true)" ]] || continue
    case "$name" in
      xray-media-portal)
        grep -Fq '# managed by xray-subscription (xray-media-portal)' "$site" || continue
        ;;
      xray-mask)
        grep -Fq '# managed by xray-subscription (xray-mask)' "$site" || continue
        ;;
      xray-subscriptions)
        { grep -Fq '# managed by xray-subscription (xray-subscriptions)' "$site"           || { grep -Fq 'root /var/www/xray-subscriptions;' "$site" && grep -Fq 'location /sub/' "$site"; }; } || continue
        ;;
      framenest-placeholder)
        grep -Fq 'listen 127.0.0.1:8080;' "$site" && grep -Fq 'root /var/www/framenest;' "$site" || continue
        ;;
    esac
    rm -f "$link"
    changed=1
    info "Отключён прежний принадлежащий Xray проекту Nginx vhost: $name (файл сохранён)."
  done
  if [[ "$changed" == 1 ]]; then
    nginx -t || die "nginx -t не прошёл после отключения старых управляемых vhost."
    systemctl reload nginx
  fi
}

assert_listener_owner() {
  local proto="$1" port="$2" owner="$3" lines
  if [[ "$proto" == udp ]]; then
    lines="$(ss -H -lunp 2>/dev/null | awk -v p=":$port" '$4 ~ (p "$")')"
  else
    lines="$(ss -H -ltnp 2>/dev/null | awk -v p=":$port" '$4 ~ (p "$")')"
  fi
  [[ -z "$lines" ]] && return 0
  grep -Fq "(\"$owner\"" <<< "$lines" || die "$proto/$port занят другой службой; не буду перезаписывать её listener."
}

install_packages() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends \
    ca-certificates curl jq openssl python3 qrencode iproute2 nginx certbot
}
install_xray() {
  # A previous failed run may have rolled back the systemd unit while leaving
  # the package-managed binary in place. Re-run the official installer unless
  # both the executable and a discoverable xray.service are present.
  if [[ -x "$XRAY_BIN" ]] && systemctl cat xray >/dev/null 2>&1; then return 0; fi
  info "Устанавливаю/восстанавливаю Xray-core $XRAY_VERSION и systemd unit из официального репозитория"
  bash -c "$(curl -4 -fsSL --retry 5 --retry-all-errors --retry-delay 3 \
    https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install --version "$XRAY_VERSION" \
    || die "Установщик Xray завершился с ошибкой. Проверь доступ VPS к GitHub; при необходимости используй поддерживаемый Xray-install параметр --proxy."
  [[ -x "$XRAY_BIN" ]] || die "Xray не найден после установки."
}
install_hysteria_binary() {
  local arch tmp hashes expected actual base
  case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    armv7l|armv6l) arch=arm ;;
    *) die "Неподдерживаемая архитектура для Hysteria2: $(uname -m)" ;;
  esac
  local version_tag="${HY2_VERSION//\//%2F}"
  base="https://github.com/HyNetworks/hysteria/releases/download/$version_tag"
  install -d -m 0755 "$BIN_DIR"
  # Download to a new inode on the same filesystem; never truncate a running executable.
  tmp="$(mktemp "$BIN_DIR/.hysteria.new.XXXXXX")"
  hashes="$(mktemp)"
  HY2_TMP="$tmp"; HY2_HASHES="$hashes"
  curl -4 -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o "$tmp" \
    "$base/hysteria-linux-$arch" || die "Не удалось скачать бинарник Hysteria2."
  curl -4 -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o "$hashes" \
    "$base/hashes.txt" || die "Не удалось скачать контрольные суммы Hysteria2."
  expected="$(awk -v n="hysteria-linux-$arch" '$2 ~ ("/" n "$") || $2 == n {print $1; exit}' "$hashes")"
  actual="$(sha256sum "$tmp" | awk '{print $1}')"
  [[ -n "$expected" && "$expected" == "$actual" ]] || die "SHA256 Hysteria2 не совпадает."
  chmod 0755 "$tmp"
  mv -f "$tmp" "$HY2_BIN"
  rm -f "$hashes"
  HY2_TMP=""; HY2_HASHES=""
  info "Hysteria2 $HY2_VERSION: SHA256 проверен, бинарник заменён атомарно."
}

install_renew_hook() {
  local hook="/etc/letsencrypt/renewal-hooks/deploy/xray-unified-deploy.sh"
  install -d -m 0755 "$(dirname "$hook")"
  cat > "$hook" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
ROOT=/usr/local/etc/xray
DOMAIN_FILE="$ROOT/server-address"
TLS="$ROOT/tls"
if [[ -z "${RENEWED_LINEAGE:-}" || ! -s "$RENEWED_LINEAGE/fullchain.pem" || ! -s "$RENEWED_LINEAGE/privkey.pem" ]]; then exit 0; fi
domain="$(cat "$DOMAIN_FILE" 2>/dev/null || true)"
[[ -n "$domain" ]] || exit 0
openssl x509 -in "$RENEWED_LINEAGE/fullchain.pem" -checkhost "$domain" -noout >/dev/null
install -m 0644 -o root -g xray "$RENEWED_LINEAGE/fullchain.pem" "$TLS/fullchain.pem"
install -m 0640 -o root -g xray "$RENEWED_LINEAGE/privkey.pem" "$TLS/privkey.pem"
if [[ -d /etc/hysteria ]]; then
  install -m 0644 "$TLS/fullchain.pem" /etc/hysteria/cert.pem
  install -m 0600 "$TLS/privkey.pem" /etc/hysteria/key.pem
fi
systemctl try-restart xray >/dev/null 2>&1 || true
systemctl try-restart hysteria-server >/dev/null 2>&1 || true
nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1 || true
HOOK
  chmod 0755 "$hook"
}
install_certificate() {
  local domain="$1" email="$2" lineage="/etc/letsencrypt/live/$1"
  install -d -m 0750 "$TLS_DIR"
  prepare_acme_webroot "$domain"
  if [[ -s "$CERT_FILE" && -s "$KEY_FILE" ]] \
     && openssl x509 -in "$CERT_FILE" -checkhost "$domain" -noout >/dev/null 2>&1 \
     && openssl x509 -in "$CERT_FILE" -checkend 86400 -noout >/dev/null 2>&1; then
    info "Существующий сертификат $domain действителен — переиспользую."
  elif [[ -s "$lineage/fullchain.pem" && -s "$lineage/privkey.pem" ]] \
       && openssl x509 -in "$lineage/fullchain.pem" -checkhost "$domain" -noout >/dev/null 2>&1; then
    install -m 0644 "$lineage/fullchain.pem" "$CERT_FILE"
    install -m 0640 "$lineage/privkey.pem" "$KEY_FILE"
  else
    prepare_acme_webroot "$domain"
    certbot certonly --webroot -w "$ACME_WEBROOT" -d "$domain" \
      --email "$email" --agree-tos --non-interactive --keep-until-expiring \
      || die "Certbot не смог выпустить сертификат для $domain через webroot."
    install -m 0644 "$lineage/fullchain.pem" "$CERT_FILE"
    install -m 0640 "$lineage/privkey.pem" "$KEY_FILE"
  fi
  chown root:xray "$CERT_FILE" "$KEY_FILE"
  chmod 0644 "$CERT_FILE"; chmod 0640 "$KEY_FILE"
  systemctl enable --now certbot.timer >/dev/null 2>&1 || true
  install_renew_hook
}

generate_reality_keys() {
  local out line label value normalized
  out="$("$XRAY_BIN" x25519 2>&1)" || die "Не удалось сгенерировать X25519-ключи."
  REALITY_PRIVATE=""
  REALITY_PUBLIC=""
  # Xray 26.x emits "PrivateKey:" and "Password (PublicKey):".
  # Older releases used "Private key:" / "Public key:"; v25.x used "Password:".
  # Split at the first colon so labels and values need not contain a space.
  while IFS= read -r line; do
    [[ "$line" == *:* ]] || continue
    label="${line%%:*}"
    value="${line#*:}"
    value="${value#${value%%[![:space:]]*}}"
    value="${value%${value##*[![:space:]]}}"
    normalized="$(printf '%s' "$label" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]()')"
    case "$normalized" in
      privatekey) REALITY_PRIVATE="$value" ;;
      publickey|password|passwordpublickey) REALITY_PUBLIC="$value" ;;
    esac
  done <<< "$out"
  [[ -n "$REALITY_PRIVATE" && -n "$REALITY_PUBLIC" ]] || die "Не удалось разобрать вывод xray x25519 (ожидались PrivateKey/Private key и Password (PublicKey)/Password/PublicKey)."
  jq -n --arg private "$REALITY_PRIVATE" --arg public "$REALITY_PUBLIC" \
    '{private_key:$private,public_key:$public}' > "$KEYS_FILE"
  chmod 0600 "$KEYS_FILE"
}
load_legacy_reality() {
  local private target sni sid out
  private="$(jq -r '.inbounds[]? | .streamSettings.realitySettings.privateKey // empty' "$CONFIG" 2>/dev/null | head -n1)"
  if [[ -z "$private" && -f "$ROOT_DIR/.keys" ]]; then
    private="$(awk -F': ' '/^(PrivateKey|Private key):/ {print $2; exit}' "$ROOT_DIR/.keys")"
  fi
  target="$(jq -r '.inbounds[]? | .streamSettings.realitySettings.target // .streamSettings.realitySettings.dest // empty' "$CONFIG" 2>/dev/null | head -n1)"
  sni="$(jq -r '.inbounds[]? | .streamSettings.realitySettings.serverNames[0] // empty' "$CONFIG" 2>/dev/null | head -n1)"
  sid="$(jq -r '.inbounds[]? | .streamSettings.realitySettings.shortIds[0] // empty' "$CONFIG" 2>/dev/null | head -n1)"
  if [[ -z "$sid" && -f "$ROOT_DIR/.keys" ]]; then
    sid="$(awk -F': ' '/^(shortsid|shortId):/ {print $2; exit}' "$ROOT_DIR/.keys")"
  fi
  if [[ -n "$private" ]]; then
    out="$("$XRAY_BIN" x25519 -i "$private" 2>&1 || true)"
    REALITY_PRIVATE="$private"
    REALITY_PUBLIC="$(awk -F': ' '/^(Password( \\(PublicKey\\))?|PublicKey|Public key):/ {print $NF; exit}' <<< "$out")"
    if [[ -n "$REALITY_PUBLIC" ]]; then
      jq -n --arg private "$REALITY_PRIVATE" --arg public "$REALITY_PUBLIC" \
        '{private_key:$private,public_key:$public}' > "$KEYS_FILE"
      chmod 0600 "$KEYS_FILE"
    fi
  fi
  if [[ -z "$REALITY_TARGET" && ( "$target" == 127.0.0.1:* || "$target" == localhost:* ) ]]; then
    REALITY_MODE="local"; REALITY_TARGET="$target"; MASK_LOCAL_PORT="${target##*:}"
  elif [[ -z "$REALITY_TARGET" && -n "$target" ]]; then
    REALITY_MODE="external"
    REALITY_TARGET="$(printf '%s' "$target" | sed 's/:443$//')"
  fi
  [[ -n "$REALITY_SNI" || -z "$sni" ]] || REALITY_SNI="$sni"
  [[ -z "$sid" ]] || LEGACY_SHORT_ID="$sid"
}

repair_users_file() {
  local tmp line email uuid sid spx status
  [[ -s "$USERS_FILE" ]] || return 0
  tmp="$(mktemp)"; : > "$tmp"
  while IFS= read -r line; do
    email="$(jq -r '.email // "main"' <<< "$line")"
    uuid="$(jq -r '.uuid // .id // empty' <<< "$line")"
    [[ -n "$uuid" ]] || continue
    sid="$(jq -r '.short_id // empty' <<< "$line")"
    spx="$(jq -r '.spider_x // empty' <<< "$line")"
    status="$(jq -r '.status // "active"' <<< "$line")"
    if [[ ! "$sid" =~ ^[0-9a-f]{16}$ ]]; then
      if [[ -n "$LEGACY_SHORT_ID" ]]; then sid="$LEGACY_SHORT_ID"; else sid="$(random_hex 8)"; fi
    fi
    [[ "$spx" =~ ^/[A-Za-z0-9._/-]{1,64}$ ]] || spx="/$(random_hex 6)"
    jq -cn --arg email "$email" --arg uuid "$uuid" --arg sid "$sid" \
      --arg spx "$spx" --arg status "$status" \
      '{email:$email,uuid:$uuid,short_id:$sid,spider_x:$spx,status:$status}' >> "$tmp"
  done < <(jq -c '.clients[]?' "$USERS_FILE")
  if [[ ! -s "$tmp" ]]; then
    jq -cn --arg uuid "$(new_uuid)" --arg sid "$(random_hex 8)" \
      '{email:"main",uuid:$uuid,short_id:$sid,spider_x:"/main",status:"active"}' > "$tmp"
  fi
  jq -s '{clients:.}' "$tmp" > "$USERS_FILE.new"
  mv -f "$USERS_FILE.new" "$USERS_FILE"; rm -f "$tmp"; chmod 0600 "$USERS_FILE"
}
initialize_users() {
  local mode="$1" old_users=""
  install -d -m 0750 "$ROOT_DIR"
  if [[ "$mode" == migrate ]]; then
    if [[ ! -s "$USERS_FILE" && -s "$CONFIG" ]]; then
      old_users="$(jq -c '[.inbounds[]? | .settings.clients[]? |
        {email:(.email // "main"),uuid:(.id // .uuid),status:"active"}]
        | map(select(.uuid != null)) | unique_by(.email)' "$CONFIG" 2>/dev/null || echo '[]')"
      [[ "$old_users" == "[]" ]] || jq -n --argjson clients "$old_users" '{clients:$clients}' > "$USERS_FILE"
    fi
    if [[ "$SECURITY" == reality && -s "$CONFIG" ]]; then load_legacy_reality; fi
    if [[ "$SECURITY" == reality && ( -z "$REALITY_PRIVATE" || -z "$REALITY_PUBLIC" ) ]]; then generate_reality_keys; fi
  else
    jq -n --arg uuid "$(new_uuid)" --arg sid "$(random_hex 8)" \
      '{clients:[{email:"main",uuid:$uuid,short_id:$sid,spider_x:"/main",status:"active"}]}' > "$USERS_FILE"
    [[ "$SECURITY" != reality ]] || generate_reality_keys
  fi
  if [[ ! -s "$USERS_FILE" ]]; then
    jq -n --arg uuid "$(new_uuid)" --arg sid "$(random_hex 8)" \
      '{clients:[{email:"main",uuid:$uuid,short_id:$sid,spider_x:"/main",status:"active"}]}' > "$USERS_FILE"
  fi
  repair_users_file
  if [[ "$SECURITY" == reality && ! -s "$KEYS_FILE" ]]; then generate_reality_keys; fi
}

save_settings() {
  local tmp
  tmp="$(mktemp "$ROOT_DIR/.unified.XXXXXX")"
  jq -n \
    --arg domain "$DOMAIN" --arg email "$EMAIL" \
    --arg security "$SECURITY" --arg security_tcp "$SECURITY_TCP" --arg security_xhttp "$SECURITY_XHTTP" \
    --arg reality_mode "$REALITY_MODE" --arg reality_target "$REALITY_TARGET" --arg reality_sni "$REALITY_SNI" \
    --arg fp "$FP" --arg xhttp_path "$XHTTP_PATH" --arg acme_webroot "$ACME_WEBROOT" --argjson mask_local_port "$MASK_LOCAL_PORT" \
    --argjson tcp "$SEL_TCP" --argjson xhttp "$SEL_XHTTP" --argjson hy2 "$SEL_HY2" \
    --argjson tcp_port "$TCP_PORT" --argjson xhttp_port "$XHTTP_PORT" \
    --argjson hy2_port "$HY2_PORT" --argjson subs_port "$SUBS_PORT" \
    --argjson media "$MEDIA_ENABLED" --arg hy2_obfs "$HY2_OBFS" \
    --arg hy2_obfs_password "$HY2_OBFS_PASSWORD" \
    '{domain:$domain,email:$email,security:$security,reality_mode:$reality_mode,
      security_tcp:$security_tcp,security_xhttp:$security_xhttp,
      reality_target:$reality_target,reality_sni:$reality_sni,mask_local_port:$mask_local_port,fp:$fp,
      xhttp_path:$xhttp_path,acme_webroot:$acme_webroot,tcp:$tcp,xhttp:$xhttp,hy2:$hy2,
      tcp_port:$tcp_port,xhttp_port:$xhttp_port,hy2_port:$hy2_port,
      subs_port:$subs_port,media:$media,hy2_obfs:$hy2_obfs,
      hy2_obfs_password:$hy2_obfs_password}' > "$tmp"
  chmod 0600 "$tmp"; mv -f "$tmp" "$SETTINGS_FILE"
  printf '%s\n' "$DOMAIN" > "$DOMAIN_FILE"
  chown root:xray "$DOMAIN_FILE"; chmod 0640 "$DOMAIN_FILE"
}
load_settings() {
  [[ -s "$SETTINGS_FILE" ]] || return 1
  DOMAIN="$(jq -r '.domain // empty' "$SETTINGS_FILE")"
  EMAIL="$(jq -r '.email // empty' "$SETTINGS_FILE")"
  SECURITY="$(jq -r '.security // "tls"' "$SETTINGS_FILE")"
  SECURITY_TCP="$(jq -r '.security_tcp // .security // "tls"' "$SETTINGS_FILE")"
  SECURITY_XHTTP="$(jq -r '.security_xhttp // .security // "tls"' "$SETTINGS_FILE")"
  REALITY_MODE="$(jq -r '.reality_mode // "local"' "$SETTINGS_FILE")"
  REALITY_TARGET="$(jq -r '.reality_target // empty' "$SETTINGS_FILE")"
  REALITY_SNI="$(jq -r '.reality_sni // empty' "$SETTINGS_FILE")"
  MASK_LOCAL_PORT="$(jq -r '.mask_local_port // 8445' "$SETTINGS_FILE")"
  FP="$(jq -r '.fp // "chrome"' "$SETTINGS_FILE")"
  XHTTP_PATH="$(jq -r '.xhttp_path // "/"' "$SETTINGS_FILE")"
  ACME_WEBROOT="$(jq -r '.acme_webroot // "/var/www/xray-acme"' "$SETTINGS_FILE")"
  SEL_TCP="$(jq -r '.tcp // 0' "$SETTINGS_FILE")"
  SEL_XHTTP="$(jq -r '.xhttp // 0' "$SETTINGS_FILE")"
  SEL_HY2="$(jq -r '.hy2 // 0' "$SETTINGS_FILE")"
  TCP_PORT="$(jq -r '.tcp_port // 443' "$SETTINGS_FILE")"
  XHTTP_PORT="$(jq -r '.xhttp_port // 8443' "$SETTINGS_FILE")"
  HY2_PORT="$(jq -r '.hy2_port // 443' "$SETTINGS_FILE")"
  SUBS_PORT="$(jq -r '.subs_port // 9443' "$SETTINGS_FILE")"
  MEDIA_ENABLED="$(jq -r '.media // 1' "$SETTINGS_FILE")"
  HY2_OBFS="$(jq -r '.hy2_obfs // "no"' "$SETTINGS_FILE")"
  HY2_OBFS_PASSWORD="$(jq -r '.hy2_obfs_password // empty' "$SETTINGS_FILE")"
  if [[ -s "$KEYS_FILE" ]]; then
    REALITY_PRIVATE="$(jq -r '.private_key // empty' "$KEYS_FILE")"
    REALITY_PUBLIC="$(jq -r '.public_key // empty' "$KEYS_FILE")"
  fi
  [[ -n "$REALITY_SNI" ]] || REALITY_SNI="$DOMAIN"
}
validate_external_target() {
  local target="$1" sni="$2" out
  valid_domain "$target" || die "REALITY target должен быть доменным именем без схемы и порта."
  valid_domain "$sni" || die "REALITY SNI должен быть корректным доменным именем."
  getent ahostsv4 "$target" >/dev/null 2>&1 || die "REALITY target не разрешается в DNS: $target"
  out="$(timeout 15 openssl s_client -connect "$target:443" -servername "$sni" \
    -tls1_3 -alpn h2 -verify_return_error -brief </dev/null 2>&1 || true)"
  grep -q 'TLSv1.3' <<< "$out" || die "Target не подтвердил TLS 1.3 с заданным SNI."
  grep -q 'ALPN protocol: h2' <<< "$out" || die "Target не согласовал HTTP/2 (ALPN h2). Выбери другой target."
  if have "$XRAY_BIN" && "$XRAY_BIN" tls ping "$target" >/dev/null 2>&1; then
    info "xray tls ping подтверждает PQ key exchange для target."
  else
    warn "PQ key exchange для target не подтверждён; стандартный REALITY может работать."
  fi
  warn "Внешний target получает не прошедшие REALITY-аутентификацию подключения. Избегай общих CDN/Cloudflare; предпочтителен собственный HTTPS-сайт в ASN VPS."
}

build_vless_link() {
  local email="$1" net="$2" uuid sid spx sni q name
  uuid="$(jq -er --arg e "$email" '.clients[] | select(.email==$e) | .uuid' "$USERS_FILE")" || return 1
  sid="$(jq -er --arg e "$email" '.clients[] | select(.email==$e) | .short_id' "$USERS_FILE")"
  spx="$(jq -er --arg e "$email" '.clients[] | select(.email==$e) | .spider_x' "$USERS_FILE")"
  name="$(urlencode "$email")"
  local security="$SECURITY_TCP"
  [[ "$net" != xhttp ]] || security="$SECURITY_XHTTP"
  if [[ "$security" == reality ]]; then
    sni="$(urlencode "$REALITY_SNI")"
    q="encryption=none&security=reality&sni=$sni&fp=$FP&pbk=$(urlencode "$REALITY_PUBLIC")&sid=$sid&spx=$(urlencode "$spx")"
    [[ "$net" != tcp ]] || q="$q&flow=xtls-rprx-vision"
  else
    sni="$(urlencode "$DOMAIN")"
    q="encryption=none&security=tls&sni=$sni&fp=$FP"
  fi
  if [[ "$net" == tcp ]]; then
    q="$q&type=tcp"
    printf 'vless://%s@%s:%s?%s#%s-tcp\n' "$uuid" "$DOMAIN" "$TCP_PORT" "$q" "$name"
  else
    q="$q&type=xhttp&path=$(urlencode "$XHTTP_PATH")&host=$(urlencode "$DOMAIN")&mode=auto"
    printf 'vless://%s@%s:%s?%s#%s-xhttp\n' "$uuid" "$DOMAIN" "$XHTTP_PORT" "$q" "$name"
  fi
}
build_hy2_link() {
  local email="$1" uuid enc q
  uuid="$(jq -er --arg e "$email" '.clients[] | select(.email==$e) | .uuid' "$USERS_FILE")" || return 1
  enc="$(urlencode "$email")"; q="sni=$(urlencode "$DOMAIN")"
  if [[ "$HY2_OBFS" == salamander ]]; then q="$q&obfs=salamander&obfs-password=$(urlencode "$HY2_OBFS_PASSWORD")"; fi
  printf 'hysteria2://%s:%s@%s:%s/?%s#%s-hy2\n' "$enc" "$uuid" "$DOMAIN" "$HY2_PORT" "$q" "$enc"
}
generate_client_links() {
  local email="$1"
  if [[ "$SEL_TCP" == 1 ]]; then build_vless_link "$email" tcp; fi
  if [[ "$SEL_XHTTP" == 1 ]]; then build_vless_link "$email" xhttp; fi
  if [[ "$SEL_HY2" == 1 ]]; then build_hy2_link "$email"; fi
  return 0
}
subscription_content() { generate_client_links "$1" | base64 -w0; }
ensure_subscription_state() {
  local email token tmp legacy uuid
  install -d -m 0700 "$(dirname "$SUBS_STATE")"
  install -d -m 0755 "$SUBS_ROOT/sub"
  if [[ ! -s "$SUBS_STATE" ]]; then
    jq -n '{subscriptions:[]}' > "$SUBS_STATE"
    # Import legacy subscription tokens from xray-subscription. A legacy token
    # may contain several users; retain that shared token instead of silently
    # invalidating the users' existing subscription URLs.
    if [[ -d "$ROOT_DIR/subscriptions" ]]; then
      for legacy in "$ROOT_DIR"/subscriptions/*; do
        [[ -f "$legacy" ]] || continue
        token="$(jq -r '.token // empty' "$legacy" 2>/dev/null || true)"
        [[ -n "$token" ]] || token="$(basename "$legacy")"
        [[ "$token" =~ ^[A-Za-z0-9_-]{8,128}$ ]] || continue
        while IFS= read -r uuid; do
          [[ -n "$uuid" ]] || continue
          email="$(jq -r --arg u "$uuid" '.clients[]? | select(.uuid==$u) | .email' "$USERS_FILE" | head -n1)"
          [[ -n "$email" ]] || continue
          jq -e --arg e "$email" --arg t "$token" \
            '.subscriptions[]? | select(.email==$e and .token==$t)' "$SUBS_STATE" >/dev/null && continue
          tmp="$(mktemp)"
          jq --arg e "$email" --arg t "$token" \
            '.subscriptions += [{email:$e,token:$t}]' "$SUBS_STATE" > "$tmp"
          mv -f "$tmp" "$SUBS_STATE"
        done < <(jq -r '.clients[]?.uuid // empty' "$legacy" 2>/dev/null || true)
      done
    fi
  fi
  # Ensure every active user has at least one subscription membership.
  while IFS= read -r email; do
    jq -e --arg e "$email" '.subscriptions[]? | select(.email==$e)' "$SUBS_STATE" >/dev/null && continue
    token="$(random_hex 16)"; tmp="$(mktemp)"
    jq --arg e "$email" --arg t "$token" \
      '.subscriptions += [{email:$e,token:$t}]' "$SUBS_STATE" > "$tmp"
    mv -f "$tmp" "$SUBS_STATE"
  done < <(jq -r '.clients[]? | select((.status // "active")=="active") | .email' "$USERS_FILE")
  chmod 0600 "$SUBS_STATE"
  refresh_subscriptions
}

refresh_subscriptions() {
  local token email file data links stale_file stale_token
  install -d -m 0755 "$SUBS_ROOT/sub"
  [[ -s "$SUBS_STATE" ]] || return 0
  # Revoke stale URLs from disk as soon as a token is removed or rotated.
  while IFS= read -r stale_file; do
    [[ -f "$stale_file" ]] || continue
    stale_token="${stale_file##*/}"
    if ! jq -e --arg t "$stale_token" '.subscriptions[]? | select(.token==$t)' "$SUBS_STATE" >/dev/null; then
      rm -f -- "$stale_file"
    fi
  done < <(find "$SUBS_ROOT/sub" -mindepth 1 -maxdepth 1 -type f -print)
  # One token can belong to several imported users. Build one combined
  # subscription body per token to preserve old shared subscription links.
  while IFS= read -r token; do
    [[ -n "$token" ]] || continue
    file="$SUBS_ROOT/sub/$token"
    data=""
    while IFS= read -r email; do
      links="$(generate_client_links "$email")"
      [[ -n "$links" ]] || continue
      if [[ -n "$data" ]]; then data+=$'\n'; fi
      data+="$links"
    done < <(jq -r --arg t "$token" '.subscriptions[]? | select(.token==$t) | .email' "$SUBS_STATE")
    printf '%s' "$data" | base64 -w0 > "$file.tmp"
    chmod 0644 "$file.tmp"
    mv -f "$file.tmp" "$file"
  done < <(jq -r '.subscriptions[]?.token' "$SUBS_STATE" | sort -u)
}

build_xray_config() {
  local candidate old="$CONFIG" users_json
  users_json="$(cat "$USERS_FILE")"
  [[ -s "$old" ]] || printf '{"inbounds":[],"outbounds":[]}\n' > "$old"
  candidate="$(mktemp "$ROOT_DIR/config.XXXXXX.json")"
  jq -n \
    --slurpfile old "$old" --argjson users "$users_json" \
    --arg domain "$DOMAIN" --arg cert "$CERT_FILE" --arg key "$KEY_FILE" \
    --arg sec_tcp "$SECURITY_TCP" --arg sec_xhttp "$SECURITY_XHTTP" \
    --arg target "$REALITY_TARGET" --arg sni "$REALITY_SNI" \
    --arg priv "$REALITY_PRIVATE" --arg path "$XHTTP_PATH" \
    --argjson tcp "$SEL_TCP" --argjson xhttp "$SEL_XHTTP" \
    --argjson tp "$TCP_PORT" --argjson xp "$XHTTP_PORT" \
    --argjson media "$MEDIA_ENABLED" '
    def managed_vless:
      .protocol=="vless" and
      (
        ((.tag // "") as $tag | (["vless-tcp","vless-xhttp","vless-reality-menu","vless-in","xray-vless-tls"] | index($tag) != null))
        or
        ((.tag // "")=="" and
          (((.settings.fallbacks // []) | any(.dest=="127.0.0.1:8080"))
           or ((.streamSettings.security // "")=="reality" and (.port // 0)==443)))
      );
    def active: [$users.clients[] | select((.status // "active")=="active")];
    def clients($vision): [active[] | ({id:.uuid,email:.email} + (if $vision then {flow:"xtls-rprx-vision"} else {} end))];
    def stream($net):
      (if (if $net=="tcp" then $sec_tcp else $sec_xhttp end)=="reality" then
        {method:(if $net=="tcp" then "raw" else $net end),security:"reality",
         realitySettings:{show:false,target:$target,serverNames:[$sni],
           privateKey:$priv,shortIds:(active | map(.short_id))}}
       else
        {method:(if $net=="tcp" then "raw" else $net end),security:"tls",
         tlsSettings:{minVersion:"1.2",serverName:$domain,
           alpn:(if $net=="tcp" and $media==1 then ["http/1.1"] else ["h2","http/1.1"] end),
           rejectUnknownSni:true,
           certificates:[{certificateFile:$cert,keyFile:$key}]}}
       end)
      + (if $net=="xhttp" then {xhttpSettings:{path:$path,host:$domain,mode:"auto"}} else {} end);
    ($old[0] // {}) as $previous
    | $previous + {
      log:($previous.log // {loglevel:"warning"}),
      inbounds:
        (([($previous.inbounds // [])[]? | select((managed_vless|not))])
        + (if $tcp==1 then [{
          tag:"vless-tcp",listen:"0.0.0.0",port:$tp,protocol:"vless",
          settings:({clients:clients($sec_tcp=="reality"),decryption:"none"}
            + (if $sec_tcp=="tls" and $media==1 then {fallbacks:[{dest:"127.0.0.1:8080"}]} else {} end)),
          streamSettings:stream("tcp"),
          sniffing:{enabled:true,destOverride:["http","tls"]}
        }] else [] end)
        +
        (if $xhttp==1 then [{
          tag:"vless-xhttp",listen:"0.0.0.0",port:$xp,protocol:"vless",
          settings:{clients:clients(false),decryption:"none"},
          streamSettings:stream("xhttp"),
          sniffing:{enabled:true,destOverride:["http","tls","quic"]}
        }] else [] end)),
      outbounds:
        ([($previous.outbounds // [])[]? | select(.tag!="direct" and .tag!="block")]
         + [{protocol:"freedom",tag:"direct"},{protocol:"blackhole",tag:"block"}]),
      routing:($previous.routing // {domainStrategy:"IPIfNonMatch",rules:[
        {type:"field",outboundTag:"block",domain:["geosite:category-ads-all"]},
        {type:"field",outboundTag:"direct",ip:["geoip:private"]}
      ]}),
      policy:($previous.policy // {levels:{"0":{handshake:3,connIdle:180}}})
    }' > "$candidate"
  printf '%s\n' "$candidate"
}
retire_unselected_xray() {
  [[ "$EXISTING_TCP" == 1 || "$EXISTING_XHTTP" == 1 ]] || return 0
  [[ "$SEL_TCP" == 0 && "$SEL_XHTTP" == 0 ]] || return 0
  [[ -s "$CONFIG" && -x "$XRAY_BIN" ]] || return 0
  local candidate backup remaining
  candidate="$(mktemp "$ROOT_DIR/config.retire.XXXXXX")"
  jq '
    def managed_vless:
      .protocol=="vless" and
      (
        ((.tag // "") as $tag | (["vless-tcp","vless-xhttp","vless-reality-menu","vless-in","xray-vless-tls"] | index($tag) != null))
        or ((.tag // "")=="" and
          (((.settings.fallbacks // []) | any(.dest=="127.0.0.1:8080"))
           or ((.streamSettings.security // "")=="reality" and (.port // 0)==443)))
      );
    (.inbounds //= []) | .inbounds |= map(select((managed_vless|not)))
  ' "$CONFIG" > "$candidate" || { rm -f "$candidate"; die "Не удалось удалить управляемые VLESS inbound."; }
  if cmp -s "$candidate" "$CONFIG"; then rm -f "$candidate"; return 0; fi
  "$XRAY_BIN" run -test -config "$candidate" || { rm -f "$candidate"; die "Xray отклонил конфигурацию без управляемых VLESS inbound."; }
  backup="$CONFIG.backup.retire.$(date -u +%Y%m%dT%H%M%SZ)"
  cp -a "$CONFIG" "$backup"
  chown root:xray "$candidate"; chmod 0640 "$candidate"; mv -f "$candidate" "$CONFIG"
  remaining="$(jq -r '(.inbounds // []) | length' "$CONFIG")"
  if [[ "$remaining" == 0 ]]; then
    systemctl disable --now xray >/dev/null 2>&1 || true
  else
    systemctl enable xray >/dev/null 2>&1 || true
    systemctl restart xray || die "Не удалось перезапустить Xray без управляемых VLESS inbound."
  fi
}

apply_xray_config() {
  local candidate="$1" backup=""
  "$XRAY_BIN" run -test -config "$candidate" || die "Xray отклонил сгенерированную конфигурацию."
  if [[ -s "$CONFIG" ]]; then backup="$CONFIG.backup.$(date -u +%Y%m%dT%H%M%SZ)"; cp -a "$CONFIG" "$backup"; fi
  chown root:xray "$candidate"; chmod 0640 "$candidate"; mv -f "$candidate" "$CONFIG"
  if ! systemctl restart xray || ! systemctl is-active --quiet xray; then
    warn "Xray не запустился. Восстанавливаю предыдущий конфиг."
    if [[ -n "$backup" && -s "$backup" ]]; then cp -a "$backup" "$CONFIG"; systemctl restart xray || true; fi
    die "Проверь journalctl -u xray -n 100 --no-pager."
  fi
}
write_hysteria_config() {
  local tmp
  install -d -m 0750 "$HY2_DIR"
  tmp="$(mktemp "$HY2_DIR/config.XXXXXX")"
  {
    printf 'listen: :%s\n' "$HY2_PORT"
    printf 'tls:\n  cert: %s\n  key: %s\n' "$HY2_DIR/cert.pem" "$HY2_DIR/key.pem"
    printf 'auth:\n  type: userpass\n  userpass:\n'
    while IFS=$'\t' read -r email uuid; do printf '    "%s": "%s"\n' "$email" "$uuid"; done \
      < <(jq -r '.clients[]? | select((.status // "active")=="active") | [.email,.uuid] | @tsv' "$USERS_FILE")
    if [[ "$HY2_OBFS" == salamander ]]; then
      printf 'obfs:\n  type: salamander\n  salamander:\n    password: "%s"\n' "$HY2_OBFS_PASSWORD"
    fi
    printf 'masquerade:\n  type: string\n  string:\n    content: "Welcome"\n'
  } > "$tmp"
  chmod 0600 "$tmp"; mv -f "$tmp" "$HY2_CONFIG"
  install -m 0644 "$CERT_FILE" "$HY2_DIR/cert.pem"
  install -m 0600 "$KEY_FILE" "$HY2_DIR/key.pem"
}
install_hysteria_service() {
  cat > /etc/systemd/system/hysteria-server.service <<EOF
[Unit]
Description=Hysteria2 Server (QUIC)
After=network.target
[Service]
Type=simple
ExecStart=$HY2_BIN server -c $HY2_CONFIG
Restart=on-failure
RestartSec=3
LimitNOFILE=infinity
NoNewPrivileges=true
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload; systemctl enable hysteria-server >/dev/null
}

configure_nginx() {
  disable_managed_nginx_sites
  if [[ -e "$NGINX_SITE" ]]; then
    [[ -f "$NGINX_SITE" ]] && grep -Fq '# Managed by Xray Unified' "$NGINX_SITE" \
      || die "Путь $NGINX_SITE уже занят неизвестным Nginx-конфигом."
  fi
  [[ ! -e "$NGINX_LINK" || -L "$NGINX_LINK" ]] || die "Путь $NGINX_LINK занят несимлинком; не перезаписываю."
  local source_file="$SCRIPT_DIR/site/index.html"
  install -d -m 0755 "$WEB_ROOT" "$SUBS_ROOT/sub"
  if [[ -f "$source_file" ]]; then install -m 0644 "$source_file" "$WEB_ROOT/index.html"
  elif [[ ! -s "$WEB_ROOT/index.html" ]]; then
    cat > "$WEB_ROOT/index.html" <<'HTML'
<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>FrameNest</title><body><main><h1>FrameNest</h1><p>Independent media catalogue.</p></main></body></html>
HTML
  fi
  cat > "$NGINX_SITE" <<EOF
# Managed by Xray Unified
server {
    listen 127.0.0.1:8080;
    server_name $DOMAIN;
    root $WEB_ROOT;
    index index.html;
    access_log off;
    location / { try_files \$uri \$uri/ =404; }
}
EOF
  if [[ "$SECURITY" == reality && "$REALITY_MODE" == local ]]; then
    cat >> "$NGINX_SITE" <<EOF
server {
    listen 127.0.0.1:$MASK_LOCAL_PORT ssl http2;
    server_name $DOMAIN;
    root $WEB_ROOT;
    index index.html;
    ssl_certificate $CERT_FILE;
    ssl_certificate_key $KEY_FILE;
    access_log off;
    location / { try_files \$uri \$uri/ =404; }
}
EOF
  fi
  cat >> "$NGINX_SITE" <<EOF
server {
    listen 0.0.0.0:$SUBS_PORT ssl;
    server_name $DOMAIN;
    ssl_certificate $CERT_FILE;
    ssl_certificate_key $KEY_FILE;
    access_log off;
    error_log /var/log/nginx/xray-subscriptions-error.log warn;
    location ^~ /sub/ {
        default_type text/plain;
        access_log off;
        log_not_found off;
        try_files \$uri =404;
    }
    location / { return 404; }
}
EOF
  ln -sfn "$NGINX_SITE" "$NGINX_LINK"
  nginx -t || die "Конфигурация Nginx не прошла проверку."
  systemctl enable --now nginx; systemctl reload nginx
  curl -fsS http://127.0.0.1:8080/ -o /dev/null || die "FrameNest не отвечает на 127.0.0.1:8080."
}
configure_firewall() {
  if have ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 80/tcp >/dev/null
    if [[ "$SEL_TCP" == 1 ]]; then ufw allow "$TCP_PORT/tcp" >/dev/null; fi
    if [[ "$SEL_XHTTP" == 1 ]]; then ufw allow "$XHTTP_PORT/tcp" >/dev/null; fi
    if [[ "$SEL_HY2" == 1 ]]; then ufw allow "$HY2_PORT/udp" >/dev/null; fi
    ufw allow "$SUBS_PORT/tcp" >/dev/null
  else
    warn "UFW не активен или не установлен. Проверь firewall VPS-провайдера."
  fi
  return 0
}
install_modules() {
  install -d -m 0755 "$CASCADE_LIB"
  [[ -f "$SCRIPT_DIR/cascade/cascade-setup.sh" ]] && install -m 0750 "$SCRIPT_DIR/cascade/cascade-setup.sh" "$CASCADE_SETUP"
  [[ -f "$SCRIPT_DIR/cascade/renew-geo.sh" ]] && install -m 0750 "$SCRIPT_DIR/cascade/renew-geo.sh" "$CASCADE_GEO_UPDATE"
}
write_menu_binary() {
  local source_file
  source_file="$(readlink -f "$0")"
  [[ "$source_file" == "$MENU_BIN" ]] && return 0
  install -o root -g root -m 0750 "$source_file" "$MENU_BIN"
}

create_user() {
  local name uuid sid spx tmp
  read -r -p "Имя пользователя: " name
  valid_client_name "$name" || { warn "Недопустимое имя."; return 1; }
  jq -e --arg e "$name" '.clients[]? | select(.email==$e)' "$USERS_FILE" >/dev/null && { warn "Пользователь уже существует."; return 1; }
  uuid="$(new_uuid)"; sid="$(random_hex 8)"; spx="/$(random_hex 6)"; tmp="$(mktemp)"
  jq --arg e "$name" --arg u "$uuid" --arg s "$sid" --arg p "$spx" \
    '.clients += [{email:$e,uuid:$u,short_id:$s,spider_x:$p,status:"active"}]' "$USERS_FILE" > "$tmp"
  mv -f "$tmp" "$USERS_FILE"; chmod 0600 "$USERS_FILE"
  rebuild_services; ensure_subscription_state; show_client "$name"
}
delete_user() {
  local name tmp
  list_users; read -r -p "Имя пользователя (0 — отмена): " name
  [[ "$name" == 0 ]] && return 0
  jq -e --arg e "$name" '.clients[]? | select(.email==$e)' "$USERS_FILE" >/dev/null || { warn "Пользователь не найден."; return 1; }
  [[ "$(jq '.clients|length' "$USERS_FILE")" -gt 1 ]] || { warn "Нельзя удалить последнего пользователя."; return 1; }
  tmp="$(mktemp)"; jq --arg e "$name" '.clients |= map(select(.email!=$e))' "$USERS_FILE" > "$tmp"; mv -f "$tmp" "$USERS_FILE"
  tmp="$(mktemp)"; jq --arg e "$name" '.subscriptions |= map(select(.email!=$e))' "$SUBS_STATE" > "$tmp"; mv -f "$tmp" "$SUBS_STATE"
  rm -f "$SUBS_ROOT/sub/"* 2>/dev/null || true
  chmod 0600 "$USERS_FILE" "$SUBS_STATE"; rebuild_services; ensure_subscription_state
}
list_users() {
  printf '\n%-24s %-36s %s\n' "ПОЛЬЗОВАТЕЛЬ" "UUID" "SHORT ID"
  jq -r '.clients[]? | [.email,.uuid,.short_id] | @tsv' "$USERS_FILE" |
    while IFS=$'\t' read -r e u s; do printf '%-24s %-36s %s\n' "$e" "$u" "$s"; done
}
show_client() {
  local name="$1" links line token
  jq -e --arg e "$name" '.clients[]? | select(.email==$e)' "$USERS_FILE" >/dev/null || { warn "Пользователь не найден."; return 1; }
  links="$(generate_client_links "$name")"
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    printf '\nСсылка:\n%s\nQR:\n' "$line"; qrencode -t UTF8 "$line"
  done <<< "$links"
  token="$(jq -r --arg e "$name" '.subscriptions[]? | select(.email==$e) | .token' "$SUBS_STATE" 2>/dev/null | head -n1 || true)"
  [[ -n "$token" ]] && printf '\nПодписка:\nhttps://%s:%s/sub/%s\n' "$DOMAIN" "$SUBS_PORT" "$token"
}
show_status() {
  echo "===== XRAY ====="
  if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then systemctl is-active xray || true; "$XRAY_BIN" run -test -config "$CONFIG" || true; else echo "not selected"; fi
  echo "===== HYSTERIA2 ====="
  if [[ "$SEL_HY2" == 1 ]]; then systemctl is-active hysteria-server || true; else echo "not selected"; fi
  [[ -x "$HY2_BIN" ]] && "$HY2_BIN" version 2>&1 | tail -n 3 || true
  echo "===== NGINX ====="; systemctl is-active nginx || true
  echo "===== PORTS ====="; ss -lntup 2>/dev/null | grep -E ":(80|$TCP_PORT|$XHTTP_PORT|$SUBS_PORT|$HY2_PORT)([[:space:]]|$)" || true
  echo "===== TLS ====="; openssl x509 -in "$CERT_FILE" -noout -subject -enddate 2>/dev/null || true
  if [[ "$SECURITY" == reality ]]; then
    printf 'REALITY mode: %s\nTarget: %s\nSNI: %s\nClient fingerprint: %s\n' "$REALITY_MODE" "$REALITY_TARGET" "$REALITY_SNI" "$FP"
  fi
}
rebuild_services() {
  if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then
    local candidate; candidate="$(build_xray_config)"; apply_xray_config "$candidate"
  fi
  if [[ "$SEL_HY2" == 1 ]]; then
    write_hysteria_config; systemctl restart hysteria-server || die "Не удалось перезапустить Hysteria2."
    systemctl is-active --quiet hysteria-server || die "Hysteria2 не активна."
  fi
  refresh_subscriptions
}
change_mask() {
  [[ "$SECURITY" == reality ]] || { warn "Маскировка REALITY доступна только при security=REALITY."; return 1; }
  local choice value
  cat <<'MASK'
1) Fingerprint клиента (chrome / firefox / safari)
2) REALITY SNI
3) REALITY target (локальный fallback / внешний сайт)
4) Перегенерировать shortId всех пользователей
0) Назад
MASK
  read -r -p "Выбор: " choice
  case "$choice" in
    1)
      read -r -p "Fingerprint: " value
      [[ "$value" == chrome || "$value" == firefox || "$value" == safari ]] || die "Допустимы chrome, firefox или safari."
      FP="$value"; save_settings; refresh_subscriptions
      ;;
    2)
      read -r -p "Новый SNI: " value; valid_domain "$value" || die "Некорректный SNI."
      if [[ "$REALITY_MODE" == external ]]; then
        local t; t="$(printf '%s' "$REALITY_TARGET" | sed 's/:443$//')"
        validate_external_target "$t" "$value"
      fi
      REALITY_SNI="$value"; save_settings; rebuild_services
      ;;
    3)
      read -r -p "Режим [1 — локальный сайт, 2 — внешний target]: " value
      case "$value" in
        1) REALITY_MODE=local; REALITY_TARGET="127.0.0.1:$MASK_LOCAL_PORT"; REALITY_SNI="$DOMAIN" ;;
        2)
          REALITY_MODE=external
          read -r -p "Внешний target (домен без порта): " REALITY_TARGET
          read -r -p "SNI [$REALITY_TARGET]: " value
          if [[ -z "$value" ]]; then REALITY_SNI="$REALITY_TARGET"; else REALITY_SNI="$value"; fi
          validate_external_target "$REALITY_TARGET" "$REALITY_SNI"
          REALITY_TARGET="$REALITY_TARGET:443"
          ;;
        *) warn "Неизвестный выбор."; return 1 ;;
      esac
      save_settings; configure_nginx; rebuild_services
      ;;
    4)
      local tmp; tmp="$(mktemp)"
      jq -c '.clients[]' "$USERS_FILE" | while IFS= read -r u; do
        jq --arg sid "$(random_hex 8)" '.short_id=$sid' <<< "$u"
      done > "$tmp"
      jq -s '{clients:.}' "$tmp" > "$USERS_FILE.new"; mv -f "$USERS_FILE.new" "$USERS_FILE"; rm -f "$tmp"
      chmod 0600 "$USERS_FILE"; rebuild_services
      ;;
    0) return 0 ;;
    *) warn "Неизвестный выбор." ;;
  esac
}
subscription_menu() {
  local choice email token tmp
  while true; do
    echo
    while IFS=$'\t' read -r email token; do printf '%s  https://%s:%s/sub/%s\n' "$email" "$DOMAIN" "$SUBS_PORT" "$token"; done \
      < <(jq -r '.subscriptions[]? | [.email,.token] | @tsv' "$SUBS_STATE" 2>/dev/null || true)
    echo "1) Создать/обновить подписку пользователя"; echo "2) Перевыпустить все токены"; echo "0) Назад"
    read -r -p "Выбор: " choice
    case "$choice" in
      1)
        list_users; read -r -p "Имя пользователя: " email
        jq -e --arg e "$email" '.clients[]? | select(.email==$e)' "$USERS_FILE" >/dev/null || { warn "Пользователь не найден."; continue; }
        token="$(random_hex 16)"; tmp="$(mktemp)"
        jq --arg e "$email" --arg t "$token" '.subscriptions = ((.subscriptions // []) | map(select(.email!=$e))) + [{email:$e,token:$t}]' "$SUBS_STATE" > "$tmp"
        mv -f "$tmp" "$SUBS_STATE"; chmod 0600 "$SUBS_STATE"; refresh_subscriptions
        printf 'Подписка: https://%s:%s/sub/%s\n' "$DOMAIN" "$SUBS_PORT" "$token"
        ;;
      2)
        tmp="$(mktemp)"; jq -n '{subscriptions:[]}' > "$tmp"; mv -f "$tmp" "$SUBS_STATE"
        ensure_subscription_state; info "Токены подписок заменены."
        ;;
      0) return 0 ;;
      *) warn "Неизвестный выбор." ;;
    esac
  done
}
run_cascade_setup() { [[ -x "$CASCADE_SETUP" ]] || { warn "Модуль каскада не найден."; return 1; }; bash "$CASCADE_SETUP"; }
run_geo_update() { [[ -x "$CASCADE_GEO_UPDATE" ]] || { warn "Модуль geo не найден."; return 1; }; bash "$CASCADE_GEO_UPDATE"; }
update_hysteria() {
  [[ "$SEL_HY2" == 1 ]] || { warn "Hysteria2 не выбрана."; return 1; }
  local committed="$INSTALL_COMMITTED"
  INSTALL_COMMITTED=0
  backup_current; install_hysteria_binary; write_hysteria_config
  systemctl restart hysteria-server
  systemctl is-active --quiet hysteria-server || die "Hysteria2 не запустилась после обновления."
  INSTALL_COMMITTED="$committed"
  info "Hysteria2 обновлена; служба активна."
}
start_services() {
  if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then systemctl start xray; fi
  if [[ "$SEL_HY2" == 1 ]]; then systemctl start hysteria-server; fi
  systemctl start nginx
  return 0
}
stop_services() {
  [[ "$SEL_HY2" == 1 ]] && systemctl stop hysteria-server || true
  [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]] && systemctl stop xray || true
}

menu_loop() {
  while true; do
    load_settings || die "Не найдены настройки. Запусти полную установку."
    printf '\n========== XRAY UNIFIED ==========\n'
    printf 'Домен: %s | Защита: %s | REALITY target: %s\n' "$DOMAIN" "$SECURITY" "$([[ "$SECURITY" == reality ]] && echo "$REALITY_TARGET" || echo 'n/a')"
    printf 'Транспорты: TCP=%s XHTTP=%s Hysteria2=%s\n' "$SEL_TCP" "$SEL_XHTTP" "$SEL_HY2"
    cat <<'MENU'
1) Полная переустановка / изменение транспортов (MIGRATE или CLEAN)
2) Создать пользователя
3) Список пользователей
4) Удалить пользователя
5) Ссылки и QR выбранного пользователя
6) Подписки
7) Настройка REALITY-маскировки
8) Каскадная маршрутизация
9) Обновить RU geo-базы
10) Статус служб, портов и сертификата
11) Запустить выбранные службы
12) Остановить выбранные службы
13) Обновить Hysteria2 (атомарная замена бинарника)
14) Перезапустить Xray / Hysteria2
0) Выход
MENU
    local choice email
    read -r -p "Выбор: " choice
    case "$choice" in
      1) install_flow ;;
      2) create_user || true ;;
      3) list_users ;;
      4) delete_user || true ;;
      5) list_users; read -r -p "Пользователь: " email; show_client "$email" || true ;;
      6) subscription_menu ;;
      7) change_mask || true ;;
      8) run_cascade_setup || true ;;
      9) run_geo_update || true ;;
      10) show_status ;;
      11) start_services ;;
      12) stop_services ;;
      13) update_hysteria || true ;;
      14)
        [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]] && systemctl restart xray || true
        [[ "$SEL_HY2" == 1 ]] && systemctl restart hysteria-server || true
        ;;
      0) exit 0 ;;
      *) warn "Неизвестный выбор." ;;
    esac
  done
}

parse_transports() {
  local raw="$1" item
  SEL_TCP=0; SEL_XHTTP=0; SEL_HY2=0
  raw="$(printf '%s' "$raw" | tr -d '[:space:]')"
  while IFS= read -r item; do
    case "$item" in
      1) SEL_TCP=1 ;;
      2) SEL_XHTTP=1 ;;
      3) SEL_HY2=1 ;;
      4) SEL_TCP=1; SEL_XHTTP=1; SEL_HY2=1 ;;
      *) return 1 ;;
    esac
  # read returns a non-zero status on the final unterminated line.
  # Emit a newline so a single choice (including "4") is always processed.
  done < <(printf '%s\n' "$raw" | tr ',' '\n')
  [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 || "$SEL_HY2" == 1 ]]
}

install_flow() {
  INSTALL_COMMITTED=0
  BACKUP_DIR=""
  local saved_domain saved_email choice mode answer target_input sni_input domain_input p
  local had_previous=0 mode_default target_default sni_default
  check_ubuntu
  if [[ -s "$CONFIG" || -s "$USERS_FILE" || -s "$SETTINGS_FILE" || -s "$HY2_CONFIG" || -f "$ROOT_DIR/.keys" ]]; then had_previous=1; fi
  install_packages
  ensure_xray_group
  if [[ -s "$SETTINGS_FILE" ]]; then
    load_settings
    EXISTING_TCP="$SEL_TCP"; EXISTING_XHTTP="$SEL_XHTTP"; EXISTING_HY2="$SEL_HY2"
  else
    DOMAIN="$(cat "$DOMAIN_FILE" 2>/dev/null || true)"
    EMAIL="$(legacy_get email)"
    EXISTING_TCP="$(legacy_get sel_tcp)"; EXISTING_TCP="${EXISTING_TCP:-0}"
    EXISTING_XHTTP="$(legacy_get sel_xhttp)"; EXISTING_XHTTP="${EXISTING_XHTTP:-0}"
    EXISTING_HY2="$(legacy_get sel_hy2)"; EXISTING_HY2="${EXISTING_HY2:-0}"
    if [[ -s "$CONFIG" ]]; then
      [[ "$EXISTING_TCP" == 1 ]] || EXISTING_TCP="$(jq -r '[.inbounds[]? | select(.protocol=="vless" and (.streamSettings.method=="raw" or .streamSettings.network=="tcp" or .streamSettings.network=="raw"))] | if length>0 then 1 else 0 end' "$CONFIG" 2>/dev/null || echo 0)"
      [[ "$EXISTING_XHTTP" == 1 ]] || EXISTING_XHTTP="$(jq -r '[.inbounds[]? | select(.protocol=="vless" and .streamSettings.network=="xhttp")] | if length>0 then 1 else 0 end' "$CONFIG" 2>/dev/null || echo 0)"
    fi
    if [[ -s "$HY2_CONFIG" || -x "$HY2_BIN" || "$(systemctl is-active hysteria-server 2>/dev/null || true)" == active ]]; then EXISTING_HY2=1; fi
    SECURITY="$(legacy_get security)"; SECURITY="${SECURITY:-tls}"
    SECURITY_TCP="$(legacy_get security_tcp)"; SECURITY_TCP="${SECURITY_TCP:-$SECURITY}"
    SECURITY_XHTTP="$(legacy_get security_xhttp)"; SECURITY_XHTTP="${SECURITY_XHTTP:-$SECURITY}"
    TCP_PORT="$(legacy_get tcp_port)"; TCP_PORT="${TCP_PORT:-443}"
    XHTTP_PORT="$(legacy_get xhttp_port)"; XHTTP_PORT="${XHTTP_PORT:-8443}"
    HY2_PORT="$(legacy_get hy2_port)"; HY2_PORT="${HY2_PORT:-443}"
    SUBS_PORT="$(legacy_get subs_port)"; SUBS_PORT="${SUBS_PORT:-9443}"
    MASK_LOCAL_PORT="$(legacy_get mask_local_port)"; MASK_LOCAL_PORT="${MASK_LOCAL_PORT:-8445}"
    ACME_WEBROOT="$(legacy_get acme_webroot)"; ACME_WEBROOT="${ACME_WEBROOT:-/var/www/xray-acme}"
    XHTTP_PATH="$(legacy_get mask_path)"; XHTTP_PATH="${XHTTP_PATH:-/}"
    FP="$(legacy_get fp)"; FP="${FP:-chrome}"
    HY2_OBFS="$(legacy_get hy2_obfs)"; HY2_OBFS="${HY2_OBFS:-no}"
    HY2_OBFS_PASSWORD="$(legacy_get hy2_obfs_password)"
    local legacy_target="" legacy_sni=""
    # A fresh install has no config.json yet. Do not run jq against a missing
    # file: with pipefail + set -e, that would terminate the installer silently.
    if [[ -s "$CONFIG" ]]; then
      legacy_target="$(jq -r '.inbounds[]? | .streamSettings.realitySettings.target // .streamSettings.realitySettings.dest // empty' "$CONFIG" 2>/dev/null | head -n1)" \
        || die "Не удалось прочитать старый REALITY target из $CONFIG."
      legacy_sni="$(jq -r '.inbounds[]? | .streamSettings.realitySettings.serverNames[0] // empty' "$CONFIG" 2>/dev/null | head -n1)" \
        || die "Не удалось прочитать старый REALITY SNI из $CONFIG."
    fi
    if [[ -n "$legacy_target" ]]; then
      if [[ "$legacy_target" == 127.0.0.1:* || "$legacy_target" == localhost:* ]]; then
        REALITY_MODE=local; REALITY_TARGET="$legacy_target"; MASK_LOCAL_PORT="${legacy_target##*:}"
      else
        REALITY_MODE=external; REALITY_TARGET="${legacy_target%:443}"
      fi
    fi
    [[ -z "$legacy_sni" ]] || REALITY_SNI="$legacy_sni"
  fi
  saved_domain="${DOMAIN:-$(cat "$DOMAIN_FILE" 2>/dev/null || true)}"
  saved_email="${EMAIL:-$(legacy_get email)}"

  cat <<'TRANSPORTS'
===== Выбор транспортов =====
1) VLESS TCP + Vision
2) VLESS XHTTP
3) Hysteria2 (QUIC/UDP)
4) Установить все три
Примеры: 1,3 или 1,2,3
TRANSPORTS
  read -r -p "Комбинация: " choice
  parse_transports "$choice" || die "Некорректный набор транспортов."
  if [[ "$EXISTING_TCP" == 1 || "$EXISTING_XHTTP" == 1 || "$EXISTING_HY2" == 1 ]]; then
    printf 'Уже установлено: TCP=%s XHTTP=%s Hysteria2=%s\n' "$EXISTING_TCP" "$EXISTING_XHTTP" "$EXISTING_HY2"
    read -r -p "Добавить выбранные транспорты к существующим [Y] или заменить набор [r]? " mode
    if [[ ! "$mode" =~ ^[Rr]$ ]]; then
      if [[ "$EXISTING_TCP" == 1 ]]; then SEL_TCP=1; fi
      if [[ "$EXISTING_XHTTP" == 1 ]]; then SEL_XHTTP=1; fi
      if [[ "$EXISTING_HY2" == 1 ]]; then SEL_HY2=1; fi
    fi
  fi

  read -r -p "Свой домен сервера [$saved_domain]: " domain_input
  if [[ -n "$domain_input" ]]; then DOMAIN="$(printf '%s' "$domain_input" | tr '[:upper:]' '[:lower:]')"; else DOMAIN="$saved_domain"; fi
  valid_domain "$DOMAIN" || die "Укажи корректный FQDN."
  read -r -p "Email Let's Encrypt [$saved_email]: " EMAIL
  if [[ -z "$EMAIL" ]]; then EMAIL="$saved_email"; fi
  [[ "$EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$ ]] || die "Некорректный email."
  getent ahostsv4 "$DOMAIN" >/dev/null 2>&1 || die "Домен не разрешается в IPv4. Проверь DNS A-запись."

  if [[ "$SEL_TCP" == 1 ]]; then
    local sec_tcp_default=2
    [[ "$SECURITY_TCP" == tls ]] && sec_tcp_default=1
    echo "Защита VLESS TCP: 1) TLS  2) REALITY"
    read -r -p "Выбор [$sec_tcp_default]: " choice
    if [[ "$choice" == 1 ]]; then SECURITY_TCP=tls
    elif [[ "$choice" == 2 ]]; then SECURITY_TCP=reality
    elif [[ -z "$choice" ]]; then
      if [[ "$sec_tcp_default" == 1 ]]; then SECURITY_TCP=tls; else SECURITY_TCP=reality; fi
    else die "Некорректная защита для TCP."; fi
  fi
  if [[ "$SEL_XHTTP" == 1 ]]; then
    local sec_xhttp_default=2
    [[ "$SECURITY_XHTTP" == tls ]] && sec_xhttp_default=1
    echo "Защита VLESS XHTTP: 1) TLS  2) REALITY"
    read -r -p "Выбор [$sec_xhttp_default]: " choice
    if [[ "$choice" == 1 ]]; then SECURITY_XHTTP=tls
    elif [[ "$choice" == 2 ]]; then SECURITY_XHTTP=reality
    elif [[ -z "$choice" ]]; then
      if [[ "$sec_xhttp_default" == 1 ]]; then SECURITY_XHTTP=tls; else SECURITY_XHTTP=reality; fi
    else die "Некорректная защита для XHTTP."; fi
  fi
  SECURITY=tls
  if [[ "$SEL_TCP" == 1 && "$SECURITY_TCP" == reality ]] || [[ "$SEL_XHTTP" == 1 && "$SECURITY_XHTTP" == reality ]]; then SECURITY=reality; fi

  REALITY_MODE="${REALITY_MODE:-local}"; MASK_LOCAL_PORT="${MASK_LOCAL_PORT:-8445}"
  if [[ "$SECURITY" == reality ]]; then
    if [[ "$SEL_XHTTP" == 1 && "$MASK_LOCAL_PORT" == "$XHTTP_PORT" ]]; then
      MASK_LOCAL_PORT=8445; REALITY_TARGET="127.0.0.1:$MASK_LOCAL_PORT"
      info "Локальный REALITY fallback перенесён на 8445, чтобы не конфликтовать с XHTTP."
    fi
    mode_default=1
    [[ "$REALITY_MODE" == external ]] && mode_default=2
    echo "REALITY target: 1) локальный сайт FrameNest  2) внешний HTTPS-сайт"
    read -r -p "Режим [$mode_default]: " choice
    if [[ -z "$choice" ]]; then choice="$mode_default"; fi
    if [[ "$choice" == 2 ]]; then
      REALITY_MODE=external
      target_default="$(printf '%s' "$REALITY_TARGET" | sed 's/:443$//')"
      read -r -p "Внешний REALITY target [$target_default]: " target_input
      if [[ -z "$target_input" ]]; then target_input="$target_default"; fi
      sni_default="${REALITY_SNI:-$target_input}"
      read -r -p "SNI [$sni_default]: " sni_input
      if [[ -z "$sni_input" ]]; then sni_input="$sni_default"; fi
      REALITY_TARGET="$target_input"; REALITY_SNI="$sni_input"
    elif [[ "$choice" == 1 ]]; then
      REALITY_MODE=local; REALITY_SNI="$DOMAIN"
      REALITY_TARGET="127.0.0.1:$MASK_LOCAL_PORT"
      read -r -p "Локальный порт REALITY fallback [$MASK_LOCAL_PORT]: " target_input
      if [[ -n "$target_input" ]]; then MASK_LOCAL_PORT="$target_input"; fi
      REALITY_TARGET="127.0.0.1:$MASK_LOCAL_PORT"
    else
      die "Некорректный выбор REALITY target."
    fi
  fi

  TCP_PORT="${TCP_PORT:-443}"; XHTTP_PORT="${XHTTP_PORT:-8444}"
  HY2_PORT="${HY2_PORT:-443}"; SUBS_PORT="${SUBS_PORT:-9443}"
  if [[ "$SEL_TCP" == 1 ]]; then read -r -p "TCP-порт VLESS TCP [$TCP_PORT]: " choice; if [[ -n "$choice" ]]; then TCP_PORT="$choice"; fi; fi
  if [[ "$SEL_XHTTP" == 1 ]]; then read -r -p "TCP-порт VLESS XHTTP [$XHTTP_PORT]: " choice; if [[ -n "$choice" ]]; then XHTTP_PORT="$choice"; fi; fi
  if [[ "$SEL_HY2" == 1 ]]; then read -r -p "UDP-порт Hysteria2 [$HY2_PORT]: " choice; if [[ -n "$choice" ]]; then HY2_PORT="$choice"; fi; fi
  read -r -p "Порт подписок HTTPS [$SUBS_PORT]: " choice; if [[ -n "$choice" ]]; then SUBS_PORT="$choice"; fi
  for p in "$TCP_PORT" "$XHTTP_PORT" "$HY2_PORT" "$SUBS_PORT" "$MASK_LOCAL_PORT"; do
    [[ "$p" =~ ^[0-9]+$ ]] && ((p>0 && p<65536)) || die "Некорректный порт: $p"
  done
  if [[ "$SEL_TCP" == 1 && "$SEL_XHTTP" == 1 && "$TCP_PORT" == "$XHTTP_PORT" ]]; then die "VLESS TCP и XHTTP не могут использовать один TCP-порт."; fi
  if [[ "$SUBS_PORT" == "$TCP_PORT" || "$SUBS_PORT" == "$XHTTP_PORT" || "$SUBS_PORT" == 80 || "$SUBS_PORT" == 443 ]]; then
    die "Порт подписок должен быть отдельным, например 9443."
  fi
  if [[ "$SECURITY" == reality && "$REALITY_MODE" == local ]] \
     && [[ "$MASK_LOCAL_PORT" == "$TCP_PORT" || "$MASK_LOCAL_PORT" == "$XHTTP_PORT" || "$MASK_LOCAL_PORT" == "$SUBS_PORT" ]]; then
    die "Локальный REALITY fallback не должен совпадать с публичным TCP-портом."
  fi

  read -r -p "Включить FrameNest как локальную заглушку/портал? [Y/n]: " answer
  if [[ "$answer" =~ ^[Nn]$ ]]; then MEDIA_ENABLED=0; else MEDIA_ENABLED=1; fi
  if [[ "$EXISTING_HY2" != 1 ]]; then HY2_OBFS=no; HY2_OBFS_PASSWORD=""; fi
  if [[ "$SEL_HY2" == 1 && "$EXISTING_HY2" != 1 ]]; then
    read -r -p "Включить Salamander obfuscation для Hysteria2? [y/N]: " answer
    if [[ "$answer" =~ ^[Yy]$ ]]; then HY2_OBFS=salamander; HY2_OBFS_PASSWORD="$(random_hex 16)"; fi
  elif [[ "$SEL_HY2" == 1 && "$EXISTING_HY2" == 1 ]]; then
    info "Параметры Hysteria2 obfs сохраняются: $HY2_OBFS."
  fi
  if [[ "$EXISTING_XHTTP" != 1 ]]; then XHTTP_PATH="/$(random_hex 12)"; fi
  FP="${FP:-chrome}"

  if [[ "$SECURITY" == reality && "$REALITY_MODE" == external ]]; then
    validate_external_target "$REALITY_TARGET" "$REALITY_SNI"
    REALITY_TARGET="$REALITY_TARGET:443"
  fi

  backup_current
  disable_managed_nginx_sites
  if [[ "$SEL_TCP" == 1 ]]; then assert_listener_owner tcp "$TCP_PORT" xray; fi
  if [[ "$SEL_XHTTP" == 1 ]]; then assert_listener_owner tcp "$XHTTP_PORT" xray; fi
  if [[ "$SEL_HY2" == 1 ]]; then assert_listener_owner udp "$HY2_PORT" hysteria; fi
  if port_in_use tcp "$SUBS_PORT"; then die "TCP/$SUBS_PORT занят; выбери другой порт подписок."; fi
  if [[ "$SECURITY" == reality && "$REALITY_MODE" == local ]] && port_in_use tcp "$MASK_LOCAL_PORT"; then
    die "Локальный REALITY fallback TCP/$MASK_LOCAL_PORT уже занят; выбери другой локальный порт."
  fi
  if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then install_xray; fi
  if [[ "$had_previous" == 1 ]]; then
    echo "Обнаружена предыдущая установка."
    echo "MIGRATE — сохранить users.json и UUID; CLEAN — создать нового пользователя."
    read -r -p "Режим MIGRATE [m] / CLEAN [C]: " mode
    if [[ "$mode" == m || "$mode" == M ]]; then initialize_users migrate; else initialize_users clean; fi
  else
    initialize_users clean
  fi

  install -d -o root -g xray -m 0750 "$ROOT_DIR" "$TLS_DIR"
  if [[ "$SECURITY" == reality && -z "$REALITY_PRIVATE" ]]; then generate_reality_keys; fi
  install_certificate "$DOMAIN" "$EMAIL"
  if [[ "$SEL_HY2" == 1 ]]; then install_hysteria_binary; install_hysteria_service; fi

  save_settings
  configure_nginx
  install_modules
  ensure_subscription_state

  if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then
    local candidate
    candidate="$(build_xray_config)"
    apply_xray_config "$candidate"
    systemctl enable xray >/dev/null
  else
    retire_unselected_xray
  fi
  if [[ "$SEL_HY2" == 1 ]]; then
    write_hysteria_config; install_hysteria_service; systemctl enable --now hysteria-server
  elif [[ "$EXISTING_HY2" == 1 ]]; then
    systemctl disable --now hysteria-server >/dev/null 2>&1 || true
  fi
  configure_firewall
  write_menu_binary
  INSTALL_COMMITTED=1
  info "Установка завершена."
  show_status
  show_client "$(jq -r .clients[0].email "$USERS_FILE")"
  return 0
}

main() {
  require_root "$@"
  if [[ "$#" -gt 0 && "$1" == --install ]]; then install_flow; menu_loop; return; fi
  if [[ -s "$SETTINGS_FILE" && -s "$USERS_FILE" ]]; then
    load_settings; install_modules; write_menu_binary; menu_loop
  else
    install_flow
    menu_loop
  fi
}
main "$@"
