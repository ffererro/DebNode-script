#!/usr/bin/env bash
# stage/waf.sh — вкладка «WAF и Anti-DDoS».
#
# Отдельная категория от CDN: каждый WAF-провайдер — уникальный инстал со своим
# генератором (никаких взаимозаменяемых JSON-пресетов). Первый провайдер —
# DDoS-Guard (https://ddos-guard.net/).
#
# СХЕМА DG (режим NODE_MODE=waf):
#   Клиент → эджи DG (терминат публичный TLS) → ориджин :443 (HAProxy)
#     ├─ эджи DG → set-src из XFF (доверяем только сетям DG) → реальный IP клиента
#     ├─ бан-лист реальных IP (silent-drop)
#     ├─ 10 ws-путей  + Upgrade: websocket → Xray :8443 (set-path /ws, send-proxy-v2)
#     ├─ 10 xh-путей                        → Xray :7443 (replace-path → /xh/<суффикс>,
#     │                                       send-proxy-v2, h2) — схема рабочего DE-инстала
#     └─ всё прочее → Caddy (магазин) на unix-сокете /run/caddy/site.sock
#
# Отличия от CDN-режима: НИКАКИХ кук (роутинг по путям), SNI-раскидка не нужна
# (домен один), серт ориджина self-signed (публичный TLS терминирует DG).
#
# Бан-лист и AntiScanner — режим-НЕзависимые, управляются из главного меню
# «Установка и обслуживание» → «Защита ноды» (m.sh: menu_protect/protect_run);
# их функции живут здесь (waf_ban_menu) и в lib/firewall.sh (antiscanner_*).
#
# Зависит от: common.sh, envlib.sh, certs.sh, firewall.sh, mask.sh, gen.sh.
#
# Env-ключи WAF (в deploy.env):
#   NODE_MODE=cdn|waf     — режим ноды (XOR: оба хотят :443 у HAProxy)
#   WAF_PROVIDER          — какой WAF настроен (ddos-guard)
#   WAF_WS_PATHS          — 10 публичных WebSocket-путей через пробел
#   WAF_XH_PATHS          — 10 публичных xHTTP-путей через пробел
#   WAF_SHOP_NAME         — бренд магазинной заглушки
#   DG_EDGE_IP / DG_EDGE_PORT — защищённый IPv4:порт edge DDG (сертификат/pin)
#   DOMAIN_ACCESS=yes|no  — доступ к управлению доменом (pki-проверка или pin)
#   PANEL_EGRESS_IP       — исходящий IPv4 панели для firewall (панель за NAT/VPN)
#   SITE_MARKER           — уникальный маркер установки в витрине (e2e-проверка)
#   WAF_CONTACT_EMAIL     — контактный email витрины (необязателен)
#   CERT_FC_CDN/CERT_KEY_CDN — бэкап CDN-сертов при смене режима на WAF
# Памятки хоста панели (host-values-*.json + host-settings.txt с pin) пишутся
# при установке и в пункте «Сертификат edge DDG»; панель Remnawave скрипт не меняет.
#
# X-ray JSON для панели (Host → X-ray JSON): балансир DDG-нод + роутинг.
# Шаблон НЕ хардкодится здесь — тянется с раздачи, подставляется домен/edge-IP.
WAF_XRAY_TPL="${DIST_BASE:-https://raw.githubusercontent.com/ffererro/DebNode-script/main}/waf/host-xray-template.json"
WAF_XRAY_OUT="${APERTURE_ETC}/host_xray_json.json"

# ── Константы ────────────────────────────────────────────────────────
WAF_WS_PORT="8443"                      # Xray-inbound WebSocket за HAProxy
WAF_XH_PORT="7443"                      # Xray-inbound xHTTP (packet-up) за HAProxy
WAF_XH_PATH_INTERNAL="/xh"              # внутренний путь xh-инбаунда (после set-path)
WAF_WS_PATH_INTERNAL="/ws"              # внутренний путь ws-инбаунда
BAN_FILE="${HAPROXY_DIR}/banned_ips.lst"  # хост-файл, монтируется в контейнер haproxy
# self-signed серт ориджина для DG (публичный TLS терминирует DG)
WAF_CERT_DIR="${CERT_MOUNT_ROOT:-/opt/certs}/waf-selfsigned"
# Хост-каталог сокета Caddy (в ОБОИХ контейнерах путь контейнерный —
# /run/caddy/site.sock). Персистентный, в отличие от /run/caddy: переживает
# ребут без пересоздания маунта; caddy работает без сети (network_mode=none).
WAF_CADDY_RUN="${CADDY_DIR}/run"
WAF_SOCK_HOST="${WAF_CADDY_RUN}/site.sock"

# Сети эджей DDoS-Guard — ДЛЯ ДОВЕРИЯ XFF (set-src реального IP клиента).
# Источник: офиц. инструкция DG (ddos-guard.net, «allowlist trusted networks»).
# Меняются редко; обновляются вместе со скриптом (m.sh рефетчит stage/).
DG_EDGE_NETS=(
    77.220.207.0/24
    45.10.240.0/24
    45.10.241.0/24
    45.10.242.0/24
    186.2.160.0/24
    186.2.164.0/24
    186.2.167.0/24
    186.2.168.0/24
    185.178.209.197/32
    190.115.30.44/32
)

# ── Словари путей (магазинная тематика, согласована с заглушкой) ─────
# ws-словарь: пути, правдоподобные для WebSocket (sync/stream/feed/track).
WAF_WS_DICT=(
    /api/v2/cart/sync
    /shop/live/prices
    /support/chat/socket
    /api/v3/stock/stream
    /realtime/orders/track
    /catalog/updates/feed
    /api/v2/notify/channel
    /live/delivery/status
    /ws/inventory/sync
    /api/v3/session/stream
    /api/v2/checkout/poll
    /shop/queue/events
    /realtime/stock/ticker
    /catalog/live/inventory
    /support/online/operators
    /api/v2/delivery/watch
    /shop/stream/prices
    /api/v3/cart/events
)
# xh-словарь: пути, правдоподобные для загрузок/телеметрии (upload/collect/report).
WAF_XH_DICT=(
    /api/v2/analytics/collect
    /api/v2/events/upload
    /shop/metrics/report
    /api/v3/telemetry/push
    /catalog/sync/batch
    /api/v2/orders/submit
    /tracking/events/log
    /api/v3/client/report
    /shop/session/update
    /api/v2/media/upload
    /api/v2/metrics/push
    /shop/analytics/batch
    /api/v3/events/collect
    /tracking/telemetry/report
    /api/v2/catalog/sync
    /shop/orders/batch
    /api/v3/basket/update
    /realtime/metrics/push
    /api/v2/checkout/confirm
    /catalog/stock/report
)

# ══════════════════════════ МЕНЮ ВКЛАДКИ ═════════════════════════════

waf_menu(){
cat <<EOF

$(echo -e "${C_C}")╔═══════════════════════════════════════╗
║   WAF и Anti-DDoS                     ║
╠═══════════════════════════════════════╣
║  ── Провайдеры ──                     ║
║  1) DDoS-Guard — установка            ║
║  2) StormWall — в разработке          ║
╠═══════════════════════════════════════╣
║  ── Управление ──                     ║
║  3) Статус WAF-ноды                   ║
║  4) Сменить режим (CDN ↔ WAF)         ║
║  5) Просмотр конфигов панели          ║
║  6) Сертификат edge DDG               ║
╠═══════════════════════════════════════╣
║  Защита, бан-лист, сканеры — в разделе║
║  «Установка и обслуживание» → «Защита»║
╠═══════════════════════════════════════╣
║  0) Назад                             ║
╚═══════════════════════════════════════╝$(echo -e "${C_0}")
EOF
}

waf_run(){
    while true; do
        waf_menu
        ask "Выбор" choice ""
        case "$choice" in
            1) waf_dg_install ;;
            2) step "StormWall"
                info "Второй WAF-провайдер (StormWall) — в разработке."
                info "CDN-пресет stormwall выселен из presets/ (см. docs/STAGE_WAF.md)." ;;
            3) waf_status ;;
            4) waf_switch_mode ;;
            5) waf_configs_menu ;;
            6) _waf_edge_menu ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
        echo; read -rp "$(echo -e "${C_GR}[Enter — в меню]${C_0}")" _ || return 0
    done
}

# ── AntiScanner: блок сканеров (ГРЧЦ/Shodan/Censys/…) — lib/firewall.sh ──
antiscanner_menu(){
    while true; do
        step "AntiScanner — блок сканеров"
        cat <<EOF

  $(echo -e "${C_GR}Блок-лист сканеров (ГРЧЦ/CyberOK, Nessly/VK, Censys, Shodan,${C_0}")
  $(echo -e "${C_GR}VK, Group-IB, Netlas) в UFW + защита от аномальных TCP-флагов.${C_0}")
  $(echo -e "${C_GR}Автообновление: таймер 03:20 + systemd на старте.${C_0}")

  1) Установить / обновить
  2) Статус
  3) Удалить
  0) Назад
EOF
        ask "Выбор" choice ""
        case "$choice" in
            1) antiscanner_setup ;;
            2) antiscanner_status ;;
            3) antiscanner_remove ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
    done
}

# ════════════════ УСТАНОВКА DDOS-GUARD (первый провайдер) ════════════
# Логика синхронизирована с standalone dist/ddg.sh (внешняя ревью-версия):
# edge-сертификат pin/pki/pki-external, валидация входов и SECRET_KEY,
# preflight, бэкапы, витрина с маркером, e2e-проверка через edge.

# ── Валидация входов (как в ddg.sh; свои имена — не мешаем общим lib) ──
_waf_valid_domain(){
    [[ ${#1} -le 253 && "$1" == *.* && "$1" != *..* && "$1" != *. ]] || return 1
    local label; local -a labels
    IFS=. read -ra labels <<< "$1"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && "$label" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]] || return 1
    done
}
_waf_valid_port(){ [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$1 <= 65535)); }
# строгий IPv4: ведущие нули запрещены («08» в арифметике bash — ошибка)
_waf_is_ipv4(){
    local a b c d part
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r a b c d <<< "$1"
    for part in "$a" "$b" "$c" "$d"; do
        [[ "$part" == 0 || "$part" != 0* ]] || return 1
    done
    ((10#$a < 256 && 10#$b < 256 && 10#$c < 256 && 10#$d < 256))
}
_waf_validate_secret(){
    # SECRET_KEY ноды = base64(JSON с ключами); проверяем структуру, не печатая
    printf '%s' "$1" | python3 -c '
import base64,json,sys
try:
 d=json.loads(base64.b64decode(sys.stdin.read(),validate=True))
 assert isinstance(d,dict)
 for k in ("nodeCertPem","nodeKeyPem","caCertPem","jwtPublicKey"):
  assert isinstance(d.get(k),str) and "-----BEGIN " in d[k]
except Exception:
 sys.exit(1)
' || die "SECRET_KEY не похож на ключ из compose Remnawave (значение без SECRET_KEY= и кавычек)."
}

# ── Preflight: чужие контейнеры/занятые порты не трогаем — умираем до изменений ──
_waf_preflight(){
    local node_port="$1" name expected actual port
    for name in remnanode caddy haproxy; do
        case "$name" in remnanode) expected="$NODE_DIR";; caddy) expected="$CADDY_DIR";; haproxy) expected="$HAPROXY_DIR";; esac
        if docker inspect "$name" >/dev/null 2>&1; then
            actual=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$name")
            [[ "$actual" == "$expected" && -f "$ENV_FILE" ]] \
                || die "Контейнер $name уже существует и не принадлежит этой установке. Ничего не остановлено."
        fi
    done
    # чистый сервер или наша же установка (повторный прогон/обновление) — ок
    for port in 443 "$node_port" "$WAF_WS_PORT" "$WAF_XH_PORT"; do
        if ss -H -ltn "sport = :$port" | grep -q .; then
            case "$port" in
                443) name=haproxy;;
                *) name=remnanode;;
            esac
            [[ -f "$ENV_FILE" ]] && [[ $(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null) == true ]] \
                || die "Порт $port занят. Работающий сервис не остановлен."
        fi
    done
}

# ── Бэкап существующих конфигов перед изменениями ──
_waf_backup_configs(){
    local backup f
    backup="${APERTURE_ETC}/backups/$(date -u +%Y%m%dT%H%M%SZ)-$$"
    mkdir -p "$backup"; chmod 700 "$backup"
    for f in "$ENV_FILE" "$NODE_DIR/docker-compose.yml" "$NODE_DIR/.env" "$CADDY_DIR/Caddyfile" \
        "$CADDY_DIR/docker-compose.yml" "$HAPROXY_DIR/haproxy.cfg" "$HAPROXY_DIR/docker-compose.yml" \
        "$HAPROXY_DIR/default.pem" "$WAF_WEBROOT/index.html" "${APERTURE_ETC}/node_profile.json" \
        "${APERTURE_ETC}/edge-cert.json" "${APERTURE_ETC}/edge-cert.pem" \
        "$WAF_CERT_DIR/fullchain.pem" "$WAF_CERT_DIR/privkey.pem"; do
        [[ ! -f "$f" ]] || cp --parents -- "$f" "$backup/"
    done
    ok "Резервная копия существующих конфигов: $backup"
}

# ── Firewall WAF: SSH+443 наружу, API ноды — только egress-IP панели ──
# Топология (сверху вниз): allow panel→node_port, deny node_port, allow 443,
# allow SSH — panel-allow ОБЯЗАН стоять выше deny (first-match-wins).
# ufw prepend появился только в 0.36.2 (BUG-24: Ubuntu 22.04 — 0.36.1 даёт
# «Invalid syntax»; insert 1 на пустом списке тоже падает): проба prepend,
# при отказе та же топология аппендами — panel-allow ДО deny.
# :80 не открываем: WAF-режим его не слушает, публичный :80 терминирует эдж DG.
# При смене IP панели прежний allow на API-порт остаётся в списке навсегда —
# старая панель сохраняет доступ. Снимаем ВСЕ ipv4-allow на этот порт, кроме
# актуального IP; удаление по номерам ОТ СТАРШИХ К МЛАДШИМ (нумерация ufw
# сдвигается после каждого delete). Broad-правила (Anywhere) и deny не трогаем.
# Ограничение: при НЕактивном ufw status не перечисляет правила (они живут в
# user.rules) — старый allow всплывёт после enable; узкий кейс падения до
# enable, первый прогон не затронут.
_waf_drop_stale_panel_allows(){   # $1 = node_port, $2 = актуальный panel_ip
    local node_port="$1" keep="$2" line
    local -a nums=()
    while IFS= read -r line; do
        [[ "$line" =~ ^\[\ ?([0-9]+)\].*[[:space:]]${node_port}/tcp[[:space:]]+ALLOW.*[[:space:]]([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})([[:space:]]|$) ]] || continue
        [[ "${BASH_REMATCH[2]}" == "$keep" ]] || nums+=( "${BASH_REMATCH[1]}" )
    done < <(ufw status numbered 2>/dev/null)
    local i
    for ((i=${#nums[@]}-1; i>=0; i--)); do
        echo y | ufw delete "${nums[i]}" >/dev/null 2>&1
    done
    (( ${#nums[@]} == 0 )) || info "Сняты устаревшие allow на порт ${node_port}: ${#nums[@]} шт (актуальный IP: ${keep})."
}

_waf_firewall(){
    local panel_ip="$1" node_port="$2" ssh_port="${DG_SSH_PORT:-}"
    if [[ -z "$ssh_port" && -n "${SSH_CONNECTION:-}" ]]; then ssh_port="${SSH_CONNECTION##* }"; fi
    ssh_port="${ssh_port:-22}"
    _waf_valid_port "$ssh_port" || die "Некорректный SSH-порт."
    ensure_pkg ufw ufw "ufw (firewall)"
    step "Firewall: сохраняю SSH, открываю 443, ограничиваю API панели"
    # Lockout-гвард SSH — общий для всех, кто включает ufw (common.sh:
    # fw_ssh_ports): открываем всё, где процесс sshd реально слушает, иначе
    # выбранный порт (DG_SSH_PORT / SSH_CONNECTION / 22) — и он обязан
    # слушаться. Прежде выбранный порт не проверялся: на sshd с нестандартным
    # портом «allow 22 + enable» запирал ноду. Гвард die'ит внутри подстановки
    # — его rc проверяем здесь, до единого правила.
    local ssh_list="" sp
    ssh_list="$(fw_ssh_ports "$ssh_port")" || die "Настройка firewall остановлена: без порта SSH включать UFW нельзя."
    local -a ssh_ports=()
    while read -r sp; do [[ -n "$sp" ]] && ssh_ports+=("$sp"); done <<<"$ssh_list"
    if ufw prepend allow "${ssh_ports[0]}/tcp" comment 'SSH' >/dev/null 2>&1; then
        # остальные порты sshd — как в fallback-ветке: не открылся — die ДО
        # enable. Прежде «|| true»: при двух sshd и упавшем втором prepend нода
        # включала UFW с одним открытым портом sshd
        for sp in "${ssh_ports[@]:1}"; do
            ufw prepend allow "$sp/tcp" comment 'SSH' >/dev/null \
                || die "Не удалось открыть SSH-порт ${sp} в ufw — без него включение UFW оборвёт доступ."
        done
        ufw prepend allow 443/tcp comment 'WAF HTTPS' >/dev/null
        ufw delete allow "$node_port/tcp" >/dev/null 2>&1 || true
        _waf_drop_stale_panel_allows "$node_port" "$panel_ip"
        ufw prepend deny "$node_port/tcp" comment 'Node API deny others' >/dev/null
        ufw prepend allow from "$panel_ip" to any port "$node_port" proto tcp comment 'Node API panel' >/dev/null
    else
        for sp in "${ssh_ports[@]}"; do
            ufw allow "$sp/tcp" comment 'SSH' >/dev/null \
                || die "Не удалось открыть SSH-порт ${sp} в ufw — без него включение UFW оборвёт доступ."
        done
        ufw allow 443/tcp comment 'WAF HTTPS' >/dev/null
        ufw delete allow "$node_port/tcp" >/dev/null 2>&1 || true
        # Повторный прогон: deny уже в списке, и append-allow лёг бы НИЖЕ него
        # (first-match-wins → панель заперта, особенно при смене IP панели) —
        # снимаем deny и ставим заново ПОСЛЕ allow панели.
        ufw delete deny "$node_port/tcp" >/dev/null 2>&1 || true
        _waf_drop_stale_panel_allows "$node_port" "$panel_ip"
        ufw allow from "$panel_ip" to any port "$node_port" proto tcp comment 'Node API panel' >/dev/null
        ufw deny "$node_port/tcp" comment 'Node API deny others' >/dev/null
    fi
    ufw --force enable >/dev/null || die "Не удалось включить firewall."
    ufw reload >/dev/null
    ok "Firewall: ${ssh_ports[*]} + 443 — наружу; ${node_port} — только с ${panel_ip} (deny прочим)."
}

# ── Контейнер ноды: секрет в .env 600, не в docker-compose.yml 644 ──
_waf_node_compose(){
    local secret="$1" node_port="$2"
    mkdir -p "$NODE_DIR"; chmod 700 "$NODE_DIR"
    printf 'NODE_PORT=%s\nSECRET_KEY=%s\n' "$node_port" "$secret" > "${NODE_DIR}/.env"
    chmod 600 "${NODE_DIR}/.env"
    cat > "${NODE_DIR}/docker-compose.yml" <<'EOF'
services:
  remnanode:
    image: remnawave/node:latest
    container_name: remnanode
    hostname: remnanode
    network_mode: host
    restart: always
    cap_add: [ NET_ADMIN ]
    env_file: .env
    volumes:
      # разделяемая память — remnanode/Xray статистика
      - /dev/shm:/dev/shm:rw
    ulimits:
      nofile: { soft: 1048576, hard: 1048576 }
    logging:
      driver: json-file
      options: { max-size: 100m, max-file: 5 }
EOF
    ok "docker-compose ноды записан (секрет — в .env 600)."
}

# pull с ретраями — общий хелпер из install.sh (m.sh source'ит все стейджи
# заранее); fallback — на случай автономного source одного waf.sh (тесты).
declare -F _compose_pull >/dev/null 2>&1 || _compose_pull(){
    local d="$1" label="$2" i
    for i in 1 2 3; do
        ( cd "$d" && docker compose pull ) >/dev/null 2>&1 && return 0
        (( i < 3 )) && { warn "  pull ${label}: попытка ${i}/3 не удалась — повтор…"; sleep 3; }
    done
    return 1
}

waf_dg_install(){
    step "WAF: DDoS-Guard — установка"
    deps_check base docker jq
    command -v python3 >/dev/null 2>&1 || ensure_pkg python3 python3 "python3"

    env_init_dirs
    env_load 2>/dev/null || true
    local mode; mode="$(env_get NODE_MODE 2>/dev/null)"; mode="${mode:-cdn}"

    # ── 0. Предупреждение о взаимоисключимости режимов ──
    if [[ "$mode" == "cdn" && -n "$(env_get ACTIVE_PRESETS 2>/dev/null)" ]]; then
        warn "Нода сейчас в режиме CDN ($(env_get ACTIVE_PRESETS))."
        warn "WAF занимает :443 у HAProxy — установка переключит ноду в режим WAF."
        warn "CDN-серты и активные пресеты сохранятся (вернуть — «Сменить режим»)."
        ask_yn "Продолжить установку DDoS-Guard?" Y || { info "Отменено."; return 1; }
    fi

    # ── 1. Чек-лист на стороне ЛК DG (делается руками ДО установки) ──
    step "Чек-лист DDoS-Guard (ЛК ddos-guard.net)"
    cat <<EOF
  $(echo -e "${C_Y}Проверь в личном кабинете DG до продолжения:${C_0}")
  1. Домен подключён к защите (NS делегированы на ddos-guard.net или CNAME).
  2. Адрес ориджина (web-server) = https://<этот сервер>:443.
  3. Если серт ориджина self-signed — в настройках L7-защиты DG отключена
     проверка сертификата ориджина (иначе 502; либо подготовь свой серт —
     спросят ниже).
  4. Режим проксирования: reverse proxy (не «только DNS»).
EOF
    ask_yn "Домен подключён к DG и настройки ориджина верны?" Y \
        || { warn "Сначала заверши настройку в ЛК DG, потом возвращайся."; return 1; }

    # ── 2. Сбор уникальных данных ноды (валидация — как в ddg.sh) ──
    step "Данные ноды"
    DG_NO_SNI="$(env_get NO_SNI 2>/dev/null)"; DG_NO_SNI="${DG_NO_SNI:-no}"
    local domain
    ask "Домен, подключённый к DG (без https://)" domain "$(env_get DOMAIN 2>/dev/null)"
    domain="${domain,,}"   # нормализация регистра (SNI нечувствителен, но env/панель — чистые)
    _waf_valid_domain "$domain" || die "Неверный домен (для IDN используйте punycode)."

    local access
    # Без доменного SNI: для DDG-эджей, отдающих другой серт без имени
    # (да: SNI = IP edge, Host = домен с точкой, проверка только по pin)
    if ask_yn "Запрашивать серт edge БЕЗ доменного SNI?" N; then DG_NO_SNI=yes; else DG_NO_SNI=no; fi
    if [[ "$DG_NO_SNI" == yes ]]; then
        access=no
        info "Без SNI: pin будет получен с edge автоматически."
    elif ask_yn "Есть доступ к управлению доменом? (да: проверка публичного CA; нет: pin edge)" N; then access=yes; else access=no; fi

    local edge edge_port
    ask "Защищённый IPv4 / IP edge DDG (не IP этой VPS)" edge "$(env_get DG_EDGE_IP 2>/dev/null)"
    _waf_is_ipv4 "$edge" || die "Некорректный IPv4 edge."
    ask "HTTPS-порт edge DDG" edge_port "$(env_get DG_EDGE_PORT 2>/dev/null || echo 443)"
    _waf_valid_port "$edge_port" || die "Некорректный порт edge."

    local panel_ip panel_egress
    while true; do
        ask "IP адрес панели Remnawave" panel_ip "$(env_get PANEL_IP 2>/dev/null)"
        _waf_is_ipv4 "$panel_ip" && break
        warn "Введите корректный IPv4 (например, 192.168.1.1)."
    done
    ask "Исходящий IPv4 панели, видимый нодой (панель за NAT/VPN)" panel_egress "$(env_get PANEL_EGRESS_IP 2>/dev/null || echo "$panel_ip")"
    _waf_is_ipv4 "$panel_egress" || die "Некорректный исходящий IPv4 панели."

    local node_port
    ask "Порт API ноды из compose панели" node_port "$(env_get NODE_PORT 2>/dev/null || echo 2222)"
    _waf_valid_port "$node_port" || die "Некорректный порт ноды."
    # SSH-порт: env-override → текущая сессия → 22 (guard как в ddg.sh)
    local cur_ssh="${SSH_CONNECTION:-}"; cur_ssh="${DG_SSH_PORT:-${cur_ssh##* }}"; cur_ssh="${cur_ssh:-22}"
    [[ "$node_port" != 443 && "$node_port" != "$WAF_WS_PORT" && "$node_port" != "$WAF_XH_PORT" && "$node_port" != "$cur_ssh" ]] \
        || die "API-порт конфликтует с другим сервисом ноды (443/${WAF_WS_PORT}/${WAF_XH_PORT}/SSH ${cur_ssh})."

    local secret
    echo -e "${C_Y}Secret Key ноды из карточки редактирования ноды (вставь и 2 раза Enter):${C_0}"
    secret=""; local line
    while IFS= read -r line; do
        if [[ -z "$line" ]]; then [[ -n "$secret" ]] && break; else secret="${secret}${line}"; fi
    done
    [[ -n "$secret" ]] || die "Установка прервана."
    _waf_validate_secret "$secret"

    # ── тема витрины: каталог заглушек dist/decoys (единый источник для
    #    WAF/selfsteal; см. lib/decoys.sh). Словари туннельных путей берутся
    #    из мета выбранной темы — тематика витрины и пути не расходятся. ──
    step "Тема витрины (каталог заглушек)"
    local decoy_name
    decoy_choose "Тема витрины" decoy_name "$(env_get WAF_DECOY 2>/dev/null || echo shop)"
    decoy_fetch "$decoy_name" "${WAF_WEBROOT}" \
        || die "Не удалось получить тему витрины «${decoy_name}» с ${DIST_BASE}/decoys/."
    WAF_WS_DICT=( "${DECOY_WS_DICT[@]}" )
    WAF_XH_DICT=( "${DECOY_XH_DICT[@]}" )
    ok "Словари путей темы: ws=${#WAF_WS_DICT[@]}, xh=${#WAF_XH_DICT[@]}."

    local shop_name contact
    ask "Название витрины (бренд)" shop_name "$(env_get WAF_SHOP_NAME 2>/dev/null || echo "${DECOY_BRAND}")"
    [[ ${#shop_name} -le 60 ]] || die "Название: одна строка до 60 символов."
    ask "Контактный email витрины (Enter — без контакта)" contact "$(env_get WAF_CONTACT_EMAIL 2>/dev/null)"
    [[ -z "$contact" || "$contact" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] \
        || die "Некорректный email."

    # свой сертификат ориджина (если политика DG не принимает self-signed)
    if [[ -z "${DG_ORIGIN_CERT:-}" ]] && ask_yn "Есть сертификат/ключ ориджина, принимаемые DDG?" N; then
        ask "Абсолютный путь к PEM-сертификату/цепочке" DG_ORIGIN_CERT ""
        ask "Абсолютный путь к PEM-ключу без пароля" DG_ORIGIN_KEY ""
    fi

    # ── 3. Preflight + бэкап + сертификат edge (pin/pki/pki-external) ──
    _waf_preflight "$node_port"
    _waf_backup_configs
    _waf_prepare_edge_certificate "$domain" "$edge" "$edge_port" "$access"

    # ── 4. Пути: генерим при первом заходе (идемпотентно) ──
    step "Пути туннелей (магазинная тематика)"
    local ws_paths xh_paths p
    ws_paths="$(env_get WAF_WS_PATHS 2>/dev/null)"
    xh_paths="$(env_get WAF_XH_PATHS 2>/dev/null)"
    if [[ -n "$ws_paths" && -n "$xh_paths" ]] && ! ask_yn "Пути уже сгенерированы — перегенерировать?" N; then
        info "Оставляю существующие пути."
    else
        ws_paths="$(_waf_paths_gen WAF_WS_DICT)"
        xh_paths="$(_waf_paths_gen WAF_XH_DICT)"
    fi
    for p in $ws_paths $xh_paths; do
        [[ "$p" =~ ^/[a-zA-Z0-9/_-]+$ ]] || die "Небезопасный сохранённый путь транспорта."
    done
    ok "  ws: $(echo "$ws_paths" | wc -w) путей (первый: $(echo "$ws_paths" | awk '{print $1}'))"
    ok "  xh: $(echo "$xh_paths" | wc -w) путей (первый: $(echo "$xh_paths" | awk '{print $1}'))"

    # ── 5. Сохраняем env ──
    # Если уходили из CDN — бэкапим CDN-серты для «Сменить режим» обратно.
    if [[ "$mode" == "cdn" ]]; then
        local cfc ckey
        cfc="$(env_get CERT_FC 2>/dev/null)"; ckey="$(env_get CERT_KEY 2>/dev/null)"
        [[ -n "$cfc" ]] && env_set CERT_FC_CDN "$cfc"
        [[ -n "$ckey" ]] && env_set CERT_KEY_CDN "$ckey"
    fi
    env_set DOMAIN            "$domain"
    env_set DOMAIN_ACCESS     "$access"
    env_set NO_SNI            "$DG_NO_SNI"
    env_set DG_EDGE_IP        "$edge"
    env_set DG_EDGE_PORT      "$edge_port"
    env_set PANEL_IP          "$panel_ip"
    env_set PANEL_EGRESS_IP   "$panel_egress"
    env_set NODE_PORT         "$node_port"
    env_set NODE_MODE         "waf"
    env_set WAF_PROVIDER      "ddos-guard"
    env_set WAF_DECOY         "$decoy_name"
    env_set WAF_API_PATHS     "${DECOY_API_PATHS[*]}"
    env_set WAF_SHOP_NAME     "$shop_name"
    env_set WAF_CONTACT_EMAIL "$contact"
    env_set WAF_WS_PATHS      "$ws_paths"
    env_set WAF_XH_PATHS      "$xh_paths"
    SITE_MARKER="$(env_get SITE_MARKER 2>/dev/null)"
    [[ -n "$SITE_MARKER" ]] || { SITE_MARKER="ddg-site-$(openssl rand -hex 12)"; env_set SITE_MARKER "$SITE_MARKER"; }
    ok "deploy.env сохранён (NODE_MODE=waf)."

    # ── 6. Сертификат ориджина (self-signed или свой DG_ORIGIN_*) ──
    _waf_selfsigned_cert "$domain"

    # ── 7. Firewall: API ноды только с egress-IP панели ──
    _waf_firewall "$panel_egress" "$node_port"

    # ── 8. Контейнер ноды (remnanode; секрет в .env) ──
    _waf_node_compose "$secret" "$node_port"
    unset secret

    # ── 9. Заглушка-магазин + генерация конфигов (gen_all ветвится по NODE_MODE) ──
    waf_mask_run
    gen_all

    # ── 10. Контейнеры Caddy (без сети, сокет) + HAProxy (3.4, бан-лист) ──
    _waf_caddy_compose
    _waf_haproxy_compose

    # ── 11. X-ray JSON для Host (шаблон с раздачи — качаем ДО подъёма:
    #     обрыв сети не должен валить установку после старта контейнеров) ──
    waf_dg_xray_json "$domain"

    # ── 12. Валидация конфигов перед подъёмом ──
    step "Проверка конфигураций перед запуском"
    ( cd "$HAPROXY_DIR" && docker compose config -q ) || die "compose HAProxy не собрался."
    docker compose --project-directory "$HAPROXY_DIR" run --rm --no-deps haproxy \
        haproxy -c -f /usr/local/etc/haproxy/haproxy.cfg >/dev/null 2>&1 \
        || die "haproxy -c не принял конфиг."
    docker compose --project-directory "$CADDY_DIR" run --rm --no-deps caddy \
        caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1 \
        || die "Caddyfile не прошёл валидацию."

    # ── 13. Подъём: pull с ретраями (обрыв к registry РФ — как в CDN-инсталле),
    #       затем caddy → haproxy (сокет до старта) → нода ──
    step "Запуск контейнеров"
    _compose_pull "$NODE_DIR"    "нода (remnanode)" \
        || die "Не удалось скачать образы ноды — проверь сеть и перезапусти установку (идемпотентна)."
    _compose_pull "$CADDY_DIR"   "Caddy" \
        || die "Не удалось скачать образ Caddy — проверь сеть и перезапусти установку."
    _compose_pull "$HAPROXY_DIR" "HAProxy" \
        || die "Не удалось скачать образ HAProxy — проверь сеть и перезапусти установку."
    ( cd "$CADDY_DIR"   && docker compose up -d ) || die "Не удалось поднять Caddy."
    ( cd "$HAPROXY_DIR" && docker compose up -d ) || die "Не удалось поднять HAProxy."
    ( cd "$NODE_DIR"    && docker compose up -d ) || die "Не удалось поднять ноду."
    sleep 3
    local c
    for c in remnanode caddy haproxy; do
        [[ $(docker inspect -f '{{.State.Running}} {{.State.Restarting}}' "$c" 2>/dev/null) == 'true false' ]] \
            || die "Контейнер $c не работает стабильно. Проверьте docker logs $c."
    done

    # ── 14. Памятки хоста (pin/пути) ──
    _waf_host_exports "$domain" "$edge" "$edge_port" "$ws_paths" "$xh_paths"

    echo
    ok "Готово! Дальше (памятка целиком: ${APERTURE_ETC}/host-settings.txt):"
    echo -e "  1. Вставь ${C_C}node_profile.json${C_0} в панель (Управление → Профили)."
    echo -e "  2. Создай хосты WS/XH по памятке ${C_C}host-settings.txt${C_0} (пункт 5 → 4)."
    echo -e "  3. Клиентам: домен ${C_C}${domain}${C_0}, пути — любой из списка (пункт 5 → 5)."

    # ── 15. E2E-проверка пути клиент → DDG → эта VPS → витрина ──
    step "Проверка сайта через заданный edge"
    if [[ "$TLS_MODE" == "pki-external" ]]; then
        _waf_external_check_notice "$domain" "$edge" "$edge_port" | tee -a "${APERTURE_ETC}/host-settings.txt"
        return 0
    fi
    if ! _waf_probe_site "$domain" "$edge" "$edge_port"; then
        warn "Контейнеры запущены, но путь через DDG НЕ подтверждён. Проверяйте origin, 443 и политику серта DG."
        return 2
    fi
    ok "Сайт через DDG отвечает. Для VLESS — профиль и хост в Remnawave (памятка)."
}

# ════════════════ СЕРТИФИКАТ EDGE DDG (pin / pki) ═════════════════════
# Сертификат клиента терминирует эдж DDG — именно его SHA256 годится в
# поле Pinned Peer Cert Sha256 (pcs) хоста панели. Забираем TLS-рукопожатием
# с УКАЗАННОГО edge (публичный DNS не спрашиваем), режимы:
#   pki   — домен наш (DOMAIN_ACCESS=yes) и серт прошёл публичный CA+SNI;
#   pin   — домен не наш / CA не прошёл: pin SHA256 вместо проверки CA;
#   pki-external — VPS не достучалась до edge, но домен наш: обычный TLS
#           у клиентов + обязательная проверка с другого компьютера.
# Логика 1-в-1 с standalone ddg.sh (edge_certificate/prepare_edge_certificate).

_waf_edge_certificate(){
    local domain="$1" edge="$2" port="$3" access="$4"
    local tls_name="$domain"; [[ "${DG_NO_SNI:-no}" != yes ]] || tls_name="$edge"
    step "Сертификат edge $edge:$port, TLS serverName $tls_name (без доменного SNI: ${DG_NO_SNI:-no})"
    if python3 - "$domain" "$edge" "$port" "$access" "$APERTURE_ETC" "${DG_NO_SNI:-no}" <<'PY'
import ssl,socket,hashlib,json,pathlib,sys,datetime,os,ipaddress,subprocess
domain,ip,port,access,directory,no_sni=sys.argv[1:]; port=int(port)
tls_name=ip if no_sni=='yes' else domain
out=pathlib.Path(directory)
# Only the explicitly supplied public edge address may supply the client pin.
try:
 address=ipaddress.IPv4Address(ip)
 if not address.is_global:
  raise ValueError('нужен публичный IPv4 DDG, а не локальный адрес')
 interfaces=json.loads(subprocess.run(['ip','-j','-4','addr','show'],check=True,
                                     capture_output=True,text=True).stdout)
 local_ips={a['local'] for interface in interfaces for a in interface.get('addr_info',[])
            if a.get('family')=='inet'}
 if str(address) in local_ips:
  raise ValueError('указан IP этой VPS; нужен защищённый IP DDG из панели DDG')
except Exception as e:
 sys.exit('Проверка адреса edge не пройдена: '+str(e))
def receive(ctx):
 with socket.create_connection((ip,port),timeout=12) as s:
  with ctx.wrap_socket(s,server_hostname=tls_name) as t:
   return t.getpeercert(binary_form=True)
ctx=ssl.create_default_context();ctx.minimum_version=ssl.TLSVersion.TLSv1_2
if no_sni=='yes':
 ctx.check_hostname=False;ctx.verify_mode=ssl.CERT_NONE
verified=False; reason=''
try:
 der=receive(ctx);verified=no_sni!='yes'
except ssl.SSLCertVerificationError as e:
 reason=e.verify_message
 ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT);ctx.check_hostname=False;ctx.verify_mode=ssl.CERT_NONE
 ctx.minimum_version=ssl.TLSVersion.TLSv1_2
 try: der=receive(ctx)
 except Exception as e: sys.exit('Не удалось получить сертификат edge: '+str(e))
except ssl.SSLError as e: sys.exit('Ошибка TLS edge: '+str(e))
except OSError as e:
 print('Соединение VPS → edge недоступно: '+str(e),file=sys.stderr)
 sys.exit(20)
except Exception as e: sys.exit('TLS edge недоступен: '+str(e))
fp=hashlib.sha256(der).hexdigest()
mode='pki' if no_sni!='yes' and access=='yes' and verified else 'pin'
meta={'source':'edge-tls-peer','domain':domain,'edgeIp':ip,'port':port,'sha256':fp,'mode':mode,
      'noSni':no_sni=='yes','tlsServerName':tls_name,
      'verifiedBySystemCAAndName':verified,'verificationError':reason,
      'checkedAt':datetime.datetime.now(datetime.timezone.utc).isoformat()}
for name,data in [('edge-cert.pem',ssl.DER_cert_to_PEM_cert(der)),('edge-cert.json',json.dumps(meta,ensure_ascii=False,indent=2)+'\n')]:
 tmp=out/(name+'.new');tmp.write_text(data,encoding='utf-8');os.chmod(tmp,0o600);tmp.replace(out/name)
print('Источник сертификата клиента: TLS '+ip+':'+str(port)+', '+('без SNI' if no_sni=='yes' else 'SNI '+domain))
print('Pinned Peer Cert SHA256 / pcs (сертификат DDG): '+fp)
print('Хеш сертификата самой VPS для этого поля не подходит.')
print('Режим клиента: '+('обычная проверка CA и имени домена' if mode=='pki' else 'pin сертификата (pcs)'))
if reason: print('Обычная проверка edge не пройдена: '+reason)
PY
    then
        :
    else
        return "$?"
    fi
    EDGE_SHA256=$(jq -r .sha256 "${APERTURE_ETC}/edge-cert.json")
    TLS_MODE=$(jq -r .mode "${APERTURE_ETC}/edge-cert.json")
    [[ "$EDGE_SHA256" =~ ^[a-f0-9]{64}$ ]] || die "Некорректный SHA256."
    openssl x509 -in "${APERTURE_ETC}/edge-cert.pem" -noout -subject -issuer -dates
    if [[ "$TLS_MODE" == pin ]]; then
        warn "Pin принимается как доверенный сертификат: проверка CA/имени заменяется сравнением SHA256."
        warn "Если DDG заменит сертификат, потребуется обновить pin в хосте и подписку клиентов."
    fi
}

# Недоступность edge С НАШЕЙ стороны не доказывает поломку входящего тракта:
# pki-external оставляет клиентам обычную проверку CA/имени, pin не invent-ит.
_waf_prepare_edge_certificate(){
    local domain="$1" edge="$2" port="$3" access="$4" rc
    if _waf_edge_certificate "$domain" "$edge" "$port" "$access"; then return 0;else rc=$?;fi
    # Без SNI годится ТОЛЬКО серт, полученный без SNI — подмены запрещены
    if [[ "${DG_NO_SNI:-no}" == yes ]]; then
        info "Нужен сертификат edge, полученный без SNI. Проверьте доступ VPS к edge и повторите."
        die "Сертификат DDG без SNI не получен; установка остановлена."
    fi
    if [[ "$rc" != 20 || "$access" != yes ]]; then
        die "Проверка edge не пройдена. Внешний режим разрешён только при сетевой ошибке и доступе к домену; хеш VPS не используется."
    fi
    warn "Эта VPS не может обратиться к edge. Направление клиент → DDG → VPS проверяется отдельно."
    warn "Продолжение возможно, только если DDG обслуживает домен с действующим публичным сертификатом. Проверка TLS у клиентов остаётся включённой."
    if [[ "${DG_ALLOW_EXTERNAL_CHECK:-0}" != 1 ]]; then
        ask_yn "Продолжить установку с обычным TLS и проверить DDG с другого компьютера?" N \
            || die "Установка остановлена по выбору пользователя."
    fi
    python3 - "$APERTURE_ETC" "$domain" "$edge" "$port" <<'PY'
import pathlib,json,datetime,os,sys
root=pathlib.Path(sys.argv[1]);domain,edge,port=sys.argv[2:]
meta={'source':'external-verification-required','domain':domain,'edgeIp':edge,'port':int(port),
      'sha256':'','mode':'pki-external','verifiedBySystemCAAndName':False,
      'verificationError':'VPS cannot reach edge; external verification required',
      'pendingExternalCheck':True,'checkedAt':None,
      'plannedAt':datetime.datetime.now(datetime.timezone.utc).isoformat()}
tmp=root/'edge-cert.json.new';tmp.write_text(json.dumps(meta,ensure_ascii=False,indent=2)+'\n',encoding='utf-8')
os.chmod(tmp,0o600);tmp.replace(root/'edge-cert.json')
(root/'edge-cert.pem').unlink(missing_ok=True)
PY
    EDGE_SHA256="";TLS_MODE=pki-external
    warn "Сертификат с этой VPS НЕ проверен. В хосте: TLS, правильный SNI, пустой pcs; allowInsecure должен оставаться выключенным."
}

_waf_external_check_notice(){
    local domain="$1" edge="$2" port="$3"
    warn "Сервисы установлены и запущены. Работоспособность через DDG ещё НЕ подтверждена."
    info "Проверка с другого компьютера (на Windows используйте curl.exe):"
    printf 'curl --fail --show-error --silent --noproxy "*" --connect-timeout 10 --max-time 20 --resolve "%s:%s:%s" "https://%s:%s/?check=%s"\n' \
        "$domain" "$port" "$edge" "$domain" "$port" "$SITE_MARKER"
    printf 'Ожидается HTTP 200 и метка в HTML: %s\n' "$SITE_MARKER"
    info "Не добавляйте -k/--insecure. После назначения профиля и пользователя отдельно проверьте VLESS."
}

# E2E: клиентский TLS к edge → GET /?check=<маркер> → ждем 200 + маркер в HTML.
_waf_probe_site(){
    python3 - "$1" "$2" "$3" "$EDGE_SHA256" "$SITE_MARKER" "$TLS_MODE" "${DG_NO_SNI:-no}" <<'PY'
import ssl,socket,hashlib,http.client,sys
domain,ip,port,pin,marker,mode,no_sni=sys.argv[1:]
tls_name=ip if no_sni=='yes' else domain
http_host=domain+'.' if no_sni=='yes' else domain
try:
 if no_sni=='yes' and (mode!='pin' or len(pin)!=64):
  raise RuntimeError('Без SNI требуется pin сертификата edge')
 if mode=='pin':
  ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT);ctx.check_hostname=False;ctx.verify_mode=ssl.CERT_NONE
 else:
  ctx=ssl.create_default_context()
 ctx.minimum_version=ssl.TLSVersion.TLSv1_2;ctx.set_alpn_protocols(['http/1.1'])
 with socket.create_connection((ip,int(port)),timeout=15) as raw:
  with ctx.wrap_socket(raw,server_hostname=tls_name) as s:
   if mode=='pin' and hashlib.sha256(s.getpeercert(binary_form=True)).hexdigest()!=pin:
    raise RuntimeError('Сертификат edge изменился во время установки')
   s.sendall(('GET /?check='+marker+' HTTP/1.1\r\nHost: '+http_host+'\r\nConnection: close\r\nCache-Control: no-cache\r\n\r\n').encode())
   r=http.client.HTTPResponse(s);r.begin();data=r.read(300000)
   print('DDG → сайт: HTTP',r.status)
   if r.status!=200 or marker.encode() not in data:
    raise RuntimeError('Нет маркера этой установки: возможны другой origin, кэш, проверка сертификата origin или challenge DDG')
 print('Путь клиент → DDG → эта VPS → сайт подтверждён.')
except Exception as e:
 print('Проверка сайта через DDG не пройдена: '+str(e));sys.exit(1)
PY
}

# Памятки хоста панели: host-values-{ws,xh}.json + host-settings.txt (с pin).
# Валидируем СОХРАНЁННЫЙ сертификат и endpoint — стейл-пин из шелла не доверяем.
_waf_host_exports(){
    local domain="$1" edge="$2" port="$3" ws_paths="$4" xh_paths="$5"
    local cert_values
    cert_values=$(python3 - "$APERTURE_ETC" "$domain" "$edge" "$port" "${DG_NO_SNI:-no}" <<'PY'
import hashlib,json,pathlib,ssl,sys
root=pathlib.Path(sys.argv[1]);domain,edge,port,no_sni=sys.argv[2:]
try:
 meta=json.loads((root/'edge-cert.json').read_text(encoding='utf-8'))
 if (meta.get('domain'),meta.get('edgeIp'),meta.get('port'))!=(domain,edge,int(port)):
  raise ValueError('домен или адрес edge не совпадает с сохранённым сертификатом')
 if meta.get('noSni',False)!=(no_sni=='yes'):
  raise ValueError('сертификат получен в другом режиме SNI')
 if no_sni=='yes' and (meta.get('mode')!='pin' or meta.get('tlsServerName')!=edge):
  raise ValueError('режим без SNI требует pin сертификата соединения без SNI')
 if meta.get('mode')=='pki-external':
  if (meta.get('source')!='external-verification-required' or meta.get('sha256')!=''
      or meta.get('pendingExternalCheck') is not True or meta.get('verifiedBySystemCAAndName') is not False):
   raise ValueError('повреждены параметры внешней проверки')
  print('-',meta['mode'])
 else:
  der=ssl.PEM_cert_to_DER_cert((root/'edge-cert.pem').read_text(encoding='utf-8'))
  digest=hashlib.sha256(der).hexdigest()
  if digest!=meta.get('sha256') or meta.get('mode') not in ('pin','pki') or meta.get('source')!='edge-tls-peer':
   raise ValueError('сертификат, SHA256 или режим TLS повреждены')
  print(digest,meta['mode'])
except Exception as e:
 sys.exit('Нельзя выдать настройки хоста: '+str(e)+'. Выполните обновление в «Сертификат edge DDG».')
PY
    ) || die "Настройки хоста не обновлены: проверка сертификата edge не пройдена."
    read -r EDGE_SHA256 TLS_MODE <<< "$cert_values"
    [[ "$EDGE_SHA256" != - ]] || EDGE_SHA256=""
    local pin=""; [[ "$TLS_MODE" != pin ]] || pin="$EDGE_SHA256"
    local node_port; node_port="$(env_get NODE_PORT 2>/dev/null)"; node_port="${node_port:-2222}"
    local ws_first="${ws_paths%% *}" xh_first="${xh_paths%% *}"
    # Без SNI: SNI = IP edge (отключает доменный SNI в Xray), Host = домен с
    # точкой (маршрутизация по Host живёт, а SNI-эдж hostname не видит)
    local tls_name="$domain" http_host="$domain" sni_note="Домен передаётся в SNI."
    if [[ "${DG_NO_SNI:-no}" == yes ]]; then
        tls_name="$edge";http_host="${domain}."
        sni_note="IP в поле SNI/serverName отключает доменное SNI в Xray. Точка в конце Host обязательна. Нужен клиент с поддержкой pcs."
    fi
    jq -n --arg address "$edge" --argjson port "$port" --arg sni "$tls_name" --arg host "$http_host" --arg path "$ws_first" --arg pin "$pin" \
        '{inboundTag:"WS",address:$address,port:$port,sni:$sni,host:$host,path:$path,securityLayer:"TLS",alpn:"http/1.1",fingerprint:"firefox",pinnedPeerCertSha256:$pin,verifyPeerCertByName:"",allowInsecure:false}' > "${APERTURE_ETC}/host-values-ws.json"
    jq --arg path "$xh_first" '.inboundTag="XH" | .path=$path | .alpn="h2" | .xhttpExtra={mode:"packet-up"}' \
        "${APERTURE_ETC}/host-values-ws.json" > "${APERTURE_ETC}/host-values-xh.json"
    # Блоки для памятки: считаем ДО heredoc — условные ${var:+} внутри него
    # печатают пустые строки/само значение, а не подсказку
    local pin_row pin_block sha_hint sni_line=""
    if [[ -n "$pin" ]]; then
        pin_row="$pin  (проверка по SHA256 — см. блок PIN ниже)"
        pin_block="  Значение: ${pin}
  Источник: сертификат DDG на ${edge}:${port}, TLS serverName ${tls_name}
           (без доменного SNI: ${DG_NO_SNI:-no}).
  НЕ подставляйте сюда SHA256 сертификата VPS
  или ${WAF_CERT_DIR}/fullchain.pem.
  Клиент обязан поддерживать pinnedPeerCertSha256 / pcs
  (другие ядра — проверьте поддержку или исключите формат)."
    else
        pin_row="оставить ПУСТЫМ — CA и имя проверяет клиент"
        pin_block="  Поле оставить ПУСТЫМ — CA и имя проверяет сам клиент."
    fi
    [[ -z "$EDGE_SHA256" ]] || sha_hint="  Текущий SHA256: ${EDGE_SHA256}"
    [[ "$TLS_MODE" != pki-external ]] || sha_hint="${sha_hint:+$sha_hint
}  Проверка с VPS НЕ выполнена (pki-external) — проверьте с другого компьютера."
    [[ "$DG_NO_SNI" != yes ]] || sni_line="    ↑ ${sni_note}"
    cat > "${APERTURE_ETC}/host-settings.txt" <<EOF
════════════ ЧТО СДЕЛАТЬ В ПАНЕЛИ REMNAWAVE ════════════

  1. Управление → Профили: импортировать node_profile.json
     (${APERTURE_ETC}/node_profile.json) и назначить профиль этой ноде.
  2. В сквад пользователя включить инбаунды WS и XH.
  3. Создать ДВА хоста (WebSocket и XHTTP) — поля ниже.
  Без этого VLESS не заработает.

  API ноды: IP этой VPS, порт ${node_port}.
  Доступ к API — только с исходящего IP панели (PANEL_EGRESS_IP).

════════════ ХОСТ №1 — WEBSOCKET · поля карточки ════════════

  ОСНОВНЫЕ
    Видимость:        включена
    Примечание:       любое (например WS_DDG)
    Профиль/inbound:  WS
    Адрес:            ${edge}
    Порт:             ${port}
    Ноды:             эта нода

  РАСШИРЕННЫЕ
    SNI:                      ${tls_name}
    Переопределить SNI:       ВЫКЛ
    Оставить SNI пустым:      ВЫКЛ
    Хост:                     ${http_host}
${sni_line}
    Security Layer:           TLS
    Отпечаток:                firefox
    Путь:                     ${ws_first}
    ALPN:                     http/1.1  ← обязательно h1 (в h2 нет Upgrade)
    Pinned Peer Cert SHA256:  ${pin_row}

    Шаблон Xray JSON:         стандартный (или свой — меню 5 → 3)
    Vless Route ID:           пусто
    Mux / SockOpt / Final:    не менять
    Verify Peer Cert By Name: пустой

════════════ ХОСТ №2 — XHTTP (packet-up) · отличия ════════════

    Профиль/inbound:  XH
    Путь:             ${xh_first}
    ALPN:             h2  ← аплинк packet-up = GET с телом, только h2
    XHTTP Extra:      {"mode":"packet-up"}

    Остальные поля — как у хоста №1.

──────────── PIN (Pinned Peer Cert SHA256) ────────────

${pin_block}

  Режим TLS: ${TLS_MODE}
${sha_hint}
  Никогда не включайте allowInsecure / skip-cert-verify.

──────────── ПУТИ ТУННЕЛЕЙ (в карточку — любой один) ────────────

  WebSocket:  ${ws_paths}
  XHTTP:      ${xh_paths}

  В профиле ноды пути внутренние /ws и /xh — HAProxy переписывает сам.

──────────── DDG (ЛК, руками до/после установки) ────────────

  Тип соединения «Веб-сервер»: HTTPS, целевой сервер — IP этой VPS:443.
  - Self-signed серт ориджина ок только при выключенной в DDG проверке
    серта ориджина; иначе подавайте свой (вопрос при установке).
  - Без SNI (Host с точкой): отдельно проверьте маршрутизацию домена.

──────────── ДИАГНОСТИКА ════════════

  Проверка сертификата edge:   WAF → «Сертификат edge DDG» → Проверить
  Обновить pin и памятки:      там же → Обновить pin
  Диагностика:                 ${APERTURE_ETC}/edge-cert.json
  (edge-cert.pem появляется после получения сертификата)
  Скрипт не меняет DNS, DDG и поля хоста в панели — только памятки.
  host-values-*.json — те же поля по-одному; node_profile.json — импорт.
EOF
    ok "Памятки хоста записаны: ${APERTURE_ETC}/host-values-{{ws,xh}}.json, host-settings.txt"
}

# Пункт меню «Сертификат edge DDG»: проверка (read-only) / обновление памяток.
_waf_check_edge(){
    local refresh="$1" domain edge port access old scratch
    env_load 2>/dev/null || die "Нет конфига — сначала установка DDoS-Guard."
    domain="$(env_get DOMAIN 2>/dev/null)"; edge="$(env_get DG_EDGE_IP 2>/dev/null)"
    port="$(env_get DG_EDGE_PORT 2>/dev/null)"; access="$(env_get DOMAIN_ACCESS 2>/dev/null)"
    DG_NO_SNI="$(env_get NO_SNI 2>/dev/null)"; DG_NO_SNI="${DG_NO_SNI:-no}"
    [[ -n "$domain" && -n "$edge" && -n "$port" ]] \
        || die "В этой установке нет домена/edge IP/порта (установка до обновления) — переустанови DDoS-Guard (пункт 1)."
    old=$(jq -r .sha256 "${APERTURE_ETC}/edge-cert.json" 2>/dev/null || true)
    if [[ "$refresh" == no ]]; then
        scratch=$(mktemp -d)
        local rc=0
        ( APERTURE_ETC="$scratch"; _waf_edge_certificate "$domain" "$edge" "$port" "$access" ) || rc=$?
        if ((rc != 0)); then
            rm -f -- "$scratch/edge-cert.json" "$scratch/edge-cert.pem"; rmdir "$scratch"
            warn "Edge по-прежнему недоступен или TLS не прошёл проверку. Сохранённые настройки не изменены."
            return "$rc"
        fi
        local current; current=$(jq -r .sha256 "$scratch/edge-cert.json")
        rm -f -- "$scratch/edge-cert.json" "$scratch/edge-cert.pem"; rmdir "$scratch"
        [[ "$old" == "$current" ]] && ok "Сертификат не изменился." || warn "SHA256 изменился. Локальные настройки и панель не изменены — обнови pin (пункт «Обновить»)."
    else
        _waf_backup_configs
        _waf_edge_certificate "$domain" "$edge" "$port" "$access" || { warn "Настройки хоста не обновлены."; return 1; }
        _waf_host_exports "$domain" "$edge" "$port" "$(env_get WAF_WS_PATHS 2>/dev/null)" "$(env_get WAF_XH_PATHS 2>/dev/null)"
        cat "${APERTURE_ETC}/host-settings.txt"
    fi
}

_waf_edge_menu(){
    while true; do
        step "Сертификат edge DDoS-Guard"
        cat <<EOF

  $(echo -e "${C_GR}Сертификат edge = публичный TLS DDG; его SHA256 — это pin (pcs)${C_0}")
  $(echo -e "${C_GR}для хоста панели. Панель и DDG скрипт не меняет.${C_0}")

  1) Проверить сертификат edge (read-only)
  2) Обновить pin и локальные памятки
  0) Назад
EOF
        ask "Выбор" choice ""
        case "$choice" in
            1) _waf_check_edge no ;;
            2) _waf_check_edge yes ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
    done
}

# ── X-ray JSON для панели (Host → X-ray JSON) ─────────────────────────
# Балансир: все DDG-хосты (outbound node*) + прокси нод (proxy*) в одном
# Super_Balancer (random) — юзер получает DG-эджи в процессе балансировки.
# Роутинг — RoscomVPN (RU/BY direct, YT/TG/GitHub через прокси, реклама блок).
# Шаблон лежит на раздаче (waf/host-xray-template.json): подставляем домен
# ноды и резолвим его edge-IP (dns.hosts — чтобы клиент не лил DNS в систему).
# Повторный показ: пункт меню 5 (Просмотр конфигов панели).
waf_dg_xray_json(){
    local domain="$1"
    [[ -n "$domain" ]] || domain="$(env_get DOMAIN 2>/dev/null)"
    [[ -n "$domain" ]] || { warn "DOMAIN не задан — X-ray JSON не собрать."; return 1; }

    step "X-ray JSON для Host (балансир DG + RoscomVPN-роутинг)"

    # edge-IP: приоритет — явно указанный при установке (DG_EDGE_IP, без DNS),
    # фолбэк — резолв домена (домен за DDG, A-запись публичная)
    local edge_ip=""
    edge_ip="$(env_get DG_EDGE_IP 2>/dev/null)"
    if [[ -n "$edge_ip" ]]; then
        ok "  edge из deploy.env: ${edge_ip} (указан при установке)"
    else
        edge_ip="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1; exit}')" || edge_ip=""
    fi
    if [[ -z "$edge_ip" ]]; then
        warn "Не удалось резолвить ${domain} — пропишу плейсхолдер, замени вручную."
        edge_ip="__DG_EDGE_IP__"
    else
        ok "  ${domain} → ${edge_ip} (edge DDoS-Guard)"
    fi

    # тянем шаблон с раздачи и подставляем
    local tpl
    tpl="$(curl -fsSL --max-time 20 "${WAF_XRAY_TPL}" 2>/dev/null)" \
        || die "Не удалось скачать шаблон X-ray JSON с ${WAF_XRAY_TPL}"
    printf '%s' "$tpl" \
        | sed "s/__DG_DOMAIN__/${domain}/g; s/__DG_EDGE_IP__/${edge_ip}/g" \
        | jq '.' > "$WAF_XRAY_OUT" 2>/dev/null \
        || die "Шаблон X-ray JSON не собрался (jq). Проверь ${WAF_XRAY_TPL}"
    chmod 600 "$WAF_XRAY_OUT"

    _waf_xray_json_show
}

# показать готовый X-ray JSON + инструкцию (используется и в waf_status)
_waf_xray_json_show(){
    [[ -f "$WAF_XRAY_OUT" ]] || { warn "X-ray JSON ещё не сгенерирован (установка DG)."; return 1; }
    echo
    echo -e "  ${C_C}Remnawave → Hosts → твой DG-хост → X-ray JSON:${C_0}"
    echo -e "  ${C_GR}вставь целиком (файл: ${WAF_XRAY_OUT}):${C_0}"
    echo
    cat "$WAF_XRAY_OUT"
    echo
    echo -e "  ${C_G}✓${C_0} Работает вместе с RoscomVPN-роутингом"
    echo -e "    ${C_GR}(github.com/hydraponique/roscomvpn-routing):${C_0}"
    echo -e "    ${C_GR}RU/BY — direct, YouTube/Telegram/GitHub — через прокси,${C_0}"
    echo -e "    ${C_GR}реклама и телеметрия — блок; балансир DG-эджей встроен.${C_0}"
    [[ -n "$(grep -o '__DG_EDGE_IP__' "$WAF_XRAY_OUT" 2>/dev/null)" ]] && \
        warn "ВНИМАНИЕ: __DG_EDGE_IP__ не подставился — впиши edge-IP DG руками."
    echo -e "    ${C_GR}Несколько Hosts в панели? Добавь их в dns.hosts по аналогии.${C_0}"
}

# ════════════════════ ГЕНЕРАЦИЯ (режим WAF) ═════════════════════════
# Вызывается из gen_all (stage/gen.sh) при NODE_MODE=waf.
# Артефакты: node_profile.json, xhttp_extra_waf_{ws,xh}.json, haproxy.cfg, Caddyfile.

waf_gen_all(){
    local domain; domain="$(env_get DOMAIN)"; [[ -n "$domain" ]] || die "DOMAIN пуст."
    local ws_paths xh_paths
    ws_paths="$(env_get WAF_WS_PATHS)"; xh_paths="$(env_get WAF_XH_PATHS)"
    [[ -n "$ws_paths" && -n "$xh_paths" ]] || die "Пути WAF не заданы — запусти «Установка DDos-Guard»."
    local cert_fc cert_key
    cert_fc="$(env_get CERT_FC)"; cert_key="$(env_get CERT_KEY)"

    step "Генерация конфигов (режим WAF: $(env_get WAF_PROVIDER))"

    # ── node_profile.json: два инбаунда (WS + XH), proxy-protocol от HAProxy ──
    # routing: явные CIDR приватных сетей вместо geoip:private — артефакт
    # одинаков со standalone ddg.sh и не зависит от geo-дат файлов образа.
    jq -n \
        --argjson ws_port "$WAF_WS_PORT" \
        --argjson xh_port "$WAF_XH_PORT" \
        --arg ws_path "$WAF_WS_PATH_INTERNAL" \
        --arg xh_path "$WAF_XH_PATH_INTERNAL" \
    '{
        log: { loglevel: "warning" },
        inbounds: [
            {
                tag: "WS", port: $ws_port, listen: "127.0.0.1", protocol: "vless",
                settings: { clients: [], decryption: "none" },
                sniffing: { enabled: true, routeOnly: true, destOverride: ["http","tls","quic"] },
                streamSettings: {
                    network: "ws", security: "none",
                    wsSettings: { path: $ws_path, acceptProxyProtocol: true }
                }
            },
            {
                tag: "XH", port: $xh_port, listen: "127.0.0.1", protocol: "vless",
                settings: { clients: [], decryption: "none" },
                sniffing: { enabled: true, routeOnly: true, destOverride: ["http","tls","quic"] },
                streamSettings: {
                    network: "xhttp", security: "none",
                    # acceptProxyProtocol для xhttp живёт в sockopt (не в xhttpSettings!)
                    sockopt: { acceptProxyProtocol: true },
                    xhttpSettings: { mode: "packet-up", path: $xh_path }
                }
            }
        ],
        outbounds: [
            { tag: "direct", protocol: "freedom" },
            { tag: "block",  protocol: "blackhole" }
        ],
        routing: {
            domainStrategy: "AsIs",
            rules: [
                { type:"field", ip:["0.0.0.0/8","10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16","172.16.0.0/12","192.168.0.0/16","224.0.0.0/4","::/128","::1/128","fc00::/7","fe80::/10","ff00::/8"], outboundTag:"block" },
                { type:"field", domain:["domain:localhost","domain:local"], outboundTag:"block" },
                { type:"field", protocol:["bittorrent"], outboundTag:"block" }
            ]
        }
    }' > "${APERTURE_ETC}/node_profile.json"
    ok "  node_profile.json (WS :${WAF_WS_PORT} + XH :${WAF_XH_PORT}, proxy-protocol)"

    # ── extra-конфиги для Host в панели (без кук! путь = первый публичный) ──
    local ws_first xh_first
    ws_first="$(awk '{print $1}' <<<"$ws_paths")"
    xh_first="$(awk '{print $1}' <<<"$xh_paths")"
    jq -n --arg p "$ws_first" '{ path: $p }' \
        > "${APERTURE_ETC}/xhttp_extra_waf_ws.json"
    jq -n --arg p "$xh_first" '{ mode: "packet-up", path: $p }' \
        > "${APERTURE_ETC}/xhttp_extra_waf_xh.json"
    ok "  xhttp_extra_waf_{ws,xh}.json (path = публичный путь, без кук)"

    # ── haproxy.cfg (роутинг по путям, XFF-доверие эджам DG, бан-лист) ──
    _waf_haproxy_cfg "$cert_fc" "$cert_key" "$ws_paths" "$xh_paths"
    ok "  haproxy.cfg"

    # ── Caddyfile (магазин на unix-сокете) ──
    _waf_caddyfile
    ok "  Caddyfile"

    # бан-файл должен существовать ДО старта haproxy (ACL -f падает без файла)
    touch "$BAN_FILE"

    ok "Генерация завершена (режим WAF)."
}

# ── HAProxy: конфиг WAF-режима ───────────────────────────────────────
_waf_haproxy_cfg(){
    local cert_fc="$1" cert_key="$2" ws_paths="$3" xh_paths="$4"
    mkdir -p "$HAPROXY_DIR"
    local combined="${HAPROXY_DIR}/default.pem"
    if [[ -f "$cert_fc" && -f "$cert_key" ]]; then
        cat "$cert_fc" "$cert_key" > "$combined"; chmod 600 "$combined"
    else
        warn "Серты не найдены ($cert_fc) — haproxy.cfg сгенерится, но проверь пути."
    fi

    # списки путей: /p1 /p2 …
    local ws_list xh_list net
    ws_list=""; for net in $ws_paths; do ws_list+=" ${net}"; done
    xh_list=""; for net in $xh_paths; do xh_list+=" ${net}"; done
    # xh-пути → regex-альтернатива без ведущих слешей (для replace-path)
    local xh_regex="" p
    for p in $xh_paths; do xh_regex+="${p#/}|"; done
    xh_regex="${xh_regex%|}"
    # сети эджей DG одной строкой для ACL
    local dg_nets; dg_nets="${DG_EDGE_NETS[*]}"

    # нейтральная страница ошибок (errorfile): тело не выдаёт HAProxy
    cat > "${HAPROXY_DIR}/error.http" <<'ERROREOF'
HTTP/1.0 400 Bad Request
Content-Type: text/html; charset=utf-8
Cache-Control: no-store, no-cache, must-revalidate
Connection: close

<!doctype html><html lang="ru"><head><meta charset="utf-8"><title>400 Bad Request</title></head><body><h1>400 Bad Request</h1><p>Сервер не смог обработать запрос.</p></body></html>
ERROREOF
    chmod 644 "${HAPROXY_DIR}/error.http"

    cat > "${HAPROXY_DIR}/haproxy.cfg" <<EOF
global
    log stdout format raw local0
    maxconn 100000
    tune.ssl.default-dh-param 2048
    # h2-тюнинг под xhttp packet-up (как в CDN-режиме)
    tune.h2.initial-window-size 536870912
    # Стримы/соединение: 50-100+ юзеров могут ехать на одном соединении эджа
    # CDN (долгоживущий даунлинк-стрим + всплески аплинк-запросов packet-up) —
    # 1024 = запас ×2-3 от пика такого соединения.
    tune.h2.max-concurrent-streams 1024
    # ── global-тюнинг 3.4 (блок синхронизирован: gen.sh / ddg.sh / waf.sh) ──
    # Резерв буфера под рерайты: дефолт = половина bufsize, и именно он
    # ограничивает блок заголовков запроса (сверх — HTTP 400). Наши рерайты
    # (301, Connection: close) укладываются в 1024 с запасом — заголовки
    # получают bufsize-1024 вместо половины буфера.
    tune.maxrewrite 1024
    # rq-load сознательно НЕ ставим: авто-умерение лимита при перегрузке
    # run-queue душило бы живые нагруженные соединения (50-100 юзеров с
    # одного эджа) именно в момент пика. Реальный ограничитель — maxconn,
    # стримы его не расходуют. Потоки НЕ задаём: дефолт 3.4 — авто (все CPU
    # ноды), явный nbthread отключил бы авто-привязку CPU.
    # H2-ошибки логируем только инвалидирующие соединение: сканерский мусор
    # уровня стримов зашумляет логи, пряча реальные протокольные аномалии.
    tune.h2.log-errors connection
    # Мягкий останов: закрытие длинных xhttp/h2-туннелей растягивается на 30s
    # при soft-stop (SIGUSR1 = stop_signal в docker-compose; дефолтный сигнал
    # docker SIGTERM = мгновенный hard-stop). hard-stop-after ОБЯЗАН быть
    # выше close-spread-time — иначе дрейн зависает до таймаута.
    close-spread-time 30s
    hard-stop-after 60s

defaults
    mode http
    log global
    option httplog
    option dontlognull
    option http-keep-alive
    timeout connect 30s
    timeout client  3600s
    timeout server  3600s
    timeout tunnel  3600s
    timeout http-request 15s

frontend https_in
    # h2 принимаем (аплинк packet-up = GET с телом — только h2; карточка
    # XH-хоста в панели несёт ALPN h2, эдж DG ходит к нам тем же протоколом,
    # что и клиент). WS-безопасность не страдает: ws-клиенты идут по h1
    # (карточка ALPN http/1.1), а h2-запрос на ws-путь остаётся без Upgrade
    # и молча уходит в decoy (fail-closed).
    # Жёсткую SNI-проверку НЕ ставим: эдж DG может приходить без SNI или с
    # именем, которого нет в нашем серте — дефолт-серт обслужит и это;
    # включать только после проверки поведения конкретного инстала DG.
    bind :443 ssl crt /etc/haproxy/default.pem alpn h2,http/1.1 ssl-min-ver TLSv1.2

    # ── реальный IP клиента: XFF доверяем ТОЛЬКО эджам DDoS-Guard ──
    acl from_dg src ${dg_nets}
    http-request set-src req.hdr_ip(X-Forwarded-For,-1) if from_dg { req.hdr(X-Forwarded-For) -m found }

    # ── бан по реальному IP (src уже клиентский после set-src) ──
    acl is_banned src -f /etc/haproxy/banned_ips.lst
    http-request silent-drop if is_banned

    http-request set-header X-Forwarded-Proto https

    # 5xx не светим: 502/503 от бэкендов И собственные ошибки HAProxy (503 при
    # лежащем бэкенде) выдают прокси за витриной — любые 5xx отдаются как 400.
    # http-after-response, а не http-response: последний НЕ применяется к
    # ответам, сгенерированным самим HAProxy (docs haproxy 4.2-http-after-response).
    # errorfile — вторая половина: дефолтное ТЕЛО ошибки тоже палит HAProxy
    # («503 Service Unavailable / No server is available…») — заменяем на
    # нейтральную страницу (status-строка файла уже 400).
    errorfile 502 /etc/haproxy/error.http
    errorfile 503 /etc/haproxy/error.http
    errorfile 504 /etc/haproxy/error.http
    http-after-response set-status 400 reason "Bad Request" if { status 500:599 }

    # ── апгрейд для WS ──
    acl up_hdr  hdr(Upgrade) -i websocket
    acl up_conn hdr_sub(Connection) -i upgrade

    # ── 10 публичных WebSocket-путей: ТОЧНОЕ совпадение (продолжения путей не
    #    задуманы — бэкенд ниже рерайтит всё в плоский /ws) ──
    acl is_ws path -i${ws_list}

    # ── 10 публичных xHTTP-путей: границы те же, что у replace-path ниже
    #    (конец пути либо '/'), иначе префиксный матчинг пускал бы /<путь>-extra,
    #    а рерайт не срабатывал — Xray получил бы публичный путь вместо /xh ──
    acl is_xh path_reg ^/(?i)(${xh_regex})(/|$)

    # ── роутинг: путь (+апгрейд для ws) → транспорт, прочее → магазин ──
    use_backend ws if is_ws up_hdr up_conn
    use_backend xh if is_xh
    default_backend decoy

backend ws
    # все публичные ws-пути рерайтятся в один внутренний /ws
    http-request set-path ${WAF_WS_PATH_INTERNAL}
    # check-send-proxy: health-check сам говорит PROXY-протоколом (DE-схема)
    server xray_ws 127.0.0.1:${WAF_WS_PORT} send-proxy-v2 check check-send-proxy inter 5s fall 3 rise 2

backend xh
    # replace-path с сохранением суффикса (/xh/<хвост>) — схема рабочего DE-инстала:
    # не зависит от слеша на конце пути, в отличие от плоского set-path.
    http-request replace-path ^/(?i)(${xh_regex})(/.*)?$ ${WAF_XH_PATH_INTERNAL}\2
    # сжатие ломает тело аплинка packet-up (как в CDN-режиме)
    http-request del-header Accept-Encoding
    # h2 к Xray: packet-up получает GET-аплинк; HAProxy 3.4 (LTS)
    server xray_xh 127.0.0.1:${WAF_XH_PORT} send-proxy-v2 check inter 5s fall 3 rise 2 proto h2

backend decoy
    # магазин-заглушка на unix-сокете (TCP-порт не занимается)
    server caddy unix@/run/caddy/site.sock
EOF
}

# ── Caddyfile: витрина-заглушка на unix-сокете ──────────────────────
# Контейнер caddy работает БЕЗ сети (network_mode=none): витрина смонтирована
# в /srv, сокет — в /run/caddy (общий том с haproxy). Контейнерные пути
# фиксированы; единственная подстановка — API-префиксы темы витрины
# (env WAF_API_PATHS, ставится из meta.conf темы; дефолт — прежний
# магазинный список, чтобы живые ноды без env рендерились как раньше).
_waf_caddyfile(){
    mkdir -p "$CADDY_DIR"
    local api_paths
    api_paths="$(env_get WAF_API_PATHS 2>/dev/null)"
    [[ -z "$api_paths" ]] && api_paths="/api/* /shop/* /catalog/* /tracking/* /realtime/* /support/* /live/* /ws/*"
    cat > "${CADDY_DIR}/Caddyfile" <<EOF
# Витрина-заглушка (режим WAF / DDoS-Guard).
# DG → haproxy :443 → default_backend decoy → этот сокет. TCP-порт не
# занимается: Caddy слушает только unix-сокет.
{
    admin off
    auto_https off
}
http:// {
    bind unix//run/caddy/site.sock
    root * /srv
    encode gzip

    header {
        -Server
        X-Content-Type-Options nosniff
        Referrer-Policy strict-origin-when-cross-origin
        X-Frame-Options SAMEORIGIN
        # Заглушку не кешируем (эджи DG могут кешировать статику — не даём повода)
        >Cache-Control "no-store, no-cache, must-revalidate, proxy-revalidate, max-age=0"
        >Pragma "no-cache"
        >Expires "0"
        -ETag
        -Last-Modified
    }

    # Правдоподобные JSON на API-путях темы витрины (кроме перехваченных HAProxy).
    @apipath path ${api_paths}
    handle @apipath {
        header Content-Type application/json
        respond \`{"ok":true,"error":null,"data":{}}\` 200
    }

    # всё прочее — витрина (SPA-fallback на index.html)
    handle {
        try_files {path} /index.html
        file_server
    }
}
EOF
}

# ════════════════ ВИТРИНА-ЗАГЛУШКА (тема из каталога decoys) ═════════
# Самодостаточный статический сайт (без внешних CDN-шрифтов/скриптов —
# не палит зависимостями и работает при отрезанной внешке). Шаблоны живут
# в dist/decoys/<тема>/ на раздаче (lib/decoys.sh — единый источник для
# WAF и selfsteal): плейсхолдеры бренда/домена/контакта подставляет python
# (HTML-экранирование, повторная подстановка исключена), в <head> ставится
# уникальный маркер установки SITE_MARKER — по нему e2e-проверка отличает
# ЭТУ витрину от чужого origin/кэша DG. Словари путей туннелей берутся из
# meta.conf темы — тематика витрины и пути согласованы по построению.

waf_mask_run(){
    step "Заглушка-магазин (WAF)"
    deps_check base
    command -v python3 >/dev/null 2>&1 || ensure_pkg python3 python3 "python3"
    local shop domain contact marker
    shop="$(env_get WAF_SHOP_NAME 2>/dev/null)"; shop="${shop:-NORTHLINE}"
    domain="$(env_get DOMAIN 2>/dev/null)"
    contact="$(env_get WAF_CONTACT_EMAIL 2>/dev/null)"
    marker="$(env_get SITE_MARKER 2>/dev/null)"
    if [[ -z "$marker" ]]; then
        marker="ddg-site-$(openssl rand -hex 12)"
        env_set SITE_MARKER "$marker"
    fi
    if [[ -z "$domain" ]]; then
        warn "DOMAIN не задан — на витрине будет shop.example.com."
        domain="shop.example.com"
    fi
    SITE_MARKER="$marker" _waf_shop_mask "$shop" "$domain" "$contact"
}

_waf_shop_mask(){
    local brand="$1" domain="$2" contact="${3:-}"
    mkdir -p "${WAF_WEBROOT}"; chmod 755 "${WAF_WEBROOT}"
    # Витрина — из каталога заглушек dist/decoys (единый источник для всех
    # инсталлов; шаблон-heredoc выселён сюда из waf.sh/ddg.sh). Тема — из env
    # WAF_DECOY (ставится при выборе в waf_dg_install), дефолт shop — прежняя
    # витрина-магазин: живые ноды без WAF_DECOY рендерятся как раньше.
    local name; name="$(env_get WAF_DECOY 2>/dev/null || echo shop)"
    decoy_fetch "$name" "${WAF_WEBROOT}" \
        || die "Не удалось скачать витрину «${name}» (${DIST_BASE}/decoys/${name}/)."
    decoy_render "${WAF_WEBROOT}" "$brand" "$domain" "$contact" "${SITE_MARKER:-ddg-preview}"
    ok "Витрина ${brand} обновлена (тема: ${name}, маркер: ${SITE_MARKER:-ddg-preview})."
}

# ════════════════ СЕРТИФИКАТ ORIGIN ══════════════════════════════════
# Публичный TLS терминирует DG (их серт на домен). Ориджину достаточно
# self-signed: в ЛК DG отключается проверка серта ориджина. Если политика
# DG проверки не отключает — подставляются свои файлы (DG_ORIGIN_CERT/KEY,
# спрашиваются при установке). Renewal не нужен (10 лет).

_waf_selfsigned_cert(){
    local domain="$1"
    step "Сертификат ориджина (${domain})"
    mkdir -p "$WAF_CERT_DIR"; chmod 700 "$WAF_CERT_DIR"
    if [[ -n "${DG_ORIGIN_CERT:-}" || -n "${DG_ORIGIN_KEY:-}" ]]; then
        [[ -r "${DG_ORIGIN_CERT:-}" && -r "${DG_ORIGIN_KEY:-}" ]] || die "Нужны оба файла: сертификат и ключ ориджина."
        openssl x509 -in "$DG_ORIGIN_CERT" -checkend 0 -noout >/dev/null || die "Сертификат ориджина истёк или не читается."
        openssl x509 -in "$DG_ORIGIN_CERT" -checkhost "$domain" -noout >/dev/null || die "Сертификат ориджина выписан не на этот домен."
        local cp kp
        cp=$(openssl x509 -in "$DG_ORIGIN_CERT" -pubkey -noout)
        kp=$(openssl pkey -in "$DG_ORIGIN_KEY" -pubout 2>/dev/null) || die "Закрытый ключ не читается (нужен ключ без пароля)."
        [[ "$cp" == "$kp" ]] || die "Сертификат и ключ ориджина не совпадают."
        [[ "$DG_ORIGIN_CERT" == "${WAF_CERT_DIR}/fullchain.pem" ]] || cp "$DG_ORIGIN_CERT" "${WAF_CERT_DIR}/fullchain.pem"
        [[ "$DG_ORIGIN_KEY" == "${WAF_CERT_DIR}/privkey.pem" ]] || cp "$DG_ORIGIN_KEY" "${WAF_CERT_DIR}/privkey.pem"
        ok "Свой сертификат ориджина установлен."
    elif [[ -s "${WAF_CERT_DIR}/fullchain.pem" && -s "${WAF_CERT_DIR}/privkey.pem" ]] &&
         openssl x509 -checkend 2592000 -checkhost "$domain" -noout -in "${WAF_CERT_DIR}/fullchain.pem" >/dev/null 2>&1; then
        info "Существующий сертификат ориджина сохранён."
    else
        openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=${domain}" \
            -addext "subjectAltName=DNS:${domain}" \
            -keyout "${WAF_CERT_DIR}/privkey.pem" \
            -out "${WAF_CERT_DIR}/fullchain.pem" 2>/dev/null \
            || die "Не удалось сгенерировать self-signed серт."
        ok "Сгенерирован self-signed (10 лет, SAN: ${domain})."
    fi
    chmod 600 "${WAF_CERT_DIR}/privkey.pem" "${WAF_CERT_DIR}/fullchain.pem"
    env_set CERT_FC "${WAF_CERT_DIR}/fullchain.pem"
    env_set CERT_KEY "${WAF_CERT_DIR}/privkey.pem"
    warn "Не забудь: в ЛК DG проверка сертификата ориджина должна быть ОТКЛЮЧЕНА (или подставлен свой серт)."
}

# ════════════════ ГЕНЕРАЦИЯ ПУТЕЙ ════════════════════════════════════
# Случайно выбирает 10 уникальных путей из словаря (печатает через пробел).
_waf_paths_gen(){
    local -n dict="$1"
    printf '%s\n' "${dict[@]}" | shuf -n 10 | tr '\n' ' ' | sed 's/ $//'
}

# ════════════════ БАН-ЛИСТ (silent-drop по реальному IP) ════════════

waf_ban_menu(){
    while true; do
        step "Бан-лист IP (silent-drop)"
        if [[ -s "$BAN_FILE" ]]; then
            echo -e "  ${C_C}Забанено:${C_0}"
            nl -w 4 -s ') ' "$BAN_FILE" | sed 's/^/  /'
        else
            info "Бан-лист пуст."
        fi
        cat <<EOF

  $(echo -e "${C_GR}Забаненный IP не получает ответа вовсе (silent-drop) — соединение висит.${C_0}")
  $(echo -e "${C_GR}Изменения применяются рестартом HAProxy (~1 сек простой тракта).${C_0}")

  1) Забанить IP
  2) Разбанить IP
  0) Назад
EOF
        ask "Выбор" choice ""
        case "$choice" in
            1) _waf_ban_add ;;
            2) _waf_ban_del ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
    done
}

_waf_ban_add(){
    local ip
    ask "IP для бана" ip ""
    is_ipv4 "$ip" || { warn "Некорректный IPv4."; return 1; }
    if grep -qxF "$ip" "$BAN_FILE" 2>/dev/null; then
        warn "${ip} уже в бан-листе."; return 0
    fi
    touch "$BAN_FILE"; echo "$ip" >> "$BAN_FILE"
    ok "Забанен: ${ip}"
    _waf_ban_reload
}

_waf_ban_del(){
    local ip
    ask "IP для разбана" ip ""
    if ! grep -qxF "$ip" "$BAN_FILE" 2>/dev/null; then
        warn "${ip} нет в бан-листе."; return 0
    fi
    local tmp="${BAN_FILE}.tmp.$$"
    # grep -v выходит с 1, когда после фильтра не осталось строк — это норма
    grep -vxF "$ip" "$BAN_FILE" > "$tmp" || true
    mv -f "$tmp" "$BAN_FILE"
    ok "Разбанен: ${ip}"
    _waf_ban_reload
}

_waf_ban_reload(){
    # HAProxy читает -f файл только при старте — рестарт контейнера.
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -q '^haproxy$'; then
        ( cd "$HAPROXY_DIR" && docker compose restart ) >/dev/null 2>&1 \
            && ok "HAProxy перезапущен — бан применён." \
            || { docker restart haproxy >/dev/null 2>&1 || warn "Не удалось перезапустить HAProxy."; }
    else
        warn "HAProxy не запущен — правило применится при старте."
    fi
}

# ════════════════ СМЕНА РЕЖИМА (CDN ↔ WAF) ══════════════════════════
# Оба режима занимают :443 у HAProxy => на ноде строго один режим (XOR).
# Смена сохраняет домен и серты обоих режимов, перегенерит конфиги.

waf_switch_mode(){
    step "Смена режима ноды"
    env_load || die "Нет конфига — сначала установка."
    local mode; mode="$(env_get NODE_MODE 2>/dev/null)"; mode="${mode:-cdn}"

    if [[ "$mode" == "waf" ]]; then
        # ── WAF → CDN ──
        [[ -n "$(env_get ACTIVE_PRESETS)" ]] \
            || die "Активных CDN-пресетов нет — сначала «Настройка CDN»."
        info "Сейчас: WAF ($(env_get WAF_PROVIDER)). Переключаю на CDN ($(env_get ACTIVE_PRESETS))."
        ask_yn "Переключить ноду в режим CDN? (рестарт фронт-тракта)" Y || { info "Отменено."; return 1; }

        # вернуть серты CDN, если живы; иначе — перевыпуск
        local cfc ckey
        cfc="$(env_get CERT_FC_CDN 2>/dev/null)"; ckey="$(env_get CERT_KEY_CDN 2>/dev/null)"
        if [[ -n "$cfc" && -f "$cfc" && -n "$ckey" && -f "$ckey" ]]; then
            env_set CERT_FC "$cfc"; env_set CERT_KEY "$ckey"
            ok "Серты CDN восстановлены из бэкапа."
        else
            warn "Серты CDN не найдены — запуск выпуска (интерактив)."
            certs_acquire "$(env_get DOMAIN)"
            env_set CERT_FC "$CERT_FC_HOST"; env_set CERT_KEY "$CERT_KEY_HOST"
        fi

        env_set NODE_MODE "cdn"
        # CDN-контракт firewall: :80 открыт ПОСТОЯННО (301+HSTS, mts-ориджин,
        # certbot HTTP-01) — WAF-режим его не открывал; идемпотентно возвращаем
        firewall_setup "$(env_get PANEL_EGRESS_IP 2>/dev/null || env_get PANEL_IP)" \
                       "$(env_get NODE_PORT 2>/dev/null || echo 2222)"
        mask_run        # заглушка StreamHub (CDN)
        gen_all         # генерит CDN-вариант конфигов
        # compose-файлы CDN-варианта (без сокета/бан-листа)
        _install_caddy_container
        _install_haproxy_container
        _waf_up_front
        ok "Нода в режиме CDN."
    else
        # ── CDN → WAF ──
        [[ -n "$(env_get WAF_PROVIDER 2>/dev/null)" ]] \
            || die "WAF не настроен — сначала «Установка DDoS-Guard»."
        info "Сейчас: CDN ($(env_get ACTIVE_PRESETS)). Переключаю на WAF ($(env_get WAF_PROVIDER))."
        ask_yn "Переключить ноду в режим WAF? (рестарт фронт-тракта)" Y || { info "Отменено."; return 1; }

        # бэкап CDN-сертов для обратного переключения
        local cfc ckey
        cfc="$(env_get CERT_FC 2>/dev/null)"; ckey="$(env_get CERT_KEY 2>/dev/null)"
        [[ -n "$cfc" ]] && env_set CERT_FC_CDN "$cfc"
        [[ -n "$ckey" ]] && env_set CERT_KEY_CDN "$ckey"

        _waf_selfsigned_cert "$(env_get DOMAIN)"
        env_set NODE_MODE "waf"
        waf_mask_run    # заглушка-магазин
        gen_all         # генерит WAF-вариант конфигов
        _waf_caddy_compose
        _waf_haproxy_compose
        _waf_up_front
        ok "Нода в режиме WAF."
    fi
    warn "node_profile.json изменён — обнови его в панели Remnawave"
    warn "(Управление → Профили; просмотр — WAF → пункт 5)."
}

# ════════════════ COMPOSE-ФАЙЛЫ WAF ══════════════════════════════════
# Caddy — БЕЗ сети (network_mode=none): витрина смонтирована в /srv,
# сокет — в /run/caddy (общий с haproxy том, хост-каталог WAF_CADDY_RUN —
# персистентный, переживает ребут). Раскладка как в standalone ddg.sh.

_waf_caddy_compose(){
    mkdir -p "$CADDY_DIR" "$WAF_CADDY_RUN"
    cat > "${CADDY_DIR}/docker-compose.yml" <<EOF
services:
  caddy:
    image: caddy:2-alpine
    container_name: caddy
    restart: always
    network_mode: none
    user: root
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ${WAF_WEBROOT}:/srv:ro
      - ${WAF_CADDY_RUN}:/run/caddy
    logging:
      driver: json-file
      options: { max-size: 50m, max-file: 3 }
EOF
    ok "Caddy-контейнер сконфигурирован (без сети; сокет ${WAF_SOCK_HOST})."
}

_waf_haproxy_compose(){
    mkdir -p "$HAPROXY_DIR"
    cat > "${HAPROXY_DIR}/docker-compose.yml" <<EOF
services:
  haproxy:
    image: haproxy:3.4-alpine
    container_name: haproxy
    restart: always
    network_mode: host
    user: root
    # SIGUSR1 = soft-stop (пара к close-spread-time/hard-stop-after в cfg):
    # docker stop/restart дрейнит длинные xhttp/h2-туннели, а не рвёт их
    # сразу (дефолтный SIGTERM = мгновенный hard-stop). stop_grace_period
    # ОБЯЗАН быть выше hard-stop-after (60s): дефолтные 10s docker убил бы
    # контейнер SIGKILL-ом раньше, чем дрейн закончится.
    stop_signal: SIGUSR1
    stop_grace_period: 70s
    volumes:
      - ./haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro
      - ./default.pem:/etc/haproxy/default.pem:ro
      # нейтральная страница ошибок (5xx не светят HAProxy)
      - ./error.http:/etc/haproxy/error.http:ro
      # бан-лист: правится на хосте, применяется рестартом контейнера
      - ${BAN_FILE}:/etc/haproxy/banned_ips.lst:ro
      # до сокета Caddy
      - ${WAF_CADDY_RUN}:/run/caddy:ro
    logging:
      driver: json-file
      options: { max-size: 50m, max-file: 3 }
EOF
    ok "HAProxy-контейнер сконфигурирован (3.4-alpine + бан-лист + сокет)."
}

# Подъём фронт-тракта с учётом зависимости по unix-сокету:
# caddy обязан подняться РАНЬШЕ haproxy (иначе haproxy стартует без сокета).
_waf_up_front(){
    ( cd "$CADDY_DIR"   && docker compose up -d ) >/dev/null 2>&1 || die "Не удалось поднять Caddy."
    ( cd "$HAPROXY_DIR" && docker compose up -d ) >/dev/null 2>&1 || die "Не удалось поднять HAProxy."
    ok "Фронт-тракт перезапущен (caddy → haproxy)."
}

# ════════════════ СТАТУС WAF ════════════════════════════════════════

waf_status(){
    step "Статус WAF-ноды"
    env_load 2>/dev/null || true
    local mode; mode="$(env_get NODE_MODE 2>/dev/null)"; mode="${mode:-cdn}"
    local provider; provider="$(env_get WAF_PROVIDER 2>/dev/null)"
    local domain; domain="$(env_get DOMAIN 2>/dev/null)"

    if [[ "$mode" != "waf" ]]; then
        warn "Нода в режиме CDN — WAF не активен."
        [[ -n "$provider" ]] && info "Настроен WAF-провайдер: ${provider} (вернуть — «Сменить режим»)."
        return 1
    fi

    echo -e "  ● Режим:      ${C_G}WAF${C_0} (${provider:-?})"
    echo -e "  ● Домен:      ${domain:-—}"
    echo -e "  ● Edge DDG:   $(env_get DG_EDGE_IP 2>/dev/null || echo '—'):$(env_get DG_EDGE_PORT 2>/dev/null || echo 443)"

    # сертификат edge (pin/pki) — чем заполнять pcs в хосте панели
    if [[ -f "${APERTURE_ETC}/edge-cert.json" ]]; then
        local emode esha echecked
        emode="$(jq -r .mode "${APERTURE_ETC}/edge-cert.json" 2>/dev/null)"
        esha="$(jq -r .sha256 "${APERTURE_ETC}/edge-cert.json" 2>/dev/null)"
        echecked="$(jq -r .checkedAt "${APERTURE_ETC}/edge-cert.json" 2>/dev/null | cut -c1-16)"
        echo -e "  ● Edge-серт:  ${C_G}${emode:-?}${C_0}  sha256: ${esha:0:12}…${esha: -8}  (${echecked:-—})"
    else
        echo -e "  ● Edge-серт:  ${C_Y}не получен${C_0} (установка до обновления) — «Сертификат edge DDG»"
    fi
    echo -e "  ● Серты:      self-signed ориджин (публичный TLS — на DG)"

    # пути
    local ws_paths xh_paths
    ws_paths="$(env_get WAF_WS_PATHS 2>/dev/null)"
    xh_paths="$(env_get WAF_XH_PATHS 2>/dev/null)"
    echo -e "  ● ws-пути:    ${C_G}$(echo "$ws_paths" | wc -w)${C_0} шт."
    echo -e "  ● xh-пути:    ${C_G}$(echo "$xh_paths" | wc -w)${C_0} шт."

    # бан-лист
    local nb=0; [[ -f "$BAN_FILE" ]] && nb="$(grep -cve '^\s*$' "$BAN_FILE" 2>/dev/null || echo 0)"
    echo -e "  ● Бан-лист:   ${nb} IP"

    # контейнеры
    echo -e "\n  ${C_C}КОНТЕЙНЕРЫ${C_0}"
    local c
    for c in haproxy caddy remnanode; do
        local st; st="$(docker ps -a --filter "name=^${c}$" --format '{{.Status}}' 2>/dev/null)"
        if [[ -n "$st" && "$st" == Up* ]]; then
            echo -e "  ${C_G}✓${C_0} $(printf '%-12s' "$c") ${st}"
        else
            echo -e "  ${C_R}✗${C_0} $(printf '%-12s' "$c") ${C_R}${st:-не найден}${C_0}"
        fi
    done

    # сокет заглушки
    echo -e "\n  ${C_C}ДЕКОЙ${C_0}"
    if [[ -S "$WAF_SOCK_HOST" ]]; then
        echo -e "  Сокет:       ${C_G}${WAF_SOCK_HOST}${C_0} — жив"
    else
        echo -e "  Сокет:       ${C_R}${WAF_SOCK_HOST} отсутствует${C_0} (caddy не поднялся?)"
    fi
    [[ -f "${WAF_WEBROOT}/index.html" ]] \
        && echo -e "  Витрина:     ${C_G}магазин${C_0} ($(env_get WAF_SHOP_NAME 2>/dev/null || echo NORTHLINE), маркер: $(env_get SITE_MARKER 2>/dev/null | cut -c1-20)…)" \
        || echo -e "  Витрина:     ${C_R}не установлена${C_0}"

    # конфиги панели (узел-профиль / X-ray JSON) — отдельный пункт меню
    info "Конфиги панели — «WAF и Anti-DDoS» → пункт 5 (Просмотр конфигов)."
}

# ══════════════ ПРОСМОТР КОНФИГОВ ПАНЕЛИ (Remnawave) ═════════════════
# Всё, что вставляется в панель/клиентские шаблоны руками, — в одном месте:
#   1) узел-профиль ноды  → Управление → Профили (конфиг Xray ноды;
#      серверный формат как в рабочем DE-инстале: инбаунды за HAProxy,
#      acceptProxyProtocol, клиенты добавляет панель)
#   2) XHTTP Extra (ws+xh) → клиентские шаблоны / Host
#   3) X-ray JSON клиента  → Подписка → Шаблоны: X-ray JSON (балансир DG)
#   4) эталон хоста панели → чистая конфигурация хоста (WS + XHTTP)
#   5) пути туннелей       → полные списки 10 ws + 10 xh
waf_configs_menu(){
    while true; do
        step "Просмотр конфигов (Remnawave)"
        cat <<EOF

  $(echo -e "${C_GR}1) Узел-профиль ноды — Управление → Профили${C_0}")
  $(echo -e "${C_GR}2) XHTTP Extra (ws + xh) — клиентские шаблоны${C_0}")
  $(echo -e "${C_GR}3) X-ray JSON клиента — Подписка → Шаблоны${C_0}")
  $(echo -e "${C_GR}4) Конфигурация хоста — эталон для панели${C_0}")
  $(echo -e "${C_GR}5) Пути туннелей — полные списки (ws + xh)${C_0}")
  $(echo -e "${C_GR}0) Назад${C_0}")
EOF
        ask "Выбор" choice ""
        case "$choice" in
            1) _waf_cfg_node_profile ;;
            2) _waf_cfg_xhttp_extra ;;
            3) waf_dg_xray_json "" ;;
            4) _waf_cfg_host ;;
            5) _waf_cfg_paths ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
        echo; read -rp "$(echo -e "${C_GR}[Enter — в меню]${C_0}")" _ || return 0
    done
}

# узел-профиль ноды (Управление → Профили)
_waf_cfg_node_profile(){
    local f="${APERTURE_ETC}/node_profile.json"
    [[ -f "$f" ]] \
        || { warn "${f} не найден — сначала «Установка DDoS-Guard» (или «Сменить режим»)."; return 1; }
    echo
    echo -e "  ${C_C}Remnawave → Управление → Профили → профиль этой ноды:${C_0}"
    echo -e "  ${C_GR}вставь целиком (файл: ${f}):${C_0}"
    echo
    jq '.' "$f" 2>/dev/null || cat "$f"
    echo
    echo -e "  ${C_GR}Два инбаунда (WS :${WAF_WS_PORT} + XH :${WAF_XH_PORT}) на 127.0.0.1${C_0}"
    echo -e "  ${C_GR}с acceptProxyProtocol: клиенты приходят через HAProxy${C_0}"
    echo -e "  ${C_GR}(публичный TLS терминирует DDoS-Guard).${C_0}"
}

# XHTTP Extra для клиентских шаблонов (ws + xh)
_waf_cfg_xhttp_extra(){
    local fws="${APERTURE_ETC}/xhttp_extra_waf_ws.json"
    local fxh="${APERTURE_ETC}/xhttp_extra_waf_xh.json"
    [[ -f "$fws" && -f "$fxh" ]] \
        || { warn "extra-конфиги не найдены — сначала «Установка DDoS-Guard»."; return 1; }
    echo
    echo -e "  ${C_C}XHTTP Extra для ws-хостов (файл: ${fws}):${C_0}"
    cat "$fws"
    echo
    echo -e "  ${C_C}XHTTP Extra для xh-хостов (файл: ${fxh}):${C_0}"
    cat "$fxh"
    echo
    echo -e "  ${C_GR}Путь — первый публичный; клиент может использовать любой из 10:${C_0}"
    echo -e "  ${C_GR}HAProxy роутит по префиксу и рерайтит во внутренний путь.${C_0}"
}

# Конфигурация хоста панели — полная памятка host-settings.txt (генерится
# при установке/обновлении pin): оба транспорта, SNI/ALPN/пути, режим TLS
# (pin/pki) и Pinned Peer Cert SHA256 из сертификата edge DDG. Дополнительно
# — host-values-*.json (значения полей по-одному, удобно копировать).
_waf_cfg_host(){
    env_load 2>/dev/null || true
    local domain edge port
    domain="$(env_get DOMAIN 2>/dev/null)"
    edge="$(env_get DG_EDGE_IP 2>/dev/null)"
    port="$(env_get DG_EDGE_PORT 2>/dev/null)"; port="${port:-443}"
    if [[ -z "$domain" || -z "$edge" ]]; then
        warn "DOMAIN/edge не заданы — сначала «Установка DDoS-Guard»."
        return 1
    fi
    # памятки нет (установка до edge-модернизации) — генерим из env;
    # при повреждённом edge-cert честно откажем (обновить — «Сертификат edge DDG»)
    if [[ ! -f "${APERTURE_ETC}/host-settings.txt" ]]; then
        _waf_host_exports "$domain" "$edge" "$port" \
            "$(env_get WAF_WS_PATHS 2>/dev/null)" "$(env_get WAF_XH_PATHS 2>/dev/null)" || return 1
    fi
    echo
    echo -e "  ${C_C}Что вписать в хосты панели (файл: ${APERTURE_ETC}/host-settings.txt):${C_0}"
    echo
    cat "${APERTURE_ETC}/host-settings.txt"
    echo
    echo -e "  ${C_GR}Значения полей по-одному: host-values-ws.json / host-values-xh.json.${C_0}"
    echo -e "  ${C_GR}Pin изменился после смены серта DDG — «Сертификат edge DDG» → Обновить.${C_0}"
}

# полные списки публичных путей (ws + xh)
_waf_cfg_paths(){
    env_load 2>/dev/null || true
    local ws_paths xh_paths
    ws_paths="$(env_get WAF_WS_PATHS 2>/dev/null)"
    xh_paths="$(env_get WAF_XH_PATHS 2>/dev/null)"
    if [[ -z "$ws_paths" || -z "$xh_paths" ]]; then
        warn "Пути не заданы — сначала «Установка DDoS-Guard»."; return 1
    fi
    echo
    echo -e "  ${C_C}WebSocket-пути (любой → Host → Путь):${C_0}"
    echo "$ws_paths" | tr ' ' '\n' | nl -w3 -s') ' | sed 's/^/    /'
    echo
    echo -e "  ${C_C}XHTTP-пути (Mode packet-up):${C_0}"
    echo "$xh_paths" | tr ' ' '\n' | nl -w3 -s') ' | sed 's/^/    /'
    echo
    echo -e "  ${C_GR}HAProxy роутит по префиксу и рерайтит во внутренние /ws и /xh:${C_0}"
    echo -e "  ${C_GR}путь у клиентов можно менять без правки конфига ноды.${C_0}"
}
