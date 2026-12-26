#!/usr/bin/env bash
# stage/psiphon.sh — «Psiphon Gemini Fix»: egress-туннель Psiphon на ноде,
# чтобы Gemini/Google-AI ходили через выход в «белой» стране, остальной
# трафик — напрямую (по гайду «Как починить Gemini на любом сервере»).
#
# Ставит сторонний vps-psiphon (github.com/Chara-Freedom/vps-psiphon):
# контейнер Psiphon + systemd + watchdog (сам ротирует сгоревшие выходы),
# SOCKS5 публикуется на шлюзе docker0 (обычно 172.17.0.1) — контейнер ноды
# достаёт его как адрес хоста. В конце печатаем готовые блоки для конфига
# ноды в панели Remnawave: outbound «psiphon-out» + routing-правило на
# Gemini-домены.
#
# Интерактив: после выбора пункта сам определяет страну сервера и спрашивает
# «Region(<CC>):» — Enter = определённый регион (если он egress-регион
# Psiphon, иначе auto); две буквы в любом регистре = явный выбор.
#
# Зависит от common.sh (step/info/ok/warn/err, ask_yn, цвета).
# Собственного env не ведёт: всё состояние — у апстрима (/etc/default/vps-psiphon),
# оттуда же после установки берём фактические BIND/порт для конфига панели.
#
# Если апстрим-инсталлер падает («the tunnel never started») — у него две слепоты:
# wait-loop считает провалом ПЕРВЫЙ вылет контейнера (хотя Restart=always поднял
# бы его снова), а docker run --rm глотает вывод падения (--rm удаляет логи вместе
# с контейнером). psiphon_rescue достаёт правду прогоном контейнера руками и
# доводит установку до конца, если клиент жив.

PSIPHON_INSTALL_URL="https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh"
PSIPHON_ENV_FILE="/etc/default/vps-psiphon"     # пишет апстрим; источник BIND/порта
PSIPHON_BIND_DEF="172.17.0.1"                   # шлюз docker0 (дефолт апстрима)
PSIPHON_PORT_DEF="1080"

# Egress-регионы Psiphon (синхронно с usage апстрим-инсталлера). RU тут нет
# и не будет: Psiphon не даёт выходов в РФ, а Google в РФ сервис не отдаёт —
# на RU-сервере регион автоматически уходит в auto (deny-list апстрима не
# даст выходу вернуться в РФ).
PSIPHON_REGIONS="AT AU BE BR CA CH CZ DE DK ES FR GB ID IE IN IT JP NL NO PL RS SE SG US"

# Gemini-домены для routing-правила (гайд, шаг 4)
PSIPHON_GEMINI_DOMAINS=(
    "domain:gemini.google.com"
    "domain:generativelanguage.googleapis.com"
    "domain:ai.google.dev"
    "domain:aistudio.google.com"
    "domain:alkalimakersuite-pa.clients6.google.com"
    "geosite:google-deepmind"
)

# ── чистые функции (покрыты tests/13_psiphon.test.sh) ─────────────────

# psiphon_region_ok <CC> — код является egress-регионом Psiphon?
psiphon_region_ok(){
    local cc="${1^^}"
    [[ "$cc" =~ ^[A-Z]{2}$ ]] || return 1
    [[ " $PSIPHON_REGIONS " == *" $cc "* ]]
}

# psiphon_detect_region — страна сервера. Те же зонды, что у апстрима для
# DEVICE_REGION (ipinfo → country.is → ifconfig.co), -4 — чтоб страна
# соответствовала адресу, с которого реально уходит трафик. Пусто = мимо.
psiphon_detect_region(){
    local det="" probe
    for probe in https://ipinfo.io/country https://api.country.is https://ifconfig.co/country-iso; do
        det="$(curl -4 -fsS --max-time 8 "$probe" 2>/dev/null | grep -oE '\b[A-Z]{2}\b' | head -1 || true)"
        [[ -n "$det" ]] && break
    done
    printf '%s' "$det"
}

# psiphon_region_prompt <shown> — строка промпта «Region(<CC>):» (цвет).
# Отдельная функция: read -p рисует промпт только на терминале, а текст
# должен быть проверяемым в песочнице.
psiphon_region_prompt(){
    printf '%s' "$(echo -e "${C_G}[?]${C_0} ${C_Y}Region(${1}):${C_0} ")"
}

# psiphon_read_region <detected> — интерактивный выбор региона (stdin → stdout).
#   Region(<CC>):   Enter → детект, если он валиден, иначе auto
#   две буквы (любой регистр) → явный регион; неверный код → список и переспрос
#   «auto» → авто-режим. Печатает выбранный код; пустая строка = auto.
psiphon_read_region(){
    local detected="${1:-}" shown ans
    local def=""        # эффективный регион по Enter ("" = auto)
    shown="${detected:-auto}"
    if [[ -n "$detected" ]] && psiphon_region_ok "$detected"; then
        def="$detected"
    elif [[ "$shown" != "auto" ]]; then
        warn "$shown не является egress-регионом Psiphon — Enter даст auto (быстрейший выход)"
    fi
    while true; do
        read -rp "$(psiphon_region_prompt "$shown")" ans \
            || { printf '%s' "$def"; return 0; }   # EOF = как Enter
        ans="${ans^^}"; ans="${ans//[[:space:]]/}"
        [[ -z "$ans" ]] && { printf '%s' "$def"; return 0; }
        [[ "$ans" == "AUTO" ]] && return 0
        psiphon_region_ok "$ans" && { printf '%s' "$ans"; return 0; }
        warn "«$ans» — не egress-регион Psiphon. Доступные: ${PSIPHON_REGIONS}"
    done
}

# psiphon_env_value <key> [default] — значение из env-файла апстрима
psiphon_env_value(){
    local key="$1" def="${2:-}" v
    [[ -r "$PSIPHON_ENV_FILE" ]] || { printf '%s' "$def"; return 0; }
    v="$(sed -n "s/^${key}=//p" "$PSIPHON_ENV_FILE" | head -1)"
    printf '%s' "${v:-$def}"
}

# psiphon_env_dump — параметры запуска контейнера из env-файла апстрима, по
# одному в строке: BIND SOCKS_PORT HTTP_PORT PUBLISH_HTTP CONF_DIR IMAGE
# DEVICE_REGION EGRESS_REGION. Пустая строка региона = auto (легитимное
# значение, поэтому только построчный дамп, не пробельная склейка).
# ВНИМАНИЕ: psiphon_env_value печатает без \n (для $(…)), здесь \n ставим сами.
psiphon_env_dump(){
    printf '%s\n' "$(psiphon_env_value BIND "$PSIPHON_BIND_DEF")"
    printf '%s\n' "$(psiphon_env_value SOCKS_PORT "$PSIPHON_PORT_DEF")"
    printf '%s\n' "$(psiphon_env_value HTTP_PORT "8080")"
    printf '%s\n' "$(psiphon_env_value PUBLISH_HTTP "1")"
    printf '%s\n' "$(psiphon_env_value CONF_DIR "/opt/vps-psiphon/config")"
    printf '%s\n' "$(psiphon_env_value IMAGE "swarupsengupta2007/psiphon:latest")"
    printf '%s\n' "$(psiphon_env_value DEVICE_REGION "US")"
    printf '%s\n' "$(psiphon_env_value EGRESS_REGION "")"
}

# psiphon_probe_args <bind> <socks> <http> <pub> <conf> <image> <dev> <egr>
# Аргументы docker run для диагностического прогона — по одному на строку:
# readarray собирает из них массив без потери пустых значений (EGRESS_REGION=).
# Повторяет запуск лаунчера апстрима (те же -p/-e/-v), но вывод читаем сами.
psiphon_probe_args(){
    local bind="$1" socks="$2" http="$3" pub="$4" conf="$5" image="$6" dev="$7" egr="$8"
    printf '%s\n' --rm --name psiphon-probe
    printf '%s\n' -p "${bind}:${socks}:${socks}"
    [[ "$pub" == "1" ]] && printf '%s\n' -p "${bind}:${http}:${http}"
    printf '%s\n' -e PUID=1000 -e PGID=1000 \
                    -e "SOCKS_PORT=${socks}" -e "HTTP_PORT=${http}" \
                    -e "DEVICE_REGION=${dev}" -e "EGRESS_REGION=${egr}"
    printf '%s\n' -v "${conf}:/config" "$image"
}

# psiphon_probe_ok <вывод-контейнера> — клиент поднял туннель?
# Строка лога живого образа проверена локально (digest 26bb3123…):
# {"noticeType":"Tunnels","data":{"count":1}}
psiphon_probe_ok(){
    [[ -n "$1" ]] && grep -q '"noticeType":"Tunnels"' <<<"$1"
}

# psiphon_outbound_json <bind> <port> — outbound для конфига ноды (чистый JSON)
psiphon_outbound_json(){
    local bind="${1:-$PSIPHON_BIND_DEF}" port="${2:-$PSIPHON_PORT_DEF}"
    cat <<EOF
{
  "tag": "psiphon-out",
  "protocol": "socks",
  "settings": {
    "address": "${bind}",
    "port": ${port}
  }
}
EOF
}

# psiphon_rule_json — routing-правило на Gemini-домены (чистый JSON)
psiphon_rule_json(){
    local d first=1
    printf '{\n  "type": "field",\n  "domain": [\n'
    for d in "${PSIPHON_GEMINI_DOMAINS[@]}"; do
        if (( first )); then printf '    "%s"' "$d"; first=0
        else printf ',\n    "%s"' "$d"; fi
    done
    printf '\n  ],\n  "outboundTag": "psiphon-out"\n}\n'
}

# psiphon_show_config <bind> <port> — финальные блоки для панели Remnawave
psiphon_show_config(){
    local bind="${1:-$PSIPHON_BIND_DEF}" port="${2:-$PSIPHON_PORT_DEF}"
    step "Конфиг для Remnawave — вставить в конфиг ноды в панели"
    info "Gemini-домены ноды пойдут через Psiphon-выход, остальной трафик — напрямую"
    echo -e "\n${C_C}── outbound (добавить в outbounds): ──${C_0}"
    psiphon_outbound_json "$bind" "$port"
    echo -e "\n${C_C}── правило роутинга (добавить в routing.rules): ──${C_0}"
    psiphon_rule_json
    echo -e "\n${C_GR}address = шлюз docker0 этой ноды: контейнеры xray достают его как хост;${C_0}"
    echo -e "${C_GR}фактические значения — из /etc/default/vps-psiphon (могут отличаться от гайда)${C_0}"
}

# ═══════════════ ПСИФОН ГЕМИНИ ФИКС (пункт 14 меню) ═══════════════

# psiphon_rescue — диагностика и доводка после падения апстрим-инсталлера.
# Код возврата: 0 = туннель работает (установка доведена), 1 = причина
# показана в выводе выше. Контейнер для прогона запускаем с теми же -p/-e/-v,
# что и лаунчер апстрима (env-файл он пишет даже при неудачной установке).
psiphon_rescue(){
    step "Диагностика и самолечение"
    [[ -r "$PSIPHON_ENV_FILE" ]] || {
        err "env апстрима ($PSIPHON_ENV_FILE) не написан — смотри journalctl -u vps-psiphon вручную."
        return 1
    }
    command -v docker >/dev/null 2>&1 || { err "docker недоступен."; return 1; }

    local -a v a
    readarray -t v < <(psiphon_env_dump)
    local bind="${v[0]}" socks="${v[1]}" http="${v[2]}" pub="${v[3]}" \
          conf="${v[4]}" image="${v[5]}" dev="${v[6]}" egr="${v[7]}"
    local ct; ct="$(psiphon_env_value NAME vps-psiphon)"

    # журнал — полными строками: grep апстрима (error|failed|…) на живой
    # FI-ноде не показал ничего, кроме сообщения systemd о самом факте провала
    info "журнал vps-psiphon.service (последние 25 строк):"
    journalctl -u vps-psiphon.service -n 25 --no-pager 2>/dev/null | sed 's/^/    /'

    info "прогон контейнера напрямую (до 55 c) — вывод апстрим терял (--rm)…"
    local out
    readarray -t a < <(psiphon_probe_args "$bind" "$socks" "$http" "$pub" \
                                        "$conf" "$image" "$dev" "$egr")
    out="$(timeout 55 docker run "${a[@]}" 2>&1 || true)"

    if psiphon_probe_ok "$out"; then
        ok "psiphon-клиент жив: туннель поднимается — у апстрима сорвался первый дайл."
    else
        err "туннель не поднялся и в ручном прогоне. Вывод psiphon-клиента:"
        tail -25 <<<"$out" 2>/dev/null | sed 's/^/    /'
        echo -e "  ${C_GR}адрес docker0 и занятые порты:${C_0}"
        ip -4 -o addr show docker0 2>/dev/null | sed 's/^/    /' || echo "    docker0 не найден"
        ss -tlnp 2>/dev/null | grep -E ":(${socks}|${http})\b" | sed 's/^/    /' \
            || echo "    порты ${socks}/${http} свободны"
        warn "частые причины: сеть ноды не пускает к серверам Psiphon; конфликт"
        warn "портов; устаревший образ. После правки повтори пункт меню."
        return 1
    fi

    # апстрим остановил сервис при «провале» — поднимаем и ждём туннель:
    # единственный вылет контейнера не приговор, Restart=always пробует снова
    systemctl reset-failed vps-psiphon.service >/dev/null 2>&1 || true
    systemctl start vps-psiphon.service \
        || { err "vps-psiphon.service не стартует — журнал выше."; return 1; }
    info "жду туннель (до 90 c)…"
    local i up=0
    for i in $(seq 1 30); do
        if docker logs "$ct" 2>/dev/null | grep -q '"noticeType":"Tunnels"'; then
            up=1; break
        fi
        sleep 3
    done
    if (( up )); then
        ok "туннель поднялся — установка доведена до конца."
        return 0
    fi
    err "туннель не поднялся за 90 c; сервис останавливаю, чтобы не долбил."
    journalctl -u vps-psiphon.service -n 15 --no-pager 2>/dev/null | sed 's/^/    /'
    systemctl stop vps-psiphon.service >/dev/null 2>&1 || true
    return 1
}

psiphon_run(){
    step "Psiphon Gemini Fix"
    echo -e "  ${C_GR}что это:${C_0}     egress-туннель Psiphon на ноде — Gemini/Google-AI"
    echo -e "             получают выход в «белой» стране, остальное — напрямую."
    echo -e "  ${C_GR}репозиторий:${C_0} github.com/Chara-Freedom/vps-psiphon"
    echo -e "  ${C_GR}ставит:${C_0}     контейнер + systemd + watchdog (ротация сгоревших"
    echo -e "             выходов), SOCKS5 на шлюзе docker0."
    if [[ -r "$PSIPHON_ENV_FILE" ]]; then
        echo -e "  ${C_GR}уже стоит:${C_0}  повторный запуск = переустановка поверх (порты сохраняются)"
    fi

    # ── регион: детект сервера → интерактив ──
    info "Определяю страну сервера…"
    local detected; detected="$(psiphon_detect_region)"
    if [[ -n "$detected" ]]; then
        info "Регион сервера: ${detected}"
    else
        warn "Регион не определился — Enter даст auto"
    fi

    local region; region="$(psiphon_read_region "$detected")"
    echo -e "\n  ${C_GR}egress-регион:${C_0} ${C_Y}${region:-auto}${C_0}"
    echo
    ask_yn "Установить?" Y || {
        # отказ: если уже установлено — всё равно отдать конфиг панели
        if [[ -r "$PSIPHON_ENV_FILE" ]]; then
            info "Уже установлено. Управление: vps-psiphon status"
            psiphon_show_config "$(psiphon_env_value BIND "$PSIPHON_BIND_DEF")" \
                                 "$(psiphon_env_value SOCKS_PORT "$PSIPHON_PORT_DEF")"
        else
            info "Отменено."
        fi
        return 0
    }

    # ── установка (апстрим; качаем во временный файл — stdin остаётся чистым,
    # сам инсталлер интерактива не читает) ──
    local tmp rc=0
    tmp="$(mktemp /tmp/aperture-psiphon.XXXXXX)"
    info "Загружаю установщик vps-psiphon…"
    curl -fsSL --max-time 60 "$PSIPHON_INSTALL_URL" -o "$tmp" || {
        rm -f "$tmp"
        err "Не удалось скачать установщик: ${PSIPHON_INSTALL_URL}"
        return 1
    }
    info "Запускаю установку (вывод апстрима ниже)…"
    # из гарантированно живого каталога: bash, стартующий в удалённом CWD
    # (наследован от терминала, откуда пущен активатор), печатает
    # shell-init/getcwd-шум — виден на живой установке
    rc=0
    (
        cd / || exit 1
        if [[ -n "$region" ]]; then bash "$tmp" --region "$region"
        else bash "$tmp"; fi
    ) || rc=$?
    rm -f "$tmp"
    if (( rc != 0 )); then
        warn "Установщик упал (код ${rc}); вывод падения он глотает (--rm)."
        if psiphon_rescue; then
            ok "Psiphon доведён до рабочего состояния самолечением."
        else
            err "Причина — в диагностике выше. После правки повтори пункт меню."
            return 1
        fi
    fi

    # ── фактические адрес/порт — из env, который написал апстрим ──
    local bind port
    bind="$(psiphon_env_value BIND "$PSIPHON_BIND_DEF")"
    port="$(psiphon_env_value SOCKS_PORT "$PSIPHON_PORT_DEF")"

    # ── живая проверка туннеля (шаг 5 гайда) ──
    step "Проверка туннеля"
    local code
    code="$(curl -s -o /dev/null --max-time 25 --socks5-hostname "${bind}:${port}" \
            -w '%{http_code}' -I https://gemini.google.com 2>/dev/null || echo 000)"
    if [[ "$code" != "000" ]]; then
        ok "SOCKS ${bind}:${port} живой: gemini.google.com ответил HTTP ${code}"
    else
        warn "Сквозь ${bind}:${port} пока нет ответа (туннель ещё поднимается)."
        info "Перепроверь позже: vps-psiphon status"
    fi

    # ── конфиг для панели ──
    psiphon_show_config "$bind" "$port"

    step "Управление"
    echo -e "  ${C_GR}статус:${C_0}   vps-psiphon status"
    echo -e "  ${C_GR}выход:${C_0}    vps-psiphon rotate / region <CC>|auto"
    echo -e "  ${C_GR}скорость:${C_0} vps-psiphon speed"
    echo -e "  ${C_GR}логи:${C_0}     vps-psiphon logs / watchdog"
    echo -e "  ${C_GR}снос:${C_0}     vps-psiphon uninstall"
    ok "Psiphon Gemini Fix готов — вставь блоки выше в конфиг ноды в панели."
}
