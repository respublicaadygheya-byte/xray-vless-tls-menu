#!/usr/bin/env bash
# Safely refresh the RU geoip/geosite files used by the cascade routing rules.

set -Eeuo pipefail

CONFIG="/usr/local/etc/xray/config.json"
XRAY_BIN="/usr/local/bin/xray"
GEO_DIR="/usr/local/share/xray"
BACKUP_DIR="/usr/local/etc/xray/backups"
GEOIP_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/geoip.dat"
GEOSITE_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/geosite.dat"

die() { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }
info() { printf '\n[+] %s\n' "$*"; }

download_geo_file() {
  local name="$1" url="$2" target="$3"
  info "Скачиваю $name"
  if ! curl --fail --location --silent --show-error --progress-bar \\
    --retry 4 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 900 \\
    --output "$target" "$url"; then
    rm -f "$target"
    die "Не удалось скачать $name. Проверь доступ к raw.githubusercontent.com и повтори пункт меню 9."
  fi
  [[ -s "$target" ]] || die "$name скачан пустым."
}

[[ "$EUID" -eq 0 ]] || die "Запусти пункт меню через sudo."
[[ -x "$XRAY_BIN" && -s "$CONFIG" ]] || die "Не найдены Xray или его конфигурация."
command -v curl >/dev/null 2>&1 || { apt-get update && apt-get install -y curl; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
install -d -o root -g xray -m 0755 "$GEO_DIR"
install -d -o root -g xray -m 0750 "$BACKUP_DIR"

info "Скачиваю новые geoip.dat и geosite.dat"
download_geo_file "geoip.dat" "$GEOIP_URL" "$work/geoip.dat"
download_geo_file "geosite.dat" "$GEOSITE_URL" "$work/geosite.dat"
[[ -s "$work/geoip.dat" && -s "$work/geosite.dat" ]] || die "Скачанные geo-файлы пустые."

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
backup_geoip="$BACKUP_DIR/geoip.dat.update.$stamp"
backup_geosite="$BACKUP_DIR/geosite.dat.update.$stamp"
[[ ! -s "$GEO_DIR/geoip.dat" ]] || cp -a "$GEO_DIR/geoip.dat" "$backup_geoip"
[[ ! -s "$GEO_DIR/geosite.dat" ]] || cp -a "$GEO_DIR/geosite.dat" "$backup_geosite"

restore_file() {
  local name="$1" backup="$2"
  if [[ -s "$backup" ]]; then
    install -o root -g xray -m 0644 "$backup" "$GEO_DIR/$name"
  else
    rm -f "$GEO_DIR/$name"
  fi
}

install -o root -g xray -m 0644 "$work/geoip.dat" "$GEO_DIR/geoip.dat.new"
install -o root -g xray -m 0644 "$work/geosite.dat" "$GEO_DIR/geosite.dat.new"
if ! mv -f "$GEO_DIR/geoip.dat.new" "$GEO_DIR/geoip.dat"; then
  rm -f "$GEO_DIR/geoip.dat.new" "$GEO_DIR/geosite.dat.new"
  die "Не удалось заменить geoip.dat; текущие файлы не изменены."
fi
if ! mv -f "$GEO_DIR/geosite.dat.new" "$GEO_DIR/geosite.dat"; then
  restore_file geoip.dat "$backup_geoip"
  restore_file geosite.dat "$backup_geosite"
  rm -f "$GEO_DIR/geosite.dat.new"
  die "Не удалось заменить geosite.dat; прежние geo-файлы восстановлены."
fi

info "Проверяю текущую конфигурацию Xray с новыми geo-файлами"
if ! "$XRAY_BIN" run -test -config "$CONFIG"; then
  restore_file geoip.dat "$backup_geoip"
  restore_file geosite.dat "$backup_geosite"
  die "Проверка не пройдена. Предыдущие geo-файлы восстановлены."
fi

info "Перезапускаю Xray"
if ! systemctl restart xray || ! systemctl is-active --quiet xray; then
  restore_file geoip.dat "$backup_geoip"
  restore_file geosite.dat "$backup_geosite"
  systemctl restart xray || true
  die "Xray не запустился. Предыдущие geo-файлы восстановлены."
fi

printf '\nGeo-файлы обновлены. Резервные копии:\n'
printf '  %s\n  %s\n' "$backup_geoip" "$backup_geosite"
