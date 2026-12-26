#!/usr/bin/env bash
# stage/install.sh — разворачивает три контейнера в /opt:
#   remnanode (Xray, офиц. образ), haproxy (вход 443), caddy (заглушка).
# Берёт интерактив + серты + firewall из логики eGamesAPI, но БЕЗ их nginx и selfsteal.
# Зависит от: common.sh, envlib.sh, certs.sh, firewall.sh, mask.sh, gen.sh.

install_run(){
    step "Полная настройка CDN-ноды"
    # Лёгкие apt-зависимости (jq нужен уже при скачивании пресетов). docker
    # НЕ здесь, а в шаге 6: его тяжёлая сетевая установка (get.docker.com)
    # не должна ронять настройку ДО firewall (аудит надёжности).
    deps_check base jq

    env_init_dirs

    # ── 1. Сбор уникальных данных ноды (формулировки в стиле eGamesAPI) ──
    local domain; ask "Введите домен ноды, который указали при создании ноды в панели" domain "$(env_get DOMAIN 2>/dev/null)"
    [[ -n "$domain" ]] || die "Установка прервана пользователем."

    local panel_ip
    while true; do
        ask "Введите IP адрес панели, чтобы установить соединение между панелью и нодой" panel_ip "$(env_get PANEL_IP 2>/dev/null)"
        is_ipv4 "$panel_ip" && break
        warn "Введите корректный IP-адрес в формате X.X.X.X (например, 192.168.1.1)"
    done

    local secret
    echo -e "${C_Y}Введите Secret Key ноды, который находится в карточке редактирования ноды (вставьте содержимое и 2 раза нажмите Enter):${C_0}"
    secret=""; local line
    while IFS= read -r line; do
        if [[ -z "$line" ]]; then
            [[ -n "$secret" ]] && break
        else
            secret="${secret}${line}"
        fi
    done
    [[ -n "$secret" ]] || die "Установка прервана пользователем."
    ask_yn "Вы уверены, что Secret Key правильный?" Y || die "Установка прервана пользователем."

    local node_port="2222"
    # guard: если 2222 держит ЧУЖОЙ процесс (частый случай — панель Remnawave
    # на этом же сервере), remnanode молча не забиндится. Занято НАШЕЙ нодой —
    # норм: compose up -d пересоздаст контейнер на том же порту (идемпотентно).
    if port_busy "$node_port" && ! remnanode_owns_port "$node_port"; then
        warn "Порт ${node_port} занят ЧУЖИМ процессом (кто держит: ss -tlnp | grep :${node_port})."
        local _p
        for _p in $(seq 2223 2242); do
            port_busy "$_p" || { node_port="$_p"; break; }
        done
        warn "Сервисный порт ноды: ${node_port} — укажи ЕГО в карточке ноды в панели!"
    fi

 # ── 2. Выбор CDN-пресета(ов) ──
step "Выбор CDN"
: "${DIST_BASE:=https://raw.githubusercontent.com/ffererro/DebNode-script/main}"

# Вспомогательная функция для вывода нумерованного списка
_print_avail() {
    local i=1
    for n in "${avail[@]}"; do
        printf "  %2d) %s\n" "$i" "$n"
        ((i++)) || true
    done
}

# Разбор диапазонов (например, "1-3") и отдельных номеров
expand_numbers() {
    local input="$1"
    local -a result=()
    for token in $input; do
        if [[ "$token" == *-* ]]; then
            local start=${token%-*}
            local end=${token#*-}
            if (( start > end )); then
                warn "Диапазон $token некорректен (start > end), пропускаю."
                continue
            fi
            if (( end - start > 20 )); then
                die "Диапазон $token слишком широкий (>20). Укажите конкретные номера."
            fi
            for ((i=start; i<=end; i++)); do
                result+=("$i")
            done
        else
            result+=("$token")
        fi
    done
    printf '%s\n' "${result[@]}" | sort -n -u
}

# Получение списка доступных CDN (сначала с раздачи, потом локально)
local -a avail=()
# mktemp вместо фиксированного /tmp/aperture_VERSION.$$ (предсказуемый root-путь —
# symlink-гонка, класс BUG-11); пустой ответ = «нет на раздаче», уходим в локальный список
local verfile; verfile="$(mktemp)" || verfile="/tmp/aperture_VERSION.$$"
if curl -fsSL --max-time 15 "${DIST_BASE}/presets/VERSION" -o "$verfile" 2>/dev/null && [[ -s "$verfile" ]]; then
    while read -r name _ver; do
        [[ -z "$name" || "$name" == \#* ]] && continue
        avail+=("$name")
    done < "$verfile"
    rm -f "$verfile"
fi

if [[ ${#avail[@]} -gt 0 ]]; then
    info "Доступные CDN на сервере раздачи:"
    _print_avail
else
    warn "Не удалось получить список с раздачи (${DIST_BASE}). Беру локальные копии, если есть."
    for f in "${PRESET_DIR}"/*.json; do
        [[ -f "$f" ]] || continue
        avail+=("$(basename "$f" .json)")
    done
    if [[ ${#avail[@]} -gt 0 ]]; then
        _print_avail
    else
        die "Нет доступных CDN ни на раздаче, ни локально."
    fi
fi

# Запрос ввода
local chosen_nums_input
local default_num=1
ask "Выберите CDN для установки (номера через пробел, например 1 2 3 или 1-3)" chosen_nums_input "$default_num"

[[ -z "$chosen_nums_input" ]] && chosen_nums_input="$default_num"

# Преобразование номеров в индексы
local -a selected_indices
mapfile -t selected_indices < <(expand_numbers "$chosen_nums_input")

# Проверка и получение имён
local -a selected_names=()
local max_idx=${#avail[@]}
for idx in "${selected_indices[@]}"; do
    if [[ -z "$idx" || ! "$idx" =~ ^[0-9]+$ ]] || (( idx < 1 || idx > max_idx )); then
        die "Номер $idx вне допустимого диапазона (1..$max_idx)."
    fi
    selected_names+=("${avail[$((idx-1))]}")
done

[[ ${#selected_names[@]} -eq 0 ]] && die "Не выбран ни один CDN."

# Сохраняем строку с именами (именно так, как ожидает downstream)
local chosen
chosen="${selected_names[*]}"
info "Выбраны: $chosen"

# Скачивание выбранных пресетов (логика полностью сохранена)
mkdir -p "$PRESET_DIR"
for p in "${selected_names[@]}"; do
    info "  Скачиваю пресет ${p}…"
    if curl -fsSL --max-time 15 "${DIST_BASE}/presets/${p}.json" -o "${PRESET_DIR}/${p}.json.tmp" 2>/dev/null \
       && jq empty "${PRESET_DIR}/${p}.json.tmp" 2>/dev/null; then
        mv "${PRESET_DIR}/${p}.json.tmp" "${PRESET_DIR}/${p}.json"
        ok "  ${p} — скачан"
    else
        rm -f "${PRESET_DIR}/${p}.json.tmp"
        if [[ -f "${PRESET_DIR}/${p}.json" ]]; then
            warn "  ${p} — не скачался, использую локальную копию"
        else
            die "Пресет ${p} не удалось скачать и локальной копии нет. Проверь имя и раздачу."
        fi
    fi
done

    # ── 3. Сохраняем .env ──
    env_set DOMAIN "$domain"
    env_set PANEL_IP "$panel_ip"
    env_set NODE_PORT "$node_port"
    env_set XRAY_BASE_PORT "4443"
    env_set NODE_MODE "cdn"
    env_set ACTIVE_PRESETS "$(echo "$chosen" | xargs)"
    for p in $chosen; do env_ensure_cookie "$p" >/dev/null; done
    ok ".env сохранён (NODE_MODE=cdn)."

    # ── 4. Firewall (ДО сертов и docker: провал тяжёлой сетевой установки
    # не должен оставлять ноду без фаервола — аудит надёжности) ──
    firewall_setup "$panel_ip" "$node_port"

    # ── 5. Сертификат ──
    certs_acquire "$domain"           # выставит CERT_FC_HOST / CERT_KEY_HOST
    env_set CERT_FC "$CERT_FC_HOST"
    env_set CERT_KEY "$CERT_KEY_HOST"

    # ── 5b. AntiScanner (блок сканеров ГРЧЦ/Shodan/Censys, автообновление) ──
    if ask_yn "Настроить AntiScanner (блок сканеров с автообновлением)?" "Y"; then
        antiscanner_setup
    else
        info "Пропущено — можно включить позже: вкладка WAF и Anti-DDoS."
    fi

    # ── 6. Нода (docker-compose, офиц. образ) ──
    step "Установка контейнера ноды"
    # Тяжёлая сетевая установка docker — здесь: firewall уже настроен, её
    # провал лечится повторным запуском без потери защиты ноды.
    deps_check docker
    # В compose — SECRET_KEY ноды (сертификат, приватный ключ и CA): каталог 700
    # и файл 600 — читает только root. Контейнеру не мешает: remnanode ничего
    # не маунтит из этого каталога (только /dev/shm), compose читает root.
    mkdir -p "$NODE_DIR"; chmod 700 "$NODE_DIR"
    cat > "${NODE_DIR}/docker-compose.yml" <<EOF
x-common: &common
  ulimits:
    nofile: { soft: 1048576, hard: 1048576 }
  restart: always
x-logging: &logging
  logging:
    driver: json-file
    options: { max-size: 100m, max-file: 5 }

services:
  remnanode:
    image: remnawave/node:latest
    container_name: remnanode
    hostname: remnanode
    <<: [*common, *logging]
    network_mode: host
    cap_add: [ NET_ADMIN ]
    environment:
      - NODE_PORT=${node_port}
      - SECRET_KEY=${secret}
    volumes:
      - /dev/shm:/dev/shm:rw
EOF
    chmod 600 "${NODE_DIR}/docker-compose.yml"
    ok "docker-compose ноды записан."

    # ── 7. Маскировка (StreamHub) + Caddy + HAProxy конфиги ──
    mask_run                          # готовит /var/www/html (видео+index)
    gen_all                           # генерит node_profile + xhttp_extra + haproxy.cfg + Caddyfile

    # ── 8. Контейнеры HAProxy + Caddy ──
    _install_caddy_container
    _install_haproxy_container

    # ── 9. Подъём ──
    step "Запуск контейнеров"
    # Сначала pull с ретраями: обрыв к registry (РФ → Docker Hub) раньше валил
    # установку в самом конце пути. up -d на уже скачанных слоях сетевой фазы
    # почти не имеет, поэтому ретраим именно pull.
    _compose_pull "$NODE_DIR"    "нода (remnanode)" \
        || die "Не удалось скачать образы ноды — проверь сеть к Docker Hub и перезапусти установку (идемпотентна)."
    _compose_pull "$CADDY_DIR"   "Caddy" \
        || die "Не удалось скачать образ Caddy — проверь сеть и перезапусти установку."
    _compose_pull "$HAPROXY_DIR" "HAProxy" \
        || die "Не удалось скачать образ HAProxy — проверь сеть и перезапусти установку."
    ( cd "$NODE_DIR"    && docker compose up -d ) || die "Не удалось поднять ноду."
    ( cd "$CADDY_DIR"   && docker compose up -d ) || die "Не удалось поднять Caddy."
    ( cd "$HAPROXY_DIR" && docker compose up -d ) || die "Не удалось поднять HAProxy."

    # КРИТИЧНО: если контейнеры УЖЕ работали, docker compose up -d НЕ пересоздаёт их
    # (compose-файл не менялся), и свежесгенерённые Caddyfile/haproxy.cfg НЕ применяются —
    # контейнеры продолжают крутить старый конфиг из памяти. Поэтому принудительно
    # перечитываем конфиги на живых контейнерах. rc каждой попытки проверяем:
    # провал — warn (раньше «Caddy перезапущен» печатался при любом rc).
    local cfg_stale=0
    if docker ps --format '{{.Names}}' | grep -q '^caddy$'; then
        docker exec caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1 \
            && ok "Caddy перечитал свежий конфиг." \
            || { ( cd "$CADDY_DIR" && docker compose restart ) >/dev/null 2>&1 \
                 && ok "Caddy перезапущен." \
                 || { cfg_stale=1; warn "Caddy не перечитал и не перезапустился — заглушка на СТАРОМ Caddyfile (docker logs caddy)."; } }
    fi
    if docker ps --format '{{.Names}}' | grep -q '^haproxy$'; then
        # HAProxy читает конфиг только при старте — нужен restart (SIGHUP не перечитывает файл в этом образе)
        ( cd "$HAPROXY_DIR" && docker compose restart ) >/dev/null 2>&1 \
            && ok "HAProxy перезапущен со свежим конфигом." \
            || { docker restart haproxy >/dev/null 2>&1 \
                 || { cfg_stale=1; warn "HAProxy не перезапущен — вход :443 на СТАРОМ haproxy.cfg (docker logs haproxy)."; } }
    fi
    (( cfg_stale )) && warn "Контейнеры запущены, но НЕ все конфиги применены — смотри предупреждения выше." \
        || ok "Все контейнеры запущены и применили свежие конфиги."

    echo
    ok "Готово! Дальше:"
    echo -e "  1. Вставь ${C_C}node_profile.json${C_0} в панель (Ноды → Конфигурация)."
    echo -e "  2. Вставь ${C_C}xhttp_extra_<cdn>.json${C_0} в Host (пункт меню 5 покажет)."
    echo -e "  3. На стороне CDN задай куку клиенту (см. пункт 5)."
}

_install_caddy_container(){
    mkdir -p "$CADDY_DIR"
    cat > "${CADDY_DIR}/docker-compose.yml" <<EOF
services:
  caddy:
    image: caddy:2-alpine
    container_name: caddy
    restart: always
    network_mode: host
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ${WEBROOT}:${WEBROOT}:ro
    logging:
      driver: json-file
      options: { max-size: 50m, max-file: 3 }
EOF
    ok "Caddy-контейнер сконфигурирован."
}

# Предварительный pull образов с ретраями (аудит надёжности): обрыв сети к
# registry — типовая причина падения установки в конце пути; повтор тянет
# только недостающие слои, поэтому 3 попытки с паузой. Ошибка последней
# попытки показывается на экран целиком, а не глушится.
_compose_pull(){ # <dir> <метка> ; rc=0 — образы скачаны
    local dir="$1" label="$2" attempt rc=1
    local log="${TMPDIR:-/tmp}/aperture-compose-pull.$$.log"
    for attempt in 1 2 3; do
        if ( cd "$dir" && docker compose pull ) >"$log" 2>&1; then
            rc=0; break
        fi
        (( attempt < 3 )) && { warn "${label}: pull попытка ${attempt}/3 не удалась — повтор через 10 сек."; sleep 10; }
    done
    if [[ $rc -ne 0 ]]; then
        err "${label}: не удалось скачать образы. Вывод последней попытки:"
        tail -n 15 "$log" >&2 || true
    fi
    rm -f "$log"
    return "$rc"
}

_install_haproxy_container(){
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
      # бан-лист (работает в любом режиме; правится из «Защита ноды»).
      # Файл должен существовать ДО старта — иначе compose создаёт КАТАЛОГ.
      - ./banned_ips.lst:/etc/haproxy/banned_ips.lst:ro
    logging:
      driver: json-file
      options: { max-size: 50m, max-file: 3 }
EOF
    ok "HAProxy-контейнер сконфигурирован."
}
