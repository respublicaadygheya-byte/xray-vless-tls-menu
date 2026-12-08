#!/usr/bin/env bash
# Xray VLESS + TCP + TLS menu for Ubuntu (IPv4, port 443)
# Installs official Xray-core, obtains a Let's Encrypt certificate via acme.sh,
# and provides basic client management.

set -Eeuo pipefail

CONFIG="/usr/local/etc/xray/config.json"
XRAY_DIR="/usr/local/etc/xray"
XRAY_BIN="/usr/local/bin/xray"
XRAY_SERVICE="xray"
BASE_DIR="/etc/xray"
TLS_DIR="/etc/xray/tls"
DOMAIN_FILE="/etc/xray/domain"
CERT_FILE="/etc/xray/tls/fullchain.pem"
KEY_FILE="/etc/xray/tls/private.key"
ACME_BIN="/root/.acme.sh/acme.sh"
MENU_BIN="/usr/local/bin/xray-tls-menu"

info() { printf '\n[+] %s\n' "$*"; }
warn() { printf '\n[!] %s\n' "$*" >&2; }
die()  { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }

require_root() {
  if [[ \${EUID} -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 || die "Запусти скрипт от root (sudo не найден)."
    exec sudo -E bash "$(readlink -f "\${BASH_SOURCE[0]}")" "$@"
  fi
}

port_in_use() {
  local port="$1"
  ss -ltnH 2>/dev/null | awk '{print $4}' | grep -Eq ":\${port}$"
}

check_ubuntu() {
  [[ -r /etc/os-release ]] || die "Не найден /etc/os-release."
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "\${ID:-}" == "ubuntu" ]] || die "Этот скрипт рассчитан на Ubuntu. Обнаружено: \${PRETTY_NAME:-неизвестно}."
}

install_packages() {
  info "Устанавливаю необходимые системные пакеты"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates curl jq qrencode iproute2 openssl
}

set_firewall_rules() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    info "UFW активен: разрешаю TCP 80 и 443"
    ufw allow 80/tcp
    ufw allow 443/tcp
  else
    info "UFW не активен или не установлен; правила firewall не меняю"
  fi
}

validate_config() {
  local candidate="$1"
  "$XRAY_BIN" run -test -config "$candidate"
}

backup_and_apply_config() {
  local candidate="$1"
  local backup
  validate_config "$candidate" || {
    rm -f "$candidate"
    die "Проверка конфигурации Xray не пройдена. Текущий конфиг оставлен без изменений."
  }

  backup="\${CONFIG}.bak.$(date -u +%Y%m%dT%H%M%SZ).$$"
  cp -a "$CONFIG" "$backup"
  chown root:xray "$candidate"
  chmod 0640 "$candidate"
  mv -f "$candidate" "$CONFIG"

  if ! systemctl restart "$XRAY_SERVICE"; then
    warn "Xray не запустился после изменения. Возвращаю резервную копию."
    cp -a "$backup" "$CONFIG"
    systemctl restart "$XRAY_SERVICE" || true
    die "Изменение отменено. Диагностика: journalctl -u xray -n 80 --no-pager"
  fi
  info "Конфигурация применена. Резервная копия: $backup"
}

make_link() {
  local uuid="$1" name="$2" domain
  domain="$(cat "$DOMAIN_FILE")"
  printf 'vless://%s@%s:443?encryption=none&security=tls&sni=%s&type=tcp#%s\n' \
    "$uuid" "$domain" "$domain" "$name"
}

list_users() {
  local count
  count="$(jq '.inbounds[0].settings.clients | length' "$CONFIG")"
  if [[ "$count" -eq 0 ]]; then
    echo "Клиентов пока нет."
    return 0
  fi
  printf '\n%-4s %-24s %s\n' "№" "ИМЯ" "UUID"
  printf '%-4s %-24s %s\n' "---" "------------------------" "------------------------------------"
  jq -r '.inbounds[0].settings.clients | to_entries[] | "\(.key + 1)\t\(.value.email // "client")\t\(.value.id)"' "$CONFIG" |
    while IFS=$'\t' read -r n name uuid; do
      printf '%-4s %-24s %s\n' "$n" "$name" "$uuid"
    done
}

add_user() {
  local name uuid candidate link
  read -r -p "Имя клиента (латиница, цифры, . _ -): " name
  [[ "$name" =~ ^[A-Za-z0-9._-]{1,32}$ ]] || { warn "Недопустимое имя."; return 1; }
  if jq -e --arg name "$name" '.inbounds[0].settings.clients[]? | select(.email == $name)' "$CONFIG" >/dev/null; then
    warn "Клиент с таким именем уже существует."
    return 1
  fi

  uuid="$("$XRAY_BIN" uuid)"
  candidate="$(mktemp "\${XRAY_DIR}/config.json.tmp.XXXXXX")"
  jq --arg id "$uuid" --arg name "$name" \
    '.inbounds[0].settings.clients += [{"id":$id,"email":$name}]' \
    "$CONFIG" > "$candidate"
  backup_and_apply_config "$candidate"

  link="$(make_link "$uuid" "$name")"
  printf '\nСсылка клиента %s:\n%s\n' "$name" "$link"
  if command -v qrencode >/dev/null 2>&1; then
    printf '\nQR-код:\n'
    qrencode -t UTF8 "$link"
  fi
}

delete_user() {
  local count number index candidate
  list_users
  count="$(jq '.inbounds[0].settings.clients | length' "$CONFIG")"
  [[ "$count" -gt 0 ]] || return 0
  read -r -p "Номер клиента для удаления (0 — отмена): " number
  [[ "$number" =~ ^[0-9]+$ ]] || { warn "Нужно ввести номер."; return 1; }
  [[ "$number" -eq 0 ]] && return 0
  (( number >= 1 && number <= count )) || { warn "Нет такого номера."; return 1; }
  index=$((number - 1))
  candidate="$(mktemp "\${XRAY_DIR}/config.json.tmp.XXXXXX")"
  jq --argjson index "$index" 'del(.inbounds[0].settings.clients[$index])' "$CONFIG" > "$candidate"
  backup_and_apply_config "$candidate"
  info "Клиент удалён. Его UUID больше не принимается сервером."
}

show_links() {
  local rows uuid name link
  rows="$(jq '.inbounds[0].settings.clients | length' "$CONFIG")"
  [[ "$rows" -gt 0 ]] || { echo "Клиентов пока нет."; return 0; }
  while IFS=$'\t' read -r uuid name; do
    link="$(make_link "$uuid" "$name")"
    printf '\n[%s]\n%s\n' "$name" "$link"
  done < <(jq -r '.inbounds[0].settings.clients[] | [.id, (.email // "client")] | @tsv' "$CONFIG")
}

renew_certificate() {
  [[ -x "$ACME_BIN" ]] || die "acme.sh не найден: $ACME_BIN"
  info "Проверяю автоматическое продление сертификатов (без принудительного перевыпуска)"
  "$ACME_BIN" --cron
}

show_status() {
  echo
  systemctl --no-pager --full status "$XRAY_SERVICE" || true
  echo
  echo "Слушающие TCP-порты 443:"
  ss -lntp 2>/dev/null | awk 'NR == 1 || $4 ~ /:443$/'
  echo
  echo "Срок действия сертификата:"
  if [[ -s "$CERT_FILE" ]]; then
    openssl x509 -in "$CERT_FILE" -noout -subject -enddate 2>/dev/null || true
  else
    echo "Сертификат не найден."
  fi
}

menu_loop() {
  [[ -s "$CONFIG" && -s "$DOMAIN_FILE" ]] || die "Установка не завершена. Запусти скрипт без параметров для установки."
  while true; do
    printf '\n========== Xray VLESS + TLS ==========' 
    printf '\nДомен: %s | Порт: 443/TCP\n' "$(cat "$DOMAIN_FILE")"
    cat <<'MENU'

1) Добавить клиента (UUID + ссылка + QR)
2) Показать клиентов
3) Удалить клиента
4) Показать VLESS-ссылки всех клиентов
5) Перезапустить Xray
6) Статус Xray и сертификата
7) Проверить продление сертификата
0) Выход
MENU
    read -r -p "Выбери пункт: " choice
    case "$choice" in
      1) add_user || true ;;
      2) list_users ;;
      3) delete_user || true ;;
      4) show_links ;;
      5) systemctl restart "$XRAY_SERVICE" && info "Xray перезапущен." ;;
      6) show_status ;;
      7) renew_certificate ;;
      0) exit 0 ;;
      *) warn "Неизвестный пункт меню." ;;
    esac
  done
}

install_flow() {
  local domain email acme_url old_answer candidate

  check_ubuntu
  read -r -p "Домен для TLS (например, vpn.example.com): " domain
  domain="\${domain,,}"
  [[ "$domain" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && "$domain" == *.* ]] || die "Укажи корректное доменное имя, не IP-адрес."
  read -r -p "Email для уведомлений Let's Encrypt: " email
  [[ "$email" == *@*.* ]] || die "Укажи корректный email."

  getent ahostsv4 "$domain" >/dev/null 2>&1 || die "Домен не разрешается в IPv4. Сначала создай DNS A-запись на IP этого VPS."
  if port_in_use 443; then
    die "TCP-порт 443 уже занят. Освободи его перед установкой."
  fi
  if port_in_use 80; then
    die "TCP-порт 80 занят. Он нужен для выпуска и продления сертификата через HTTP-01."
  fi

  install_packages
  set_firewall_rules

  if [[ -s "$CONFIG" ]]; then
    warn "Найден существующий конфиг Xray: $CONFIG"
    read -r -p "Заменить его новым VLESS + TLS конфигом? Текущий будет сохранён как backup. [y/N] " old_answer
    [[ "$old_answer" =~ ^[YyДд]$ ]] || die "Остановлено без изменения существующего конфига."
  fi

  info "Устанавливаю официальный Xray-core"
  curl -fsSL "https://github.com/XTLS/Xray-install/raw/main/install-release.sh" -o /tmp/xray-install-release.sh
  bash /tmp/xray-install-release.sh install
  [[ -x "$XRAY_BIN" ]] || die "Официальный установщик не создал $XRAY_BIN"
  getent group xray >/dev/null 2>&1 || die "После установки не найдена группа xray. Проверь официальный установщик."

  install -d -o root -g xray -m 0750 "$BASE_DIR" "$TLS_DIR"
  printf '%s\n' "$domain" > "$DOMAIN_FILE"
  chown root:xray "$DOMAIN_FILE"
  chmod 0640 "$DOMAIN_FILE"

  info "Устанавливаю acme.sh и выпускаю сертификат Let's Encrypt"
  if [[ ! -x "$ACME_BIN" ]]; then
    curl -fsSL https://get.acme.sh | sh -s email="$email"
  fi
  [[ -x "$ACME_BIN" ]] || die "Не удалось установить acme.sh."
  "$ACME_BIN" --set-default-ca --server letsencrypt
  "$ACME_BIN" --issue --standalone -d "$domain"

  # Pre-create certificate files with permissions required by the hardened Xray service.
  touch "$CERT_FILE" "$KEY_FILE"
  chown root:xray "$CERT_FILE" "$KEY_FILE"
  chmod 0640 "$CERT_FILE" "$KEY_FILE"
  "$ACME_BIN" --install-cert -d "$domain" \
    --key-file "$KEY_FILE" \
    --fullchain-file "$CERT_FILE"
  chown root:xray "$CERT_FILE" "$KEY_FILE"
  chmod 0640 "$CERT_FILE" "$KEY_FILE"

  info "Создаю конфигурацию VLESS + TCP + TLS"
  install -d -o root -g xray -m 0750 "$XRAY_DIR"
  candidate="$(mktemp "\${XRAY_DIR}/config.json.tmp.XXXXXX")"
  jq -n --arg cert "$CERT_FILE" --arg key "$KEY_FILE" '{
    log: {loglevel: "warning"},
    inbounds: [{
      port: 443,
      protocol: "vless",
      settings: {clients: [], decryption: "none"},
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
  validate_config "$candidate" || {
    rm -f "$candidate"
    die "Xray не принял новую конфигурацию. Существующий конфиг не изменён."
  }
  if [[ -s "$CONFIG" ]]; then
    cp -a "$CONFIG" "\${CONFIG}.bak.$(date -u +%Y%m%dT%H%M%SZ).$$"
  fi
  mv -f "$candidate" "$CONFIG"

  info "Запускаю Xray"
  systemctl enable xray
  systemctl restart xray || systemctl start xray
  systemctl is-active --quiet xray || die "Служба Xray не запустилась. Посмотри: journalctl -u xray -n 80 --no-pager"

  # Persist a renewal hook. It repairs ownership/mode and reloads Xray after renewal.
  "$ACME_BIN" --install-cert -d "$domain" \
    --key-file "$KEY_FILE" \
    --fullchain-file "$CERT_FILE" \
    --reloadcmd "chown root:xray '$CERT_FILE' '$KEY_FILE' && chmod 0640 '$CERT_FILE' '$KEY_FILE' && systemctl restart xray"
  chown root:xray "$CERT_FILE" "$KEY_FILE"
  chmod 0640 "$CERT_FILE" "$KEY_FILE"

  # Keep a root-owned copy so the management menu is available after SSH reconnects.
  local script_path
  script_path="$(readlink -f "\${BASH_SOURCE[0]}")"
  install -o root -g root -m 0750 "$script_path" "$MENU_BIN"

  info "Готово. Создаю первого клиента 'main'"
  local first_uuid
  first_uuid="$("$XRAY_BIN" uuid)"
  candidate="$(mktemp "\${XRAY_DIR}/config.json.tmp.XXXXXX")"
  jq --arg id "$first_uuid" '.inbounds[0].settings.clients += [{"id":$id,"email":"main"}]' "$CONFIG" > "$candidate"
  backup_and_apply_config "$candidate"

  printf '\n==============================================\n'
  printf 'Установка завершена. Домен: %s\n' "$domain"
  printf 'Протокол: VLESS + TCP + TLS | Порт: 443\n'
  printf 'Меню управления: sudo %s\n' "$MENU_BIN"
  printf '\nVLESS-ссылка первого клиента:\n'
  make_link "$first_uuid" "main"
  printf '\nQR-код:\n'
  qrencode -t UTF8 "$(make_link "$first_uuid" "main")"
  printf '\nПроверь, что у провайдера VPS открыты входящие TCP 80 и 443.\n'
  printf 'Для установки сертификата DNS A домена должен указывать на IP этого сервера.\n'
  printf '==============================================\n'

  menu_loop
}

require_root "$@"
if [[ "\${1:-}" == "--menu" ]] || { [[ -s "$CONFIG" ]] && [[ -s "$DOMAIN_FILE" ]]; }; then
  menu_loop
else
  install_flow
fi
