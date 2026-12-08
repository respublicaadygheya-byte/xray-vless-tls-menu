#!/usr/bin/env bash
# Independent cascade configurator for Xray.
# Implements the documented cascade behavior of:
# https://github.com/ServerTechnologies/cascade-for-x-ray
# Supports outbound VLESS + REALITY over TCP or XHTTP.

set -Eeuo pipefail

CONFIG="/usr/local/etc/xray/config.json"
XRAY_BIN="/usr/local/bin/xray"
GEO_DIR="/usr/local/share/xray"
BACKUP_DIR="/usr/local/etc/xray/backups"
GEOIP_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/geoip.dat"
GEOSITE_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/geosite.dat"

WORK_DIR=""
cleanup() {
  if [[ -n "${WORK_DIR:-}" ]]; then
    rm -rf -- "$WORK_DIR"
    WORK_DIR=""
  fi
}
trap cleanup EXIT

info() { printf '\n[+] %s\n' "$*"; }
warn() { printf '\n[!] %s\n' "$*" >&2; }
die() { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }

download_geo_file() {
  local name="$1" url="$2" target="$3" size
  info "Скачиваю $name (тайм-аут одной попытки — 180 секунд, одна повторная попытка)"
  if ! curl --fail --location --show-error --progress-bar \
    --connect-timeout 20 --max-time 180 \
    --retry 1 --retry-all-errors --retry-delay 3 --retry-max-time 240 \
    --output "$target" "$url"; then
    rm -f "$target"
    die "Не удалось скачать $name за отведённое время. Проверь доступ к raw.githubusercontent.com; повтори пункт 8 позже."
  fi
  [[ -s "$target" ]] || die "$name скачан пустым."
  size="$(stat -c '%s' "$target")"
  printf '[+] Получен %s: %s байт\n' "$name" "$size"
}

require_root() {
  [[ "$EUID" -eq 0 ]] || die "Запусти пункт меню через sudo."
}

ensure_dependencies() {
  local missing=()
  command -v jq >/dev/null 2>&1 || missing+=(jq)
  command -v python3 >/dev/null 2>&1 || missing+=(python3)
  command -v curl >/dev/null 2>&1 || missing+=(curl)
  if ((${#missing[@]})); then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends "${missing[@]}"
  fi
  [[ -x "$XRAY_BIN" ]] || die "Не найден Xray: $XRAY_BIN"
  [[ -s "$CONFIG" ]] || die "Не найден конфиг Xray: $CONFIG"
}

new_config_temp() {
  local base
  base="$(mktemp "$(dirname "$CONFIG")/config.cascade.XXXXXX")"
  mv "$base" "$base.json"
  printf '%s.json\n' "$base"
}

restore_geo_file() {
  local name="$1" backup="$2"
  if [[ -s "$backup" ]]; then
    install -o root -g xray -m 0644 "$backup" "$GEO_DIR/$name"
  else
    rm -f "$GEO_DIR/$name"
  fi
}

main() {
  local link tag address port remote_id network security sni fingerprint public_key short_id flow
  local path mode http_host backup_stamp backup_config backup_geoip backup_geosite candidate
  local confirm routing_count

  require_root
  ensure_dependencies
  install -d -o root -g xray -m 0755 "$GEO_DIR"
  install -d -o root -g xray -m 0750 "$BACKUP_DIR"

  printf '\nКаскад: локальный выход для RU, остальные направления через VLESS + REALITY.\n'
  printf 'Поддерживаются ссылки с type=tcp (Vision) или type=xhttp.\n'
  read -r -s -p "Вставь VLESS + REALITY ссылку исходящего сервера: " link </dev/tty
  printf '\n'
  [[ "$link" == vless://* ]] || die "Ожидается ссылка, начинающаяся с vless://."

  WORK_DIR="$(mktemp -d)"

  if ! python3 - "$link" > "$WORK_DIR/link.json" <<'PY'
import json
import re
import sys
from urllib.parse import parse_qs, unquote, urlsplit

raw = sys.argv[1].strip()
try:
    u = urlsplit(raw)
    if u.scheme != "vless":
        raise ValueError("схема ссылки должна быть vless")
    if not u.username or not u.hostname or not u.port:
        raise ValueError("в ссылке должны быть UUID, адрес и порт")

    q = parse_qs(u.query, keep_blank_values=True)
    get = lambda key, default="": q.get(key, [default])[0]
    security = get("security")
    network = get("type").lower()
    if security != "reality":
        raise ValueError("поддерживается только security=reality")
    if network not in ("tcp", "xhttp"):
        raise ValueError("поддерживаются только type=tcp и type=xhttp")

    public_key = get("pbk")
    fingerprint = get("fp")
    server_name = get("sni")
    short_id = get("sid")
    if not all((public_key, fingerprint, server_name, short_id)):
        raise ValueError("в ссылке отсутствует один из параметров pbk, fp, sni или sid")

    user_id = unquote(u.username)
    if not user_id or len(user_id.encode("utf-8")) > 128:
        raise ValueError("некорректный UUID/ID VLESS")
    if network == "tcp":
        flow = get("flow") or "xtls-rprx-vision"
        if flow != "xtls-rprx-vision":
            raise ValueError("для type=tcp ожидается flow=xtls-rprx-vision")
    else:
        flow = ""

    label = unquote(u.fragment).strip()
    safe = re.sub(r"[^A-Za-z0-9._-]+", "-", label).strip("._-")[:32]
    tag = "cascade-" + (safe or "upstream")
    result = {
        "tag": tag,
        "address": u.hostname,
        "port": u.port,
        "id": user_id,
        "network": network,
        "security": security,
        "serverName": server_name,
        "fingerprint": fingerprint,
        "publicKey": public_key,
        "shortId": short_id,
        "flow": flow,
        "path": get("path", "/") or "/",
        "mode": get("mode", "auto") or "auto",
        "host": get("host")
    }
    print(json.dumps(result, ensure_ascii=False))
except Exception as exc:
    print("Ошибка разбора VLESS-ссылки: " + str(exc), file=sys.stderr)
    sys.exit(1)
PY
  then
    die "Не удалось разобрать VLESS-ссылку."
  fi

  tag="$(jq -r '.tag' "$WORK_DIR/link.json")"
  address="$(jq -r '.address' "$WORK_DIR/link.json")"
  port="$(jq -r '.port' "$WORK_DIR/link.json")"
  remote_id="$(jq -r '.id' "$WORK_DIR/link.json")"
  network="$(jq -r '.network' "$WORK_DIR/link.json")"
  security="$(jq -r '.security' "$WORK_DIR/link.json")"
  sni="$(jq -r '.serverName' "$WORK_DIR/link.json")"
  fingerprint="$(jq -r '.fingerprint' "$WORK_DIR/link.json")"
  public_key="$(jq -r '.publicKey' "$WORK_DIR/link.json")"
  short_id="$(jq -r '.shortId' "$WORK_DIR/link.json")"
  flow="$(jq -r '.flow' "$WORK_DIR/link.json")"
  path="$(jq -r '.path' "$WORK_DIR/link.json")"
  mode="$(jq -r '.mode' "$WORK_DIR/link.json")"
  http_host="$(jq -r '.host' "$WORK_DIR/link.json")"

  printf '\n=== Параметры каскада ===\n'
  printf '  outbound tag: %s\n  upstream:     %s:%s\n  transport:    %s\n  security:     %s\n  SNI:          %s\n' \
    "$tag" "$address" "$port" "$network" "$security" "$sni"
  printf '\nUUID и публичный ключ в журнал не выводятся.\n'

  routing_count="$(jq '(.routing.rules // []) | length' "$CONFIG")"
  if ((routing_count > 0)); then
    warn "В config.json уже есть $routing_count routing rule(s)."
    read -r -p "Заменить текущие routing.rules правилами каскада? [y/N] " confirm </dev/tty
    [[ "$confirm" =~ ^[YyДд]$ ]] || die "Отменено: текущая маршрутизация не изменена."
  else
    read -r -p "Добавить правила каскада в текущую конфигурацию? [Y/n] " confirm </dev/tty
    [[ -z "$confirm" || "$confirm" =~ ^[YyДд]$ ]] || die "Отменено."
  fi

  if jq -e --arg tag "$tag" '.outbounds[]? | select(.tag == $tag)' "$CONFIG" >/dev/null; then
    read -r -p "Outbound '$tag' уже существует. Заменить его? [y/N] " confirm </dev/tty
    [[ "$confirm" =~ ^[YyДд]$ ]] || die "Отменено: outbound не изменён."
  fi

  info "Скачиваю RU geo-базы"
  download_geo_file "geoip.dat" "$GEOIP_URL" "$WORK_DIR/geoip.dat"
  download_geo_file "geosite.dat" "$GEOSITE_URL" "$WORK_DIR/geosite.dat"
  [[ -s "$WORK_DIR/geoip.dat" && -s "$WORK_DIR/geosite.dat" ]] || die "Скачанные geo-файлы пустые."

  if [[ "$network" == "tcp" ]]; then
    jq -n \
      --arg tag "$tag" --arg address "$address" --argjson port "$port" \
      --arg id "$remote_id" --arg flow "$flow" \
      --arg sni "$sni" --arg fp "$fingerprint" --arg pbk "$public_key" --arg sid "$short_id" \
      '{
        tag:$tag,
        protocol:"vless",
        settings:{address:$address,port:$port,id:$id,encryption:"none",flow:$flow},
        streamSettings:{
          network:"tcp",
          security:"reality",
          realitySettings:{serverName:$sni,fingerprint:$fp,publicKey:$pbk,shortId:$sid,spiderX:"/"},
          tcpSettings:{header:{type:"none"}}
        }
      }' > "$WORK_DIR/outbound.json"
  else
    jq -n \
      --arg tag "$tag" --arg address "$address" --argjson port "$port" \
      --arg id "$remote_id" \
      --arg sni "$sni" --arg fp "$fingerprint" --arg pbk "$public_key" --arg sid "$short_id" \
      --arg path "$path" --arg mode "$mode" --arg host "$http_host" \
      '{
        tag:$tag,
        protocol:"vless",
        settings:{address:$address,port:$port,id:$id,encryption:"none",flow:""},
        streamSettings:{
          network:"xhttp",
          security:"reality",
          realitySettings:{serverName:$sni,fingerprint:$fp,publicKey:$pbk,shortId:$sid,spiderX:"/"},
          xhttpSettings:{
            path:$path,host:$host,mode:$mode,noGRPCHeader:false,scMinPostsIntervalMs:"30",
            xmux:{maxConcurrency:"16-32",maxConnections:0,cMaxReuseTimes:0,hMaxRequestTimes:"600-900",hMaxReusableSecs:"1800-3000",hKeepAlivePeriod:0}
          }
        }
      }' > "$WORK_DIR/outbound.json"
  fi

  # Build the candidate before touching live geo files.
  candidate="$(new_config_temp)"
  jq --arg tag "$tag" --slurpfile cascade "$WORK_DIR/outbound.json" '
    .outbounds as $old
    | ([$old[]? | select(.tag == "direct")] | first // {tag:"direct",protocol:"freedom"}) as $direct
    | ([$old[]? | select(.tag == "block")] | first // {tag:"block",protocol:"blackhole"}) as $block
    | .outbounds = (
        [$old[]? | select(.tag != "direct" and .tag != "block" and .tag != $tag)]
        + [$direct,$block,$cascade[0]]
      )
    | .routing = ((.routing // {}) + {
        domainStrategy:"IPIfNonMatch",
        rules:[
          {
            type:"field",
            outboundTag:"direct",
            domain:[
              "ext:geosite.dat:ru-available-only-inside",
              "regexp:.*\\.ru$",
              "regexp:.*\\.su$",
              "regexp:.*\\.xn--p1ai$"
            ]
          },
          {type:"field",outboundTag:"direct",ip:["ext:geoip.dat:ru"]},
          {type:"field",outboundTag:"block",domain:["geosite:category-ads-all"]},
          {type:"field",outboundTag:$tag,network:"tcp,udp"}
        ]
      })
  ' "$CONFIG" > "$candidate"
  chown root:xray "$candidate"
  chmod 0640 "$candidate"

  backup_stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  backup_config="$BACKUP_DIR/config.json.cascade.$backup_stamp"
  backup_geoip="$BACKUP_DIR/geoip.dat.cascade.$backup_stamp"
  backup_geosite="$BACKUP_DIR/geosite.dat.cascade.$backup_stamp"
  cp -a "$CONFIG" "$backup_config"
  [[ ! -s "$GEO_DIR/geoip.dat" ]] || cp -a "$GEO_DIR/geoip.dat" "$backup_geoip"
  [[ ! -s "$GEO_DIR/geosite.dat" ]] || cp -a "$GEO_DIR/geosite.dat" "$backup_geosite"

  info "Обновляю только geoip.dat и geosite.dat (остальные файлы не трогаю)"
  install -o root -g xray -m 0644 "$WORK_DIR/geoip.dat" "$GEO_DIR/geoip.dat.new"
  install -o root -g xray -m 0644 "$WORK_DIR/geosite.dat" "$GEO_DIR/geosite.dat.new"
  if ! mv -f "$GEO_DIR/geoip.dat.new" "$GEO_DIR/geoip.dat"; then
    rm -f "$candidate" "$GEO_DIR/geoip.dat.new" "$GEO_DIR/geosite.dat.new"
    die "Не удалось заменить geoip.dat; конфигурация не изменена."
  fi
  if ! mv -f "$GEO_DIR/geosite.dat.new" "$GEO_DIR/geosite.dat"; then
    restore_geo_file geoip.dat "$backup_geoip"
    restore_geo_file geosite.dat "$backup_geosite"
    rm -f "$candidate" "$GEO_DIR/geosite.dat.new"
    die "Не удалось заменить geosite.dat; прежние geo-файлы восстановлены."
  fi

  info "Проверяю новый конфиг Xray"
  if ! "$XRAY_BIN" run -test -config "$candidate"; then
    rm -f "$candidate"
    restore_geo_file geoip.dat "$backup_geoip"
    restore_geo_file geosite.dat "$backup_geosite"
    die "Xray отклонил конфигурацию. Исходный config.json сохранён, geo-файлы восстановлены."
  fi

  if ! mv -f "$candidate" "$CONFIG"; then
    restore_geo_file geoip.dat "$backup_geoip"
    restore_geo_file geosite.dat "$backup_geosite"
    rm -f "$candidate"
    die "Не удалось применить config.json; прежние geo-файлы восстановлены."
  fi
  chown root:xray "$CONFIG"
  chmod 0640 "$CONFIG"

  info "Перезапускаю Xray"
  if ! systemctl restart xray || ! systemctl is-active --quiet xray; then
    warn "После изменения Xray не запустился — восстанавливаю исходные файлы."
    cp -a "$backup_config" "$CONFIG"
    restore_geo_file geoip.dat "$backup_geoip"
    restore_geo_file geosite.dat "$backup_geosite"
    systemctl restart xray || true
    die "Исходная конфигурация восстановлена из резервной копии."
  fi

  printf '\nКаскад настроен.\n'
  printf 'Outbound: %s\n' "$tag"
  printf 'RU domains/IP: direct\nAds domains: block\nOther TCP/UDP: %s\n' "$tag"
  printf 'Backup: %s\n' "$backup_config"
  printf 'Входящий VLESS + TLS, клиенты и fallback сайта не изменялись.\n'
}

main "$@"
