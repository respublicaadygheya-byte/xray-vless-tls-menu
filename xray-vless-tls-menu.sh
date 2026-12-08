#!/usr/bin/env bash
# One-shot Xray VLESS + TCP + TLS installer for Ubuntu.
# No interactive management menu, VLESS URI generation, or QR codes.

set -Eeuo pipefail

CONFIG="/usr/local/etc/xray/config.json"
XRAY_DIR="/usr/local/etc/xray"
XRAY_BIN="/usr/local/bin/xray"
DOMAIN_DIR="/etc/xray"
TLS_DIR="/etc/xray/tls"
DOMAIN_FILE="/etc/xray/domain"
CERT_FILE="/etc/xray/tls/fullchain.pem"
KEY_FILE="/etc/xray/tls/private.key"
ACME_BIN="/root/.acme.sh/acme.sh"

info() { printf '\n[+] %s\n' "$*"; }
warn() { printf '\n[!] %s\n' "$*" >&2; }
die()  { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }

require_root() {
  if [[ "$EUID" -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 || die "Запусти скрипт от root (sudo не найден)."
    exec sudo -E bash "$0" "$@"
  fi
}

check_ubuntu() {
  [[ -r /etc/os-release ]] || die "Не найден /etc/os-release."
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "$ID" == "ubuntu" ]] || die "Поддерживается Ubuntu. Обнаружено: $PRETTY_NAME."
}

port_in_use() {
  local port="$1"
  ss -ltnH 2>/dev/null | awk -v p="$port" '$4 ~ (":" p "$") { found=1 } END { exit !found }'
}

install_packages() {
  info "Устанавливаю необходимые системные пакеты"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates curl jq iproute2 openssl
}

configure_ufw_if_active() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    info "UFW активен: разрешаю входящие TCP 80 и 443"
    ufw allow 80/tcp
    ufw allow 443/tcp
  else
    info "UFW не активен или не установлен; правила firewall не меняю"
  fi
}

install_xray_if_needed() {
  if [[ -x "$XRAY_BIN" ]] && systemctl list-unit-files xray.service --no-legend 2>/dev/null | grep -q '^xray.service'; then
    info "Xray уже установлен; повторная установка не требуется"
    return
  fi

  info "Устанавливаю официальный Xray-core"
  curl -fsSL "https://github.com/XTLS/Xray-install/raw/main/install-release.sh" -o /tmp/xray-install-release.sh
  bash /tmp/xray-install-release.sh install
  [[ -x "$XRAY_BIN" ]] || die "Официальный установщик не создал $XRAY_BIN"
}

install_acme_and_certificate() {
  local domain="$1" email="$2"

  if [[ ! -x "$ACME_BIN" ]]; then
    info "Устанавливаю acme.sh"
    curl -fsSL https://get.acme.sh | sh -s email="$email"
  fi
  [[ -x "$ACME_BIN" ]] || die "Не удалось установить acme.sh."

  info "Настраиваю Let's Encrypt и выпускаю TLS-сертификат"
  "$ACME_BIN" --set-default-ca --server letsencrypt
  "$ACME_BIN" --issue --standalone -d "$domain"

  install -d -o root -g xray -m 0750 "$DOMAIN_DIR" "$TLS_DIR"
  touch "$CERT_FILE" "$KEY_FILE"
  chown root:xray "$CERT_FILE" "$KEY_FILE"
  chmod 0640 "$CERT_FILE" "$KEY_FILE"

  "$ACME_BIN" --install-cert -d "$domain" \
    --key-file "$KEY_FILE" \
    --fullchain-file "$CERT_FILE"

  chown root:xray "$CERT_FILE" "$KEY_FILE"
  chmod 0640 "$CERT_FILE" "$KEY_FILE"
}

install_flow() {
  local domain email old_answer client_uuid tmp candidate backup=""

  check_ubuntu
  install_packages

  read -r -p "Домен для TLS (например, vpn.example.com): " domain
  domain="$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]')"
  [[ "$domain" =~ ^[a-z0-9][a-z0-9.-]*[a-z0-9]$ && "$domain" == *.* ]] || die "Укажи корректное доменное имя, не IP-адрес."

  read -r -p "Email для Let's Encrypt: " email
  [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$ ]] || die "Укажи корректный email."

  getent ahostsv4 "$domain" >/dev/null 2>&1 || die "Домен не разрешается в IPv4. Создай DNS A-запись на IP этого VPS."

  for port in 80 443; do
    if port_in_use "$port"; then
      die "TCP-порт $port уже занят. Освободи его перед установкой."
    fi
  done

  configure_ufw_if_active
  install_xray_if_needed
  getent group xray >/dev/null 2>&1 || die "После установки не найдена группа xray."

  install -d -o root -g xray -m 0750 "$XRAY_DIR" "$DOMAIN_DIR" "$TLS_DIR"

  if [[ -s "$CONFIG" ]]; then
    warn "Найден существующий конфиг Xray: $CONFIG"
    read -r -p "Заменить его конфигурацией VLESS + TLS? Текущий файл будет сохранён. [y/N] " old_answer
    [[ "$old_answer" =~ ^[YyДд]$ ]] || die "Остановлено без изменения существующего конфига."
  fi

  install_acme_and_certificate "$domain" "$email"

  client_uuid="$("$XRAY_BIN" uuid)"
  [[ -n "$client_uuid" ]] || die "Не удалось сгенерировать UUID."

  info "Создаю конфигурацию VLESS + TCP + TLS"
  tmp="$(mktemp "$XRAY_DIR/config.XXXXXX")"
  candidate="$tmp.json"
  mv "$tmp" "$candidate"

  jq -n --arg cert "$CERT_FILE" --arg key "$KEY_FILE" --arg uuid "$client_uuid" '{
    log: {loglevel: "warning"},
    inbounds: [{
      port: 443,
      protocol: "vless",
      settings: {
        clients: [{id: $uuid, email: "default"}],
        decryption: "none"
      },
      streamSettings: {
        network: "tcp",
        security: "tls",
        tlsSettings: {
          minVersion: "1.2",
          certificates: [{certificateFile: $cert, keyFile: $key}]
        }
      },
      sniffing: {enabled: true, destOverride: ["http", "tls"]}
    }],
    outbounds: [{protocol: "freedom", tag: "direct"}]
  }' > "$candidate"

  chown root:xray "$candidate"
  chmod 0640 "$candidate"

  # Xray detects the config format from the .json suffix. Keep that suffix
  # on the temporary file so the validation step can parse it correctly.
  if ! "$XRAY_BIN" run -test -config "$candidate"; then
    rm -f "$candidate"
    die "Проверка конфигурации Xray не пройдена. Текущий конфиг оставлен без изменений."
  fi

  if [[ -s "$CONFIG" ]]; then
    backup="$CONFIG.backup.$(date -u +%Y%m%dT%H%M%SZ)"
    cp -a "$CONFIG" "$backup"
  fi
  mv -f "$candidate" "$CONFIG"
  chown root:xray "$CONFIG"
  chmod 0640 "$CONFIG"

  info "Запускаю Xray"
  systemctl enable xray
  if ! systemctl restart xray; then
    warn "Xray не запустился с новой конфигурацией."
    if [[ -n "$backup" && -s "$backup" ]]; then
      cp -a "$backup" "$CONFIG"
      systemctl restart xray || true
      die "Исходный конфиг восстановлен из $backup. Посмотри journalctl -u xray."
    fi
    die "Посмотри журнал: journalctl -u xray -n 80 --no-pager"
  fi
  systemctl is-active --quiet xray || die "Xray не активен. Посмотри: journalctl -u xray -n 80 --no-pager"

  printf '%s\n' "$domain" > "$DOMAIN_FILE"
  chown root:xray "$DOMAIN_FILE"
  chmod 0640 "$DOMAIN_FILE"

  # Register the renewal hook after Xray is running. acme.sh renews the
  # certificate automatically and restarts Xray after a successful renewal.
  "$ACME_BIN" --install-cert -d "$domain" \
    --key-file "$KEY_FILE" \
    --fullchain-file "$CERT_FILE" \
    --reloadcmd "chown root:xray '$CERT_FILE' '$KEY_FILE' && chmod 0640 '$CERT_FILE' '$KEY_FILE' && systemctl restart xray"

  chown root:xray "$CERT_FILE" "$KEY_FILE"
  chmod 0640 "$CERT_FILE" "$KEY_FILE"

  printf '\n==============================================\n'
  printf 'Установка завершена.\n'
  printf 'Сервер: %s\n' "$domain"
  printf 'Порт: 443/TCP\n'
  printf 'Протокол: VLESS\n'
  printf 'Транспорт: TCP\n'
  printf 'Защита: TLS\n'
  printf 'UUID: %s\n' "$client_uuid"
  printf '\nМеню управления, VLESS-ссылки и QR-коды не создаются.\n'
  printf 'Убедись, что TCP 80 и 443 разрешены также во внешнем firewall провайдера.\n'
  printf '==============================================\n'
}

require_root "$@"
install_flow
