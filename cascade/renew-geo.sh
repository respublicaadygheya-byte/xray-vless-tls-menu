#!/usr/bin/env bash
# Safely refresh the RU geoip/geosite files used by the cascade routing rules.

set -Eeuo pipefail

CONFIG="/usr/local/etc/xray/config.json"
XRAY_BIN="/usr/local/bin/xray"
GEO_DIR="/usr/local/share/xray"
BACKUP_DIR="/usr/local/etc/xray/backups"
GEOIP_URL="https://github.com/runetfreedom/russia-v2ray-rules-dat/releases/latest/download/geoip.dat"
GEOSITE_URL="https://github.com/runetfreedom/russia-v2ray-rules-dat/releases/latest/download/geosite.dat"

die() { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }
info() { printf '\n[+] %s\n' "$*"; }

[[ "$EUID" -eq 0 ]] || die "Запусти пункт меню через sudo."
[[ -x "$XRAY_BIN" && -s "$CONFIG" ]] || die "Не найдены Xray или его конфигурация."
command -v wget >/dev/null 2>&1 || { apt-get update && apt-get install -y wget; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
install -d -o root -g xray -m 0755 "$GEO_DIR"
install -d -o root -g xray -m 0750 "$BACKUP_DIR"

info "Скачиваю новые geoip.dat и geosite.dat"
wget -q --show-progress -O "$work/geoip.dat" "$GEOIP_URL"
wget -q --show-progress -O "$work/geosite.dat" "$GEOSITE_URL"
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
