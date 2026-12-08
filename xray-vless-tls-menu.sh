#!/usr/bin/env bash
# Xray VLESS + TCP + TLS installer with an interactive client menu.
# Provides VLESS URI text and QR codes for each client.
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
MENU_BIN="/usr/local/bin/xray-tls-menu"
WEB_ROOT="/var/www/framenest"
SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f "$0")")" && pwd)"
CASCADE_LIB="/usr/local/lib/xray-tls-menu"
CASCADE_SETUP="$CASCADE_LIB/cascade-setup.sh"
CASCADE_GEO_UPDATE="$CASCADE_LIB/renew-geo.sh"

info() { printf '\n[+] %s\n' "$*"; }
warn() { printf '\n[!] %s\n' "$*" >&2; }
die()  { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }

require_root() {
  if [[ "$EUID" -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 || die "Запусти скрипт от root (sudo не найден)."
    exec sudo -E bash "$(readlink -f "$0")" "$@"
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
  apt-get install -y --no-install-recommends ca-certificates curl git jq iproute2 openssl qrencode nginx
}


configure_placeholder_site() {
  local source_file="$SCRIPT_DIR/site/index.html"
  local nginx_file="/etc/nginx/sites-available/framenest-placeholder"

  info "Настраиваю сайт-заглушку FrameNest"
  if ! command -v nginx >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends nginx
  fi
  if [[ -f "$source_file" ]]; then
    install -d -o root -g root -m 0755 "$WEB_ROOT"
    install -o root -g root -m 0644 "$source_file" "$WEB_ROOT/index.html"
  elif [[ ! -s "$WEB_ROOT/index.html" ]]; then
    die "Не найден site/index.html. Загрузи полный репозиторий с GitHub и повтори запуск."
  fi

  cat > "$nginx_file" <<'NGINX'
server {
    listen 127.0.0.1:8080;
    server_name _;
    root /var/www/framenest;
    index index.html;

    access_log /var/log/nginx/framenest.access.log;
    error_log  /var/log/nginx/framenest.error.log;

    location / {
        try_files $uri $uri/ =404;
    }


}
NGINX

  rm -f /etc/nginx/sites-enabled/default
  ln -sfn "$nginx_file" /etc/nginx/sites-enabled/framenest-placeholder
  nginx -t || die "Конфигурация Nginx не прошла проверку."
  systemctl enable --now nginx
  systemctl reload nginx
  curl -fsS http://127.0.0.1:8080/ -o /dev/null || die "Сайт FrameNest не отвечает на 127.0.0.1:8080."
  info "Сайт FrameNest доступен через локальный fallback Nginx."
}

ensure_xray_fallback() {
  local candidate
  jq -e '.inbounds[]? | select(.protocol == "vless" and .port == 443 and .streamSettings.security == "tls")' "$CONFIG" >/dev/null \
    || die "Не найден VLESS + TLS inbound на TCP/443."

  if jq -e '
    .inbounds[]?
    | select(.protocol == "vless" and .port == 443)
    | ((.settings.fallbacks // []) | any(.dest == "127.0.0.1:8080"))
      and ((.streamSettings.tlsSettings.alpn // []) | index("http/1.1") != null)
  ' "$CONFIG" >/dev/null; then
    info "Xray fallback для сайта уже настроен"
    return 0
  fi

  info "Добавляю Xray fallback на локальный сайт FrameNest"
  candidate="$(new_config_temp)"
  jq '
    (.inbounds[] | select(.protocol == "vless" and .port == 443) | .settings.fallbacks) =
      (((.inbounds[] | select(.protocol == "vless" and .port == 443) | (.settings.fallbacks // []))
        | map(select((.name // "") != "" or (.alpn // "") != "" or (.path // "") != "")))
        + [{"dest":"127.0.0.1:8080"}])
    |
    (.inbounds[] | select(.protocol == "vless" and .port == 443) | .streamSettings.tlsSettings.alpn) = ["http/1.1"]
  ' "$CONFIG" > "$candidate"
  apply_config "$candidate"
}

show_site_status() {
  if curl -fsS http://127.0.0.1:8080/ -o /dev/null; then
    printf "Сайт FrameNest: доступен через HTTPS на домене %s\n" "$(cat "$DOMAIN_FILE")"
    printf "Локальный backend: 127.0.0.1:8080 (не открыт извне)\n"
  else
    warn "Сайт-заглушка недоступен. Проверь: systemctl status nginx"
  fi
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
    info "Xray уже установлен; использую существующую установку"
    return
  fi
  info "Устанавливаю официальный Xray-core"
  local installer="/tmp/xray-install-release.sh"
  curl --fail --location --show-error --retry 5 --retry-all-errors \
    --retry-delay 3 --connect-timeout 20 --max-time 300 \
    "https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
    -o "$installer" || die "Не удалось скачать официальный установщик Xray после повторных попыток."

  # The upstream installer retries curl downloads, but its default retry window
  # is only 60 seconds. Extend it for slow/unstable VPS routes while preserving
  # its archive checksum verification.
  local upstream_curl retry_line
  retry_line='  "$(type -P curl)" -q -L --retry 5 --retry-delay 10 --retry-max-time 60 "$@"'
  if grep -Fq "$retry_line" "$installer"; then
    sed -i 's/--retry 5 --retry-delay 10 --retry-max-time 60/--retry 10 --retry-all-errors --retry-delay 5 --retry-max-time 300 --connect-timeout 20/' "$installer"
  else
    die "Неизвестная версия официального установщика Xray: не найдена ожидаемая настройка повторных загрузок. Остановлено без запуска."
  fi

  bash "$installer" install || die "Официальный установщик Xray завершился с ошибкой. Повтори запуск после проверки сетевого доступа."
  [[ -x "$XRAY_BIN" ]] || die "Официальный установщик не создал $XRAY_BIN"
}

install_acme() {
  if [[ ! -x "$ACME_BIN" ]]; then
    local work_dir attempt installed="no"
    info "Устанавливаю acme.sh из официального GitHub-репозитория"
    work_dir="$(mktemp -d /tmp/acme-sh-install.XXXXXX)"

    # Use the upstream-supported Git installation path instead of piping
    # get.acme.sh through curl. Retry transient GitHub TLS/network failures.
    for attempt in 1 2 3; do
      rm -rf "$work_dir/source"
      if timeout 300 git -c http.version=HTTP/1.1 \
        -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=60 \
        clone --depth 1 --single-branch \
        https://github.com/acmesh-official/acme.sh.git "$work_dir/source"; then
        installed="yes"
        break
      fi
      warn "Не удалось скачать acme.sh (попытка $attempt/3)."
      sleep 3
    done

    if [[ "$installed" != "yes" ]]; then
      rm -rf "$work_dir"
      die "Не удалось получить acme.sh из официального GitHub-репозитория после трёх попыток."
    fi

    # acme.sh copies its entry script and hook folders by relative path,
    # so installation must run with the cloned repository as the working dir.
    if ! (cd "$work_dir/source" && bash ./acme.sh --install -m "$1"); then
      rm -rf "$work_dir"
      die "Установка acme.sh завершилась с ошибкой."
    fi
    rm -rf "$work_dir"
  fi
  [[ -x "$ACME_BIN" ]] || die "Не удалось установить acme.sh."
  "$ACME_BIN" --set-default-ca --server letsencrypt
}

install_certificate() {
  local domain="$1" email="$2" cert_ok="no"

  if [[ -s "$CERT_FILE" && -s "$KEY_FILE" ]] && openssl x509 -in "$CERT_FILE" -checkhost "$domain" -noout >/dev/null 2>&1; then
    cert_ok="yes"
    info "Найден действующий сертификат для $domain — повторный выпуск не требуется"
  fi

  install_acme "$email"

  if [[ "$cert_ok" != "yes" ]]; then
    port_in_use 80 && die "TCP-порт 80 занят. Освободи его для выпуска сертификата Let's Encrypt."
    info "Выпускаю TLS-сертификат Let's Encrypt"
    "$ACME_BIN" --issue --standalone -d "$domain"
  fi

  install -d -o root -g xray -m 0750 "$DOMAIN_DIR" "$TLS_DIR"
  touch "$CERT_FILE" "$KEY_FILE"
  chown root:xray "$CERT_FILE" "$KEY_FILE"
  chmod 0640 "$CERT_FILE" "$KEY_FILE"
  "$ACME_BIN" --install-cert -d "$domain" --key-file "$KEY_FILE" --fullchain-file "$CERT_FILE"
  chown root:xray "$CERT_FILE" "$KEY_FILE"
  chmod 0640 "$CERT_FILE" "$KEY_FILE"
}

new_config_temp() {
  local base
  base="$(mktemp "$XRAY_DIR/config.XXXXXX")"
  mv "$base" "$base.json"
  printf '%s.json\n' "$base"
}

validate_config() {
  "$XRAY_BIN" run -test -config "$1"
}

apply_config() {
  local candidate="$1" backup=""
  validate_config "$candidate" || {
    rm -f "$candidate"
    die "Проверка конфигурации Xray не пройдена. Текущий конфиг оставлен без изменений."
  }

  if [[ -s "$CONFIG" ]]; then
    backup="$CONFIG.backup.$(date -u +%Y%m%dT%H%M%SZ)"
    cp -a "$CONFIG" "$backup"
  fi
  chown root:xray "$candidate"
  chmod 0640 "$candidate"
  mv -f "$candidate" "$CONFIG"

  if ! systemctl restart xray; then
    warn "Xray не запустился с новой конфигурацией."
    if [[ -n "$backup" && -s "$backup" ]]; then
      cp -a "$backup" "$CONFIG"
      systemctl restart xray || true
      die "Исходный конфиг восстановлен из $backup. Посмотри journalctl -u xray."
    fi
    die "Посмотри журнал: journalctl -u xray -n 80 --no-pager"
  fi
  systemctl is-active --quiet xray || die "Xray не активен. Посмотри journalctl -u xray -n 80 --no-pager"
  [[ -n "$backup" ]] && info "Резервная копия конфига: $backup" || true
}

make_link() {
  local uuid="$1" name="$2" domain
  domain="$(cat "$DOMAIN_FILE")"
  printf 'vless://%s@%s:443?encryption=none&security=tls&sni=%s&type=tcp#%s\n' "$uuid" "$domain" "$domain" "$name"
}

show_client() {
  local name="$1" uuid link
  uuid="$(jq -er --arg name "$name" '.inbounds[0].settings.clients[] | select(.email == $name) | .id' "$CONFIG")" \
    || { warn "Клиент '$name' не найден."; return 1; }
  link="$(make_link "$uuid" "$name")"
  printf '\nКлиент: %s\nUUID: %s\n' "$name" "$uuid"
  printf '\nСсылка для копирования / отправки в ЛС:\n%s\n' "$link"
  printf '\nQR-код:\n'
  qrencode -t UTF8 "$link"
}

list_clients() {
  local count
  count="$(jq '.inbounds[0].settings.clients | length' "$CONFIG")"
  [[ "$count" -gt 0 ]] || { echo "Клиентов пока нет."; return 0; }
  printf '\n%-4s %-24s %s\n' "№" "ИМЯ" "UUID"
  printf '%-4s %-24s %s\n' "---" "------------------------" "------------------------------------"
  jq -r '.inbounds[0].settings.clients | to_entries[] | "\(.key + 1)\t\(.value.email // "client")\t\(.value.id)"' "$CONFIG" |
    while IFS=$'\t' read -r n name uuid; do
      printf '%-4s %-24s %s\n' "$n" "$name" "$uuid"
    done
}

add_client() {
  local name candidate
  read -r -p "Имя клиента (латиница, цифры, . _ -): " name
  [[ "$name" =~ ^[A-Za-z0-9._-]{1,32}$ ]] || { warn "Недопустимое имя."; return 1; }
  if jq -e --arg name "$name" '.inbounds[0].settings.clients[]? | select(.email == $name)' "$CONFIG" >/dev/null; then
    warn "Клиент с таким именем уже существует."
    return 1
  fi
  candidate="$(new_config_temp)"
  jq --arg id "$("$XRAY_BIN" uuid)" --arg name "$name" \
    '.inbounds[0].settings.clients += [{"id":$id,"email":$name}]' "$CONFIG" > "$candidate"
  apply_config "$candidate"
  show_client "$name"
}

delete_client() {
  local name candidate
  list_clients
  read -r -p "Имя клиента для удаления (0 — отмена): " name
  [[ "$name" == "0" ]] && return 0
  [[ "$name" =~ ^[A-Za-z0-9._-]{1,32}$ ]] || { warn "Недопустимое имя."; return 1; }
  jq -e --arg name "$name" '.inbounds[0].settings.clients[]? | select(.email == $name)' "$CONFIG" >/dev/null \
    || { warn "Клиент '$name' не найден."; return 1; }
  candidate="$(new_config_temp)"
  jq --arg name "$name" 'del(.inbounds[0].settings.clients[] | select(.email == $name))' "$CONFIG" > "$candidate"
  apply_config "$candidate"
  info "Клиент '$name' удалён."
}

select_client_link() {
  local name
  list_clients
  read -r -p "Имя клиента для показа ссылки и QR: " name
  [[ "$name" =~ ^[A-Za-z0-9._-]{1,32}$ ]] || { warn "Недопустимое имя."; return 1; }
  show_client "$name"
}

show_status() {
  echo
  systemctl --no-pager --full status xray || true
  echo
  echo "Слушающие TCP-порты:"
  ss -lntp 2>/dev/null | awk 'NR == 1 || $4 ~ /:443$/'
  echo
  echo "Сертификат:"
  if [[ -s "$CERT_FILE" ]]; then
    openssl x509 -in "$CERT_FILE" -noout -subject -enddate 2>/dev/null || true
  else
    echo "Сертификат не найден."
  fi
}


install_menu_binary() {
  local source_file
  source_file="$(readlink -f "$0")"
  if [[ "$source_file" != "$MENU_BIN" ]]; then
    install -o root -g root -m 0750 "$source_file" "$MENU_BIN"
    info "Обновлён файл меню: $MENU_BIN"
  fi
}

install_menu_modules() {
  install -d -o root -g root -m 0755 "$CASCADE_LIB"

  if [[ -f "$SCRIPT_DIR/cascade/cascade-setup.sh" ]]; then
    install -o root -g root -m 0750 "$SCRIPT_DIR/cascade/cascade-setup.sh" "$CASCADE_SETUP"
  elif [[ ! -x "$CASCADE_SETUP" ]]; then
    warn "Модуль каскада не найден. Обнови репозиторий и запусти установщик из его каталога."
  fi

  if [[ -f "$SCRIPT_DIR/cascade/renew-geo.sh" ]]; then
    install -o root -g root -m 0750 "$SCRIPT_DIR/cascade/renew-geo.sh" "$CASCADE_GEO_UPDATE"
  elif [[ ! -x "$CASCADE_GEO_UPDATE" ]]; then
    warn "Модуль обновления geo-файлов пока не установлен."
  fi
}

run_cascade_setup() {
  if [[ ! -x "$CASCADE_SETUP" ]]; then
    warn "Модуль каскада не найден. Выполни git pull и sudo bash xray-vless-tls-menu.sh из каталога репозитория."
    return 1
  fi
  bash "$CASCADE_SETUP" || warn "Настройка каскада завершилась с ошибкой; проверь сообщения выше."
}

run_geo_update() {
  if [[ ! -x "$CASCADE_GEO_UPDATE" ]]; then
    warn "Модуль обновления geo-файлов не найден. Обнови установщик из GitHub."
    return 1
  fi
  bash "$CASCADE_GEO_UPDATE" || warn "Обновление geo-файлов завершилось с ошибкой; проверь сообщения выше."
}

menu_loop() {
  [[ -s "$CONFIG" && -s "$DOMAIN_FILE" ]] || die "Установка не завершена. Запусти установщик."
  while true; do
    printf '\n========== Xray VLESS + TLS ==========\n'
    printf 'Сервер: %s | Порт: 443/TCP\n' "$(cat "$DOMAIN_FILE")"
    cat <<'MENU'
1) Добавить клиента (UUID + VLESS-ссылка + QR)
2) Показать список клиентов
3) Удалить клиента
4) Показать ссылку и QR выбранного клиента
5) Перезапустить Xray
6) Статус Xray и TLS-сертификата
7) Проверить сайт-заглушку FrameNest
8) Настроить каскад через VLESS + REALITY
9) Обновить RU geo-файлы
0) Выход
MENU
    read -r -p "Выбери пункт: " choice
    case "$choice" in
      1) add_client || true ;;
      2) list_clients ;;
      3) delete_client || true ;;
      4) select_client_link || true ;;
      5) systemctl restart xray && info "Xray перезапущен." ;;
      6) show_status ;;
      7) show_site_status ;;
      8) run_cascade_setup || true ;;
      9) run_geo_update || true ;;
      0) exit 0 ;;
      *) warn "Неизвестный пункт меню." ;;
    esac
  done
}

install_flow() {
  local saved_domain domain_input domain email old_answer client_uuid candidate

  check_ubuntu
  install_packages
  configure_placeholder_site
  install_menu_modules

  saved_domain="$(cat "$DOMAIN_FILE" 2>/dev/null || true)"
  read -r -p "Домен для TLS [${saved_domain}]: " domain_input
  domain="${domain_input:-$saved_domain}"
  domain="$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]')"
  [[ "$domain" =~ ^[a-z0-9][a-z0-9.-]*[a-z0-9]$ && "$domain" == *.* ]] || die "Укажи корректное доменное имя, не IP-адрес."

  read -r -p "Email для Let's Encrypt: " email
  [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$ ]] || die "Укажи корректный email."
  getent ahostsv4 "$domain" >/dev/null 2>&1 || die "Домен не разрешается в IPv4. Проверь DNS A-запись."

  port_in_use 443 && die "TCP-порт 443 занят. Освободи его перед установкой."
  configure_ufw_if_active
  install_xray_if_needed
  getent group xray >/dev/null 2>&1 || die "После установки не найдена группа xray."
  install -d -o root -g xray -m 0750 "$XRAY_DIR" "$DOMAIN_DIR" "$TLS_DIR"

  if [[ -s "$CONFIG" ]] && ! jq -e '.inbounds[]? | select(.protocol == "vless" and .port == 443)' "$CONFIG" >/dev/null 2>&1; then
    warn "Найден существующий конфиг Xray, не похожий на VLESS + TLS."
    read -r -p "Заменить его? Перед заменой будет создана резервная копия. [y/N] " old_answer
    [[ "$old_answer" =~ ^[YyДд]$ ]] || die "Остановлено без изменения существующего конфига."
  fi

  install_certificate "$domain" "$email"

  if jq -e '.inbounds[]? | select(.protocol == "vless" and .port == 443)' "$CONFIG" >/dev/null 2>&1; then
    client_uuid="$(jq -r '.inbounds[] | select(.protocol == "vless" and .port == 443) | .settings.clients[0].id' "$CONFIG")"
    [[ -n "$client_uuid" && "$client_uuid" != "null" ]] || client_uuid="$("$XRAY_BIN" uuid)"
  else
    client_uuid="$("$XRAY_BIN" uuid)"
    candidate="$(new_config_temp)"
    jq -n --arg cert "$CERT_FILE" --arg key "$KEY_FILE" --arg uuid "$client_uuid" '{
      log: {loglevel: "warning"},
      inbounds: [{
        port: 443,
        protocol: "vless",
        settings: {clients: [{id: $uuid, email: "main"}], decryption: "none", fallbacks: [{dest: "127.0.0.1:8080"}]},
        streamSettings: {
          network: "tcp",
          security: "tls",
          tlsSettings: {
            minVersion: "1.2",
            alpn: ["http/1.1"],
            certificates: [{certificateFile: $cert, keyFile: $key}]
          }
        },
        sniffing: {enabled: true, destOverride: ["http", "tls"]}
      }],
      outbounds: [{protocol: "freedom", tag: "direct"}]
    }' > "$candidate"
    chown root:xray "$candidate"
    chmod 0640 "$candidate"
    apply_config "$candidate"
  fi

  ensure_xray_fallback

  "$ACME_BIN" --install-cert -d "$domain" \
    --key-file "$KEY_FILE" \
    --fullchain-file "$CERT_FILE" \
    --reloadcmd "chown root:xray '$CERT_FILE' '$KEY_FILE' && chmod 0640 '$CERT_FILE' '$KEY_FILE' && systemctl restart xray"
  chown root:xray "$CERT_FILE" "$KEY_FILE"
  chmod 0640 "$CERT_FILE" "$KEY_FILE"
  printf '%s\n' "$domain" > "$DOMAIN_FILE"
  chown root:xray "$DOMAIN_FILE"
  chmod 0640 "$DOMAIN_FILE"

  install_menu_binary
  systemctl enable xray
  systemctl restart xray
  systemctl is-active --quiet xray || die "Xray не запущен. Диагностика: journalctl -u xray -n 80 --no-pager"

  info "Установка завершена"
  show_client "main" || true
  menu_loop
}

require_root "$@"
if [[ -s "$CONFIG" && -s "$DOMAIN_FILE" ]] && jq -e '.inbounds[]? | select(.protocol == "vless" and .port == 443)' "$CONFIG" >/dev/null 2>&1; then
  configure_placeholder_site
  ensure_xray_fallback
  install_menu_modules
  install_menu_binary
  menu_loop
else
  install_flow
fi
