#!/usr/bin/env bash
# stage/automation.sh — Меню «Автоматизации CDN».
# Яндекс CDN: TUI на ноде + async Python-сервер (194.154.25.165, nginx /ya/).
# Код автоматизации юзеру НЕ отдаётся: все запросы к Яндексу/Cloudflare
# выполняет сервер через прокси, поднятый прямо на ноде клиента, поэтому
# Яндекс видит IP ноды, а не IP сервера. Несколько нод настраиваются
# параллельно — каждая через свой прокси.
#
# Beeline — DEPRECATED (сервис api.fitness-class.top выведен из эксплуатации):
# пункт в меню неактивен.
#
# Отдельный конфиг ноды: /opt/panel-configs/yandex.env (600, секреты в base64)
#   YA_API_BASE      — база API сервера (https://script.yaroslav8133.ru:2053/ya)
#   YA_CDN_CNAME / YA_ORIGIN_IP / YA_ORIGIN_SNI — параметры CDN
#   YA_MODE          — key | cookies (способ авторизации в Яндексе)
#   YA_AUTHKEY       — authorized_key JSON (base64)
#   YA_COOKIES       — куки консоли Яндекса (base64)
#   YA_SA_NAME       — имя service account для режима cookies
#   YA_CF_TOKEN / YA_CF_ZONE — Cloudflare: авто-DNS
#   YA_SESSION_ID    — текущая сессия на сервере
#   YA_LAST_STATUS / YA_PROVIDER_CNAME / YA_UPDATE — последнее состояние
#   YA_PROXY_PORT / YA_PROXY_USER / YA_PROXY_PASS — прокси-нода (tinyproxy)
#   YA_KEEP_PROXY    — 1: прокси остаётся работать после автоматизации
#
# Зависит от common.sh (цвета, логгеры, ask/ask_yn) и envlib.sh (env_get DOMAIN).

YA_ENV="${YA_ENV:-${APERTURE_ETC:-/opt/panel-configs}/yandex.env}"
YA_API_DEFAULT="https://script.yaroslav8133.ru:2053/ya"
YA_PROXY_UNIT="aperture-proxy.service"
YA_PROXY_UNIT_FILE="${YA_PROXY_UNIT_FILE:-/etc/systemd/system/${YA_PROXY_UNIT}}"
YA_PROXY_CONF="${YA_PROXY_CONF:-/etc/aperture-proxy/tinyproxy.conf}"
YA_PROXY_DIR="${YA_PROXY_DIR:-/etc/aperture-proxy}"

# ─────────────────────────── env helpers ───────────────────────────
ya_env_set(){
    local key="$1" val="$2"
    # формат файла построчный: перевод строки в значении рвёт файл (хвост
    # значения становится чужими строками) — отказ, как в env_set (envlib.sh)
    if [[ "$val" == *$'\n'* || "$val" == *$'\r'* ]]; then
        warn "ya_env_set ${key}: значение с переводом строки не поддерживается — не записано."
        return 1
    fi
    mkdir -p "$(dirname "$YA_ENV")"; touch "$YA_ENV"; chmod 600 "$YA_ENV"
    local esc="${val//\\/\\\\}"; esc="${esc//\"/\\\"}"
    local tmp="${YA_ENV}.tmp.$$"
    grep -vE "^${key}=" "$YA_ENV" 2>/dev/null > "$tmp" || true
    printf '%s="%s"\n' "$key" "$esc" >> "$tmp"
    mv -f "$tmp" "$YA_ENV"; chmod 600 "$YA_ENV"
}
ya_env_get(){
    local key="$1"; [[ -f "$YA_ENV" ]] || return 1
    local line; line="$(grep -E "^${key}=" "$YA_ENV" 2>/dev/null | tail -1)" || return 1
    [[ -n "$line" ]] || return 1
    local v="${line#*=}"; v="${v%\"}"; v="${v#\"}"
    # разэкранирование (ya_env_set пишет \" и \\)
    v="${v//\\\"/\"}"; v="${v//\\\\/\\}"
    printf '%s' "$v"
}
ya_env_del(){
    local key="$1"
    [[ -f "$YA_ENV" ]] || return 0
    local tmp="${YA_ENV}.tmp.$$"
    grep -vE "^${key}=" "$YA_ENV" 2>/dev/null > "$tmp" || true
    mv -f "$tmp" "$YA_ENV"; chmod 600 "$YA_ENV"
}
ya_api_base(){ local b; b="$(ya_env_get YA_API_BASE)"; [[ -n "$b" ]] && printf '%s' "$b" || printf '%s' "$YA_API_DEFAULT"; }
ya_mask(){ local k="$1" n=${#1}; if (( n<=8 )); then printf '****'; else printf '%s…%s' "${k:0:4}" "${k: -4}"; fi; }
ya_origin(){ env_load 2>/dev/null || true; printf '%s' "$(env_get DOMAIN 2>/dev/null)"; }

# IP сервера автоматизаций — из хоста API-базы (для UFW-правила прокси).
# Не резолвится — пусто (rc 1): запасной хардкод адреса убран 02.12.2026 —
# реальным адресам инфраструктуры в репозитории не место, а при отказе DNS
# он всё равно не спасал (без DNS TUI не доходит до сервера)
ya_server_ip(){
    local host ip
    host="$(printf '%s' "$(ya_api_base)" | sed -E 's|^[a-z]+://([^/:]+).*|\1|')"
    ip="$(getent hosts "$host" 2>/dev/null | awk '{print $1; exit}')"
    [[ -n "$ip" ]] && printf '%s' "$ip"
}

# ─────────────────────────── HTTP к серверу ───────────────────────────
# GET $1=path → YA_CODE / YA_BODY
ya_get(){
    local path="$1" resp
    resp="$(curl -sS -m 30 -w $'\n%{http_code}' "$(ya_api_base)${path}" 2>/dev/null)" \
        || { YA_CODE=000; YA_BODY=""; return 1; }
    YA_CODE="${resp##*$'\n'}"; YA_BODY="${resp%$'\n'*}"; return 0
}
# POST $1=path $2=json-body → YA_CODE / YA_BODY
# тело — через stdin: в argv оно видно локальным пользователям в ps (до 60 с),
# а там ключ Яндекса, куки, CF-токен и пароль прокси
ya_post(){
    local path="$1" body="$2" resp
    resp="$(printf '%s' "$body" | curl -sS -m 60 -w $'\n%{http_code}' -X POST "$(ya_api_base)${path}" \
        -H 'Content-Type: application/json' --data-binary @- 2>/dev/null)" \
        || { YA_CODE=000; YA_BODY=""; return 1; }
    YA_CODE="${resp##*$'\n'}"; YA_BODY="${resp%$'\n'*}"; return 0
}
# читабельный текст ошибки из detail.{code,message}
ya_show_error(){
    local body="$1" code="$2" ecode emsg
    if command -v jq >/dev/null 2>&1; then
        ecode="$(printf '%s' "$body" | jq -r '.detail.code // empty' 2>/dev/null)"
        emsg="$(printf '%s' "$body" | jq -r '.detail.message // empty' 2>/dev/null)"
    fi
    case "$ecode" in
        proxy_unreachable)  warn "Прокси ноды недоступен для сервера. Проверь пункт «Прокси»." ;;
        proxy_ip_mismatch)  warn "IP прокси не совпадает с IP ноды. Прокси должен работать на этой же ноде." ;;
        invalid_session_input) warn "Некорректные данные запроса." ;;
        too_many_sessions)  warn "Сервер занят, повтори позже." ;;
        # сервер ограничил число одновременных проверок прокси или проверка
        # этой ноды уже идёт (двойной Enter): подождать, не перезапускать мастера
        proxy_check_busy)  warn "Сервер занят проверками прокси. Повтори через минуту." ;;
        # сервер не получил корректный X-Real-IP от своего nginx: на ноде
        # лечится только сообщением владельцу сервера автоматизаций
        invalid_client_ip) warn "Сервер не смог определить IP ноды (X-Real-IP). Это настройка nginx на сервере автоматизаций — сообщи владельцу." ;;
        session_not_found)  warn "Сессия не найдена (истекла). Запусти настройку занову." ;;
        *)
            case "$code" in
                404) warn "Сессия не найдена." ;;
                429) warn "Сервер занят. Повтори позже." ;;
                000) warn "Нет соединения с сервером автоматизаций." ;;
                *)   warn "Сервер вернул HTTP ${code}." ;;
            esac ;;
    esac
    # текст сервера — внешние данные: без echo -e (интерпретирует escape-последовательности)
    [[ -n "$emsg" && "$emsg" != "null" ]] && printf '  %b%s%b\n' "$C_GR" "$emsg" "$C_0"
}

# ─────────────────────────── прокси ноды (tinyproxy) ───────────────────────────
# Простейший HTTP-прокси на высоком порту для egress-IP ноды: сервер
# автоматизаций ходит в Яндекс через него. systemd-юнит: есть — просто
# включаем; нет — ставим tinyproxy и генерим конфиг.
ya_rand_pass(){ tr -dc 'a-zA-Z0-9' < /dev/urandom | head -c 24; }
ya_rand_port(){
    local port
    while :; do
        port=$(( 30000 + RANDOM % 31000 ))
        ss -ltn "( sport = :$port )" 2>/dev/null | grep -q ":${port} " || { printf '%s' "$port"; return; }
    done
}
# конфиг tinyproxy (порт/логин/пароль/IP сервера автоматизаций в аргументах)
ya_proxy_conf(){
    local port="$1" user="$2" pass="$3" server_ip="${4:-$(ya_server_ip)}"
    cat <<EOF
# APERTURE: egress-прокси для сервера автоматизаций Яндекс CDN.
# Доступ: только IP сервера (UFW + Allow) + BasicAuth. Сгенерировано автоматически.
User nobody
Group nogroup
Port ${port}
Listen 0.0.0.0
Timeout 600
DefaultErrorFile "/usr/share/tinyproxy/default.html"
LogFile "/var/log/tinyproxy/aperture.log"
LogLevel Info
PidFile "/run/tinyproxy-aperture.pid"
MaxClients 20
Allow 127.0.0.1
# сервер автоматизаций ходит в Яндекс через этот прокси: без его IP в ACL
# tinyproxy отвечал 403 даже там, где UFW порт открывал (дефект с a4fa929)
Allow ${server_ip}
BasicAuth ${user} ${pass}
ViaProxyName "tinyproxy"
DisableViaHeader Yes
ConnectPort 443
ConnectPort 80
EOF
}
# systemd-юнит; путь к tinyproxy определяется при генерации (в Debian 12+
# бинарь живёт в /usr/bin, жёсткий /usr/sbin даёт 203/EXEC). Ищем только
# исполнимый файл (command -v матчит и shell-функции). -d обязателен:
# без него tinyproxy демонизируется, systemd считает сервис умершим и убивает
# его (Type=simple + KillMode=control-group).
ya_proxy_unit(){
    local bin=""
    local p
    for p in "$(command -v tinyproxy 2>/dev/null)" /usr/bin/tinyproxy /usr/sbin/tinyproxy; do
        [[ -x "$p" ]] && { bin="$p"; break; }
    done
    [[ -z "$bin" ]] && bin="/usr/sbin/tinyproxy"
    cat <<EOF
[Unit]
Description=APERTURE egress-proxy for Yandex CDN automation
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${bin} -d -c ${YA_PROXY_CONF}
Restart=always
RestartSec=3
# изолируруем от остальной системы насколько можно
NoNewPrivileges=yes
ProtectSystem=full
ReadWritePaths=/var/log/tinyproxy /run

[Install]
WantedBy=multi-user.target
EOF
}
# UFW: пустим сервер автоматизаций на порт прокси
ya_proxy_ufw(){
    local port="$1" ip
    ip="$(ya_server_ip)"
    ufw allow from "$ip" to any port "$port" proto tcp >/dev/null 2>&1 || \
        warn "Не удалось добавить правило UFW (порт ${port}). Добавь вручную."
}
# проверить/поднять прокси; порт-креды хранит yandex.env
ya_proxy_ensure(){
    local port user pass unit_exists srv_ip
    port="$(ya_env_get YA_PROXY_PORT)"
    user="$(ya_env_get YA_PROXY_USER)"
    pass="$(ya_env_get YA_PROXY_PASS)"
    srv_ip="$(ya_server_ip)"
    # без адреса сервера прокси настраивать нечего: Allow пустым не бывает
    [[ -n "$srv_ip" ]] || { warn "Не удалось определить IP сервера автоматизаций (DNS) — проверь резолвер ноды и повтори."; return 1; }
    unit_exists="no"
    [[ -f "$YA_PROXY_UNIT_FILE" ]] && unit_exists="yes"
    command -v systemctl >/dev/null 2>&1 || { warn "systemd не найден — прокси недоступен."; return 1; }

    if [[ "$unit_exists" == "yes" ]]; then
        # юнит уже есть: просто включаем (по задумке — не пересоздавать)
        if [[ -z "$port" || -z "$user" || -z "$pass" ]]; then
            warn "Юнит прокси есть, но креды потеряны — регенерирую конфиг."
            port="$(ya_rand_port)"; user="aperture$(printf '%s' $RANDOM)"; pass="$(ya_rand_pass)"
            printf '%s' "$(ya_proxy_conf "$port" "$user" "$pass" "$srv_ip")" > "$YA_PROXY_CONF"
            chmod 640 "$YA_PROXY_CONF"   # как в основной ветке: внутри BasicAuth-креды
            ya_env_set YA_PROXY_PORT "$port"; ya_env_set YA_PROXY_USER "$user"; ya_env_set YA_PROXY_PASS "$pass"
            ya_proxy_ufw "$port"
            systemctl restart "$YA_PROXY_UNIT" >/dev/null 2>&1
        # (/32 и хвостовой пробел терпим: «Allow <ip>/32» в чужом конфиге не
        # должен давать вечные «обновляю конфиг» + restart)
        elif [[ -f "$YA_PROXY_CONF" ]] && ! grep -qxE "Allow[[:space:]]+${srv_ip}(/32)?[[:space:]]*" "$YA_PROXY_CONF" 2>/dev/null; then
            # конфиг старого образца: без Allow для IP сервера tinyproxy отвечал
            # ему 403 (сессии падали «proxy_unreachable»). Перегенерируем на
            # имеющихся кредах и перезапускаем.
            info "Конфиг прокси без Allow для IP сервера — обновляю."
            printf '%s' "$(ya_proxy_conf "$port" "$user" "$pass" "$srv_ip")" > "$YA_PROXY_CONF"
            chmod 640 "$YA_PROXY_CONF"
            systemctl restart "$YA_PROXY_UNIT" >/dev/null 2>&1
        fi
        systemctl enable "$YA_PROXY_UNIT" >/dev/null 2>&1
        systemctl is-active --quiet "$YA_PROXY_UNIT" || systemctl start "$YA_PROXY_UNIT" >/dev/null 2>&1
        ok "Прокси уже установлен: порт ${port} (сервис ${YA_PROXY_UNIT})"
        return 0
    fi

    # ставим tinyproxy, если нет
    if ! command -v tinyproxy >/dev/null 2>&1; then
        step "Установка tinyproxy"
        if command -v apt-get >/dev/null 2>&1; then
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tinyproxy >/dev/null 2>&1 \
                || { die "Не удалось установить tinyproxy. Попробуй: apt-get install tinyproxy"; }
        else
            die "apt-get не найден — поставь tinyproxy вручную."
        fi
    fi
    mkdir -p "$YA_PROXY_DIR" /var/log/tinyproxy
    [[ -n "$port" ]] || port="$(ya_rand_port)"
    [[ -n "$user" ]] || user="aperture$(printf '%s' $RANDOM)"
    [[ -n "$pass" ]] || pass="$(ya_rand_pass)"
    printf '%s' "$(ya_proxy_conf "$port" "$user" "$pass" "$srv_ip")" > "$YA_PROXY_CONF"
    chmod 640 "$YA_PROXY_CONF"
    printf '%s' "$(ya_proxy_unit)" > "$YA_PROXY_UNIT_FILE"
    systemctl daemon-reload
    systemctl enable --now "$YA_PROXY_UNIT" >/dev/null 2>&1
    ya_proxy_ufw "$port"
    ya_env_set YA_PROXY_PORT "$port"; ya_env_set YA_PROXY_USER "$user"; ya_env_set YA_PROXY_PASS "$pass"
    ok "Прокси поднят: порт ${port}, доступ только для IP сервера (UFW)"
    return 0
}
# строка — IP (v4/v6): только такие ответы эхо-сервисов считаем подтверждением
ya_is_ip(){ [[ "$1" =~ ^[0-9a-fA-F:.]{1,45}$ ]]; }
# эхо-сервисы публичного IP: основной и запасной (та же пара, что в
# node_install.sh). Ответ — внешние данные: годится только IPv4-форма (is_ipv4)
YA_ECHO_V4=(https://api.ipify.org https://ifconfig.me/ip)
# публичный IPv4 этой ноды (egress): первый ответивший IPv4-формой; иначе rc 1
ya_node_ipv4(){
    local svc ip
    for svc in "${YA_ECHO_V4[@]}"; do
        # упавший curl вывода не читаем вовсе (обрыв может дать огрызок тела)
        ip="$(curl -4 -sS -m 10 "$svc" 2>/dev/null)" || continue
        is_ipv4 "$ip" && { printf '%s' "$ip"; return 0; }
    done
    return 1
}
# живая проверка: через прокси наружу отдаётся IP ноды
ya_proxy_check(){
    local port user pass quser qpass out svc answered="no"
    port="$(ya_env_get YA_PROXY_PORT)"; user="$(ya_env_get YA_PROXY_USER)"; pass="$(ya_env_get YA_PROXY_PASS)"
    [[ -n "$port" ]] || { warn "Прокси не настроен (нет YA_PROXY_PORT)."; return 1; }
    # креды — не в argv (видны локальным пользователям в ps): конфиг curl через
    # stdin (-K -). " и \ в кредах экранируем — это escape-последовательности конфига
    quser="${user//\\/\\\\}"; quser="${quser//\"/\\\"}"
    qpass="${pass//\\/\\\\}"; qpass="${qpass//\"/\\\"}"
    for svc in "${YA_ECHO_V4[@]}"; do
        out="$(printf 'proxy = "http://127.0.0.1:%s"\nproxy-user = "%s:%s"\n' "$port" "$quser" "$qpass" | \
            curl -sS -m 15 -K - "$svc" 2>/dev/null)" || continue
        answered="yes"
        # ответ эхо-сервиса — внешние данные: в ok() (echo -e) отдаём только IP-форму
        ya_is_ip "$out" && { ok "Прокси работает, egress-IP: ${out}"; return 0; }
    done
    if [[ "$answered" == "yes" ]]; then
        warn "Прокси отвечает, но эхо-сервисы (ipify, ifconfig.me) вернули не IP (порт ${port}) — egress-IP не подтверждён."
        return 0
    fi
    warn "Прокси не отвечает (порт ${port}) — или недоступны эхо-сервисы (ipify, ifconfig.me)."
    return 1
}
ya_proxy_status(){
    step "Прокси автоматизации — статус"
    local port user
    port="$(ya_env_get YA_PROXY_PORT)"; user="$(ya_env_get YA_PROXY_USER)"
    if [[ -z "$port" ]]; then echo -e "  ${C_Y}Прокси ещё не настраивался${C_0}"; return 0; fi
    echo -e "  ${C_C}Порт:${C_0}         ${port}"
    echo -e "  ${C_C}Логин:${C_0}        ${user:-—}"
    if systemctl is-active --quiet "$YA_PROXY_UNIT" 2>/dev/null; then
        echo -e "  ${C_C}Сервис:${C_0}       ${C_G}активен${C_0} (${YA_PROXY_UNIT})"
    else
        echo -e "  ${C_C}Сервис:${C_0}       ${C_Y}остановлен${C_0}"
    fi
    echo -e "  ${C_C}UFW:${C_0}          $(ufw status 2>/dev/null | grep -c "${port}") правило(й) на порт ${port}"
    ya_proxy_check || true
}
ya_proxy_menu(){
    while true; do
        cat <<EOF

$(echo -e "${C_C}")╔═══════════════════════════════════════╗
║  Прокси автоматизации (на ноде)       ║
╠═══════════════════════════════════════╣
║  1) Статус и проверка                 ║
║  2) Установить / включить             ║
║  3) Остановить                        ║
║  4) Запустить                         ║
╠═══════════════════════════════════════╣
║  0) Назад                             ║
╚═══════════════════════════════════════╝$(echo -e "${C_0}")
EOF
        local c; ask "Выбор" c ""
        case "$c" in
            1) ya_proxy_status ;;
            2) ya_proxy_ensure ;;
            3) systemctl stop "$YA_PROXY_UNIT" >/dev/null 2>&1 && ok "Прокси остановлен." || warn "Не удалось остановить (не установлен?)." ;;
            4) systemctl start "$YA_PROXY_UNIT" >/dev/null 2>&1 && ok "Прокси запущен." || warn "Не удалось запустить (не установлен?)." ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
    done
}

# ─────────────────────────── Яндекс CDN: мастер ───────────────────────────
# ввод с дефолтом из env; спрашиваем только то, чего нет
ya_collect(){
    step "Яндекс CDN — параметры"
    local cname oip osni mode
    ask "CDN_CNAME (напр. cdn.barmaley.ru)" cname "$(ya_env_get YA_CDN_CNAME)"
    ask "ORIGIN_IP (IP источника)"          oip   "$(ya_env_get YA_ORIGIN_IP)"
    ask "ORIGIN_SERVER_NAME (домен источника)" osni "$(ya_env_get YA_ORIGIN_SNI)"
    [[ -z "$cname" || -z "$osni" ]] && { warn "CDN_CNAME и ORIGIN_SERVER_NAME обязательны."; return 1; }
    # IP по умолчанию — публичный IP этой ноды (источник = она сама)
    if [[ -z "$oip" ]]; then
        oip="$(ya_node_ipv4 || true)"
        # только IPv4-форма: ответ эхо-сервиса — внешние данные (не годится ни
        # как ORIGIN_IP, ни для info() с echo -e); hex-мусор и IPv6 не проходят
        is_ipv4 "$oip" || { warn "Не удалось определить IPv4 ноды — впиши ORIGIN_IP вручную."; return 1; }
        info "ORIGIN_IP определён автоматически: ${oip}"
    fi
    ya_env_set YA_CDN_CNAME "$cname"; ya_env_set YA_ORIGIN_IP "$oip"; ya_env_set YA_ORIGIN_SNI "$osni"

    # способ авторизации
    echo -e "\n  ${C_Y}Как авторизуемся в Яндексе?${C_0}"
    echo -e "  ${C_GR}1) authorized_key JSON (готовый ключ)${C_0}"
    echo -e "  ${C_GR}2) куки консоли console.yandex.cloud (SA создаст сервер)${C_0}"
    local c; ask "Выбор" c "$(ya_env_get YA_MODE)"
    case "$c" in
        2) mode="cookies" ;;
        *) mode="key" ;;
    esac
    ya_env_set YA_MODE "$mode"

    local blob="" line
    if [[ "$mode" == "cookies" ]]; then
        echo -e "\n  ${C_Y}Вставь куки console.yandex.cloud (JSON-экспорт или строка Cookie).${C_0}"
        echo -e "  ${C_GR}Заверши ввод строкой END.${C_0}\n"
    else
        echo -e "\n  ${C_Y}Вставь ПОЛНЫЙ authorized_key JSON от Yandex.${C_0}"
        echo -e "  ${C_GR}Заверши ввод строкой END.${C_0}\n"
    fi
    while IFS= read -r line; do [[ "$line" == "END" ]] && break; blob+="${line}"$'\n'; done
    blob="${blob%$'\n'}"
    [[ -z "$blob" ]] && { warn "Пустой ввод."; return 1; }
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$blob" | jq -e . >/dev/null 2>&1 || { warn "Это не валидный JSON."; return 1; }
    fi
    if [[ "$mode" == "cookies" ]]; then
        ya_env_set YA_COOKIES "$(printf '%s' "$blob" | base64 -w0)"
        ya_env_del YA_AUTHKEY
        local sa; ask "Имя service account (пусто — случайное)" sa "$(ya_env_get YA_SA_NAME)"
        ya_env_set YA_SA_NAME "$sa"
    else
        ya_env_set YA_AUTHKEY "$(printf '%s' "$blob" | base64 -w0)"
        ya_env_del YA_COOKIES
    fi

    # Cloudflare: авто-DNS
    echo
    if ask_yn "Авто-DNS Cloudflare (сервер сам пропишет записи)?" "N"; then
        # сохранённый токен не эхаем в промпт (ask печатает дефолт в скобках —
        # уходит в скроллбэк): дефолт пустой, пустой ввод = оставить сохранённый
        local cf_saved; cf_saved="$(ya_env_get YA_CF_TOKEN)" || cf_saved=""
        if [[ -n "$cf_saved" ]]; then
            ask "Cloudflare API Token (Enter — оставить сохранённый)" cfd ""
        else
            ask "Cloudflare API Token" cfd ""
        fi
        [[ -n "$cfd" ]] && ya_env_set YA_CF_TOKEN "$cfd"
        local cfz; ask "Зона Cloudflare (пусто — автопоиск)" cfz "$(ya_env_get YA_CF_ZONE)"
        ya_env_set YA_CF_ZONE "$cfz"
    fi
    return 0
}

# тело POST /v1/sessions из env (jq собирает безопасный JSON)
ya_session_body(){
    local port user pass mode ak="" ck="" cf=""
    port="$(ya_env_get YA_PROXY_PORT)"; user="$(ya_env_get YA_PROXY_USER)"; pass="$(ya_env_get YA_PROXY_PASS)"
    mode="$(ya_env_get YA_MODE)"
    [[ -z "$mode" ]] && mode="key"
    [[ -n "$(ya_env_get YA_AUTHKEY)" ]] && ak="$(ya_env_get YA_AUTHKEY | base64 -d 2>/dev/null)"
    [[ -n "$(ya_env_get YA_COOKIES)" ]] && ck="$(ya_env_get YA_COOKIES | base64 -d 2>/dev/null)"
    # Адрес прокси — публичный IPv4 ЭТОЙ ноды: tinyproxy слушает 0.0.0.0:порт,
    # сервер ходит на него, сверяет egress с адресом клиента и гонит запросы к
    # Яндексу через ноду. Прежде сюда падал хост самого API-базы (дефект с
    # a4fa929: сервер стучился сам к себе → «proxy_unreachable»), а node_ip
    # считался и не использовался. Проверка — строгий IPv4 (is_ipv4): слабый
    # ya_is_ip пропускал hex-мусор («deadbeef») и IPv6 (прокси его не слушает).
    # IP ноды — ya_node_ipv4 (ipify, затем ifconfig.me): не тупик на одном сервисе
    local node_ip; node_ip="$(ya_node_ipv4 || true)"
    is_ipv4 "$node_ip" || { warn "Не удалось определить публичный IPv4 ноды (ipify, затем ifconfig.me — оба недоступны) — сессию не запустить."; return 1; }
    local cf_json="null" cf_tok cf_zone
    cf_tok="$(ya_env_get YA_CF_TOKEN)"
    if [[ -n "$cf_tok" ]]; then
        # токен — через окружение, не в argv jq (argv виден локальным юзерам в ps)
        cf_zone="$(ya_env_get YA_CF_ZONE)"
        cf_json="$(CF_TOKEN="$cf_tok" CF_ZONE="$cf_zone" jq -n \
            '{token:$ENV.CF_TOKEN, zone:(if $ENV.CF_ZONE=="" then null else $ENV.CF_ZONE end)}')"
    fi
    # Секреты (пароль прокси, ключ Яндекса, куки консоли, объект Cloudflare с
    # токеном) — в jq через окружение ($ENV), а не через --arg/--argjson: в argv
    # они видны в ps. ak/ck/cf — JSON строкой либо «null».
    YA_PASS="$pass" YA_AK="${ak:-null}" YA_CK="${ck:-null}" YA_CF="$cf_json" jq -n \
        --arg host "$node_ip" --arg port "$port" --arg user "$user" \
        --arg mode "$mode" \
        --arg sa "$(ya_env_get YA_SA_NAME)" \
        --arg cname "$(ya_env_get YA_CDN_CNAME)" --arg oip "$(ya_env_get YA_ORIGIN_IP)" \
        --arg osni "$(ya_env_get YA_ORIGIN_SNI)" \
        --arg tls "PROFILE_COMPATIBLE" \
        '(($ENV.YA_AK | try fromjson catch null)) as $ak
         | (($ENV.YA_CK | try fromjson catch null)) as $ck
         | (($ENV.YA_CF | try fromjson catch null)) as $cf
         | {proxy:{host:$host,port:($port|tonumber),user:$user,password:$ENV.YA_PASS},
            cdn_cname:$cname, origin_ip:$oip, origin_server_name:$osni,
            tls_profile:$tls, cloudflare:$cf}
          + (if $mode=="cookies" and $ck!=null then {cookies:$ck, service_account_name:$sa}
             elif $ak!=null then {authorized_key:$ak} else {} end)'
}

# красивый показ статуса сессии из YA_BODY; печатает YA_ST
ya_render_status(){
    local body="$1"
    command -v jq >/dev/null 2>&1 || { warn "jq не найден."; return 1; }
    local st
    st="$(printf '%s' "$body" | jq -r '.status // empty')"
    YA_ST="$st"
    ya_env_set YA_LAST_STATUS "$st"
    local pc; pc="$(printf '%s' "$body" | jq -r '.result.provider_cname // .result.cname // empty')"
    # только форма hostname: значение сервера дальше уходит в ok()/echo -e
    if [[ "$pc" =~ ^[A-Za-z0-9._-]{1,253}$ && "$pc" != "null" ]]; then
        ya_env_set YA_PROVIDER_CNAME "$pc"
    elif [[ -n "$pc" ]]; then
        warn "provider_cname неожиданного вида — не сохранён."
    fi
    ya_env_set YA_UPDATE "$(date '+%Y-%m-%d %H:%M:%S')"
    local human
    case "$st" in
        running)           human="идёт настройка" ;;
        awaiting_dns)      human="нужны DNS-записи" ;;
        completed)         human="готово" ;;
        failed)            human="ошибка" ;;
        created)           human="создана" ;;
        *)                 human="$st" ;;
    esac
    # статус/ошибка сервера — внешние данные: без echo -e (интерпретирует escape-последовательности)
    printf '  %bСостояние:%b %s\n' "$C_C" "$C_0" "$human"

    # DNS-записи — главная actionable-информация
    printf '%s' "$body" | jq -r '.result.dns_records[]? |
        "  \u001b[33m\(.type)\u001b[0m \u001b[36m\(.name)\u001b[0m → \u001b[36m\(.value)\u001b[0m"' 2>/dev/null
    local err; err="$(printf '%s' "$body" | jq -r '.error // empty')"
    [[ -n "$err" && "$err" != "null" ]] && printf '  %bОшибка:%b %s\n' "$C_R" "$C_0" "$err"

    if [[ "$st" == "awaiting_dns" ]] && [[ "$(printf '%s' "$body" | jq -r '.awaiting_user // false')" == "true" ]]; then
        echo -e "\n  ${C_GR}Добавь записи выше в DNS своего домена.${C_0}"
        echo -e "  ${C_GR}Когда добавишь — нажми Enter, сервер продолжит сам.${C_0}"
    fi
}

# главный цикл: создать сессию и следить за ней
ya_setup(){
    step "Яндекс CDN — настройка через сервер"
    echo -e "  ${C_GR}Сервер: $(ya_api_base)${C_0}"
    echo -e "  ${C_GR}Логика не покидает сервер: нода отдаёт только прокси.${C_0}\n"
    ya_collect || return 1

    # прокси
    step "Прокси на ноде"
    ya_proxy_ensure || return 1
    ya_proxy_check || return 1

    ask_yn "Оставить прокси работать после завершения (для обновлений)?" "Y" \
        && ya_env_set YA_KEEP_PROXY "1" || ya_env_set YA_KEEP_PROXY "0"

    # сессия
    step "Запуск сессии на сервере"
    local body; body="$(ya_session_body)"
    [[ -n "$body" ]] || { warn "Не удалось собрать тело запроса (jq?)."; return 1; }
    ya_post "/v1/sessions" "$body" || { warn "Сеть недоступна."; return 1; }
    if [[ "$YA_CODE" != "200" && "$YA_CODE" != "201" ]]; then ya_show_error "$YA_BODY" "$YA_CODE"; return 1; fi
    local sid; sid="$(printf '%s' "$YA_BODY" | jq -r '.session_id // empty')"
    # только токен-форма: sid строит путь API и дальше уходит в ok() с echo -e
    [[ "$sid" =~ ^[A-Za-z0-9_-]{1,128}$ ]] || { warn "Сервер не вернул корректный session_id."; return 1; }
    ya_env_set YA_SESSION_ID "$sid"
    ok "Сессия запущена: ${sid}"

    ya_follow "$sid"
}

# следить за сессией: поллинг каждые 10с, пауза awaiting_dns — ждём Enter
ya_follow(){
    local sid="$1"
    [[ -z "$sid" ]] && { sid="$(ya_env_get YA_SESSION_ID)"; }
    [[ -z "$sid" ]] && { warn "Нет активной сессии (сначала «Настройка»)."; return 1; }
    step "Сессия ${sid} — наблюдение (Ctrl-C — выйти, сессия продолжит на сервере)"
    local i=0
    while :; do
        i=$((i+1))
        ya_get "/v1/sessions/${sid}" || { warn "Нет соединения, повтор через 30с…"; sleep 30; continue; }
        [[ "$YA_CODE" == "200" ]] || { ya_show_error "$YA_BODY" "$YA_CODE"; return 1; }
        echo -e "\n  ${C_GR}[${i}]$(date '+ %H:%M:%S')${C_0}"
        ya_render_status "$YA_BODY"
        case "$YA_ST" in
            completed)
                ok "Готово. CDN CNAME: $(ya_env_get YA_CDN_CNAME) → $(ya_env_get YA_PROVIDER_CNAME)"
                if [[ "$(ya_env_get YA_KEEP_PROXY)" != "1" ]]; then
                    systemctl stop "$YA_PROXY_UNIT" >/dev/null 2>&1
                    info "Прокси остановлен (не «оставлять»). Поднять — пункт «Прокси»."
                fi
                return 0 ;;
            failed)
                # упавшую сессию продолжить нельзя: сервер стёр её секреты.
                # Новая сессия не начинает с нуля — найдёт и переиспользует
                # уже созданные в Яндексе CDN-ресурс и сертификат.
                warn "Сессия упала. Исправь причину и запусти «Настройку» заново — упавшую продолжить нельзя, но созданные в Яндексе ресурсы будут использованы повторно."
                return 1 ;;
        esac
        # пауза на юзера: DNS добавлены?
        if [[ "$(printf '%s' "$YA_BODY" | jq -r '.awaiting_user // false')" == "true" ]]; then
            local dummy; ask "Enter — продолжить (DNS добавлены)" dummy ""
            ya_post "/v1/sessions/${sid}/continue" '{}' || { warn "Нет соединения."; continue; }
            [[ "$YA_CODE" == "200" ]] || ya_show_error "$YA_BODY" "$YA_CODE"
            continue
        fi
        sleep 10
    done
}

# статус: локальный env + живой запрос, если есть сессия
ya_status(){
    step "Яндекс CDN — статус"
    local st cn pc up sid
    st="$(ya_env_get YA_LAST_STATUS)"; cn="$(ya_env_get YA_CDN_CNAME)"
    pc="$(ya_env_get YA_PROVIDER_CNAME)"; sid="$(ya_env_get YA_SESSION_ID)"
    up="$(ya_env_get YA_UPDATE)"
    if [[ -z "$st" && -z "$cn" ]]; then echo -e "  ${C_Y}Ещё не запускалось${C_0} (пункт «Настройка»)."; return 0; fi
    echo -e "  ${C_C}CDN CNAME:${C_0}      ${cn:-—}"
    echo -e "  ${C_C}Provider CNAME:${C_0} ${pc:-—}"
    echo -e "  ${C_C}Сессия:${C_0}         ${sid:-—}"
    [[ -n "$up" ]] && echo -e "  ${C_C}Обновлено:${C_0}      ${up}"

    if [[ -n "$sid" ]]; then
        ya_get "/v1/sessions/${sid}" || { warn "Сервер недоступен."; return 1; }
        if [[ "$YA_CODE" == "200" ]]; then
            echo -e "  ${C_C}Сервер (живой):${C_0}"
            ya_render_status "$YA_BODY"
        else
            ya_show_error "$YA_BODY" "$YA_CODE"
        fi
    fi
    # последние строки лога
    if [[ -n "$sid" && "$YA_CODE" == "200" ]] && command -v jq >/dev/null 2>&1; then
        echo -e "\n  ${C_C}Лог сервера (последние 10):${C_0}"
        printf '%s' "$YA_BODY" | jq -r '.log[-10:][]?' | sed 's/^/    /'
    fi
}

# ─────────────────────────── меню ───────────────────────────
automation_menu(){
cat <<EOF

$(echo -e "${C_C}")╔═══════════════════════════════════════╗
║  Автоматизации CDN (сервер)           ║
╠═══════════════════════════════════════╣
║  ── Яндекс CDN ──                     ║
║  1) Настройка (мастер + наблюдение)   ║
║  2) Статус / подключиться к сессии    ║
║  ── Нода ──                           ║
║  3) Прокси автоматизации              ║
╠═══════════════════════════════════════╣
║  4) Selectel            (скоро)       ║
║  5) Beeline CDN       (deprecated)    ║
╠═══════════════════════════════════════╣
║  0) Назад                             ║
╚═══════════════════════════════════════╝$(echo -e "${C_0}")
EOF
}

automation_run(){
    while true; do
        automation_menu
        local c; ask "Выбор" c ""
        case "$c" in
            1) ya_setup ;;
            2) { ya_status; ya_follow "$(ya_env_get YA_SESSION_ID)"; } ;;
            3) ya_proxy_menu ;;
            4) info "Selectel — пока не готово (скоро)." ;;
            5) warn "Beeline CDN — deprecated, сервис отключён." \
                   && info "Используй Яндекс CDN (пункт 1)." ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
    done
}
