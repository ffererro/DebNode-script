#!/usr/bin/env bash
# stage/cascade.sh — Вкладка «Каскадная настройка RU-ноды».
# Разбивает установку на отдельные кнопки + референс-примеры конфига.
#   Часть A (ss-zapret2) / B (гео-файлы) / C (автообновление) — по отдельности или всё сразу.
#   Примеры конфига (вход+запрет / роутинг / полный) — вывод в терминал, значения из env.
#
# Конфиг вкладки: /opt/panel-configs/cascade.env
#   SS_PASSWORD  — сгенерённый пароль Shadowsocks (ss-zapret2), для zapret-out в конфиге ноды
#   SS_PORT, SOCKS_PORT — порты ss-zapret2
#
# Зависит от common.sh (цвета, step/info/ok/warn/ask/ask_yn).

CASC_ENV="${CASC_ENV:-${APERTURE_ETC:-/opt/panel-configs}/cascade.env}"
# NODE_DIR/CONTAINER/COMPOSE определяются автоматически (см. casc_detect).
# Можно переопределить через env или cascade.env (ручной оверрайд).
NODE_DIR="${NODE_DIR:-}"
NODE_CONTAINER="${NODE_CONTAINER:-}"
ZAPRET_DIR="${ZAPRET_DIR:-/opt/ss-zapret2}"

GEOIP_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/geoip.dat"
GEOSITE_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/geosite.dat"
ZAPRET_URL="https://github.com/kutovoys/ru_gov_zapret/releases/latest/download/zapret.dat"

# ─────────────── АВТООПРЕДЕЛЕНИЕ окружения ───────────────
# Глобалы после casc_detect: DC (команда compose), NODE_DIR, NODE_CONTAINER,
# COMPOSE_FILE (полный путь), ASSETS_DIR.

# 1) какая команда docker compose доступна: "docker compose" (v2) или "docker-compose" (v1)
casc_detect_dc(){
    if docker compose version >/dev/null 2>&1; then DC="docker compose"
    elif command -v docker-compose >/dev/null 2>&1; then DC="docker-compose"
    else DC=""; fi
    printf '%s' "$DC"
}

# 2) найти контейнер ноды по образу/имени (remnanode/remnawave/marzban/xray/rw-core)
casc_detect_container(){
    # ручной оверрайд
    local ov; ov="$(casc_env_get NODE_CONTAINER 2>/dev/null)"; [[ -n "$ov" ]] && { printf '%s' "$ov"; return; }
    [[ -n "$NODE_CONTAINER" ]] && { printf '%s' "$NODE_CONTAINER"; return; }
    local names; names="$(docker ps --format '{{.Names}}' 2>/dev/null)"
    # по точному частому имени
    local n
    for n in remnanode remnawave-node rw-node marzban-node xray-node node; do
        printf '%s\n' "$names" | grep -qx "$n" && { printf '%s' "$n"; return; }
    done
    # по подстроке в имени
    for n in remnanode remnawave marzban rw-core xray; do
        local hit; hit="$(printf '%s\n' "$names" | grep -m1 -i "$n")" && [[ -n "$hit" ]] && { printf '%s' "$hit"; return; }
    done
    # по образу: контейнер, где в image есть remnanode/xray/marzban
    local byimg; byimg="$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null | grep -Ei 'remnanode|remnawave|marzban|xray' | head -1 | awk '{print $1}')"
    [[ -n "$byimg" ]] && { printf '%s' "$byimg"; return; }
    printf ''
}

# 3) найти рабочий каталог ноды (где docker-compose.*) — по контейнеру или частым путям
casc_detect_dir(){
    local ov; ov="$(casc_env_get NODE_DIR 2>/dev/null)"; [[ -n "$ov" ]] && { printf '%s' "$ov"; return; }
    [[ -n "$NODE_DIR" ]] && { printf '%s' "$NODE_DIR"; return; }
    local cont="$1"
    # из docker inspect: рабочая папка compose-проекта (label com.docker.compose.project.working_dir)
    if [[ -n "$cont" ]]; then
        local wd; wd="$(docker inspect "$cont" --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' 2>/dev/null)"
        [[ -n "$wd" && -d "$wd" ]] && { printf '%s' "$wd"; return; }
    fi
    # частые пути
    local d
    for d in /opt/remnanode /root/remnanode /opt/remnawave-node /opt/remnawave/node /root/remnawave-node /opt/marzban-node /root/marzban-node; do
        [[ -f "$d/docker-compose.yml" || -f "$d/docker-compose.yaml" || -f "$d/compose.yml" || -f "$d/compose.yaml" ]] && { printf '%s' "$d"; return; }
    done
    printf ''
}

# 4) найти compose-файл в каталоге (любое из 4 имён)
casc_detect_compose_file(){
    local dir="$1" f
    for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
        [[ -f "$dir/$f" ]] && { printf '%s' "$dir/$f"; return; }
    done
    printf ''
}

# полное определение окружения; заполняет глобалы, печатает сводку. return 1 если ноды нет.
casc_detect(){
    DC="$(casc_detect_dc)"
    NODE_CONTAINER="$(casc_detect_container)"
    NODE_DIR="$(casc_detect_dir "$NODE_CONTAINER")"
    COMPOSE_FILE=""
    [[ -n "$NODE_DIR" ]] && COMPOSE_FILE="$(casc_detect_compose_file "$NODE_DIR")"
    ASSETS_DIR="${NODE_DIR:+$NODE_DIR/assets}"
    return 0
}

# показать, что определилось (для диагностики)
casc_show_detect(){
    step "Определение окружения ноды"
    casc_detect
    echo -e "  ${C_C}docker compose:${C_0} ${DC:-${C_Y}НЕ НАЙДЕН${C_0}}"
    echo -e "  ${C_C}контейнер:${C_0}      ${NODE_CONTAINER:-${C_Y}не найден${C_0}}"
    echo -e "  ${C_C}каталог:${C_0}        ${NODE_DIR:-${C_Y}не найден${C_0}}"
    echo -e "  ${C_C}compose-файл:${C_0}   ${COMPOSE_FILE:-${C_Y}не найден${C_0}}"
    # статус контейнера
    if [[ -n "$NODE_CONTAINER" ]]; then
        local st; st="$(docker ps --filter "name=^${NODE_CONTAINER}$" --format '{{.Status}}' 2>/dev/null)"
        echo -e "  ${C_C}статус:${C_0}         ${st:-—}"
    fi
    echo
    if [[ -z "$DC" ]]; then warn "Docker Compose не найден (ни v2, ни v1)."; fi
    if [[ -z "$NODE_CONTAINER" ]]; then warn "Контейнер ноды не найден среди запущенных."; fi
    if [[ -z "$NODE_DIR" || -z "$COMPOSE_FILE" ]]; then
        warn "Каталог/compose-файл ноды не найден автоматически."
        echo -e "  ${C_GR}Задай вручную: пункт «Указать путь/контейнер ноды».${C_0}"
    fi
    if [[ -n "$DC" && -n "$NODE_CONTAINER" && -n "$COMPOSE_FILE" ]]; then
        ok "Окружение определено полностью."
    fi
}

# ручной оверрайд пути/контейнера
casc_set_manual(){
    step "Указать путь/контейнер ноды вручную"
    local d c
    ask "Каталог ноды (где docker-compose)" d "$(casc_env_get NODE_DIR)"
    ask "Имя контейнера ноды"               c "$(casc_env_get NODE_CONTAINER)"
    [[ -n "$d" ]] && casc_env_set NODE_DIR "$d"
    [[ -n "$c" ]] && casc_env_set NODE_CONTAINER "$c"
    ok "Сохранено. Пере-определяю…"
    casc_show_detect
}

# требовать полное окружение перед установкой; return 1 если чего-то нет
casc_require_env(){
    casc_detect
    local miss=0
    [[ -z "$DC" ]] && { warn "Нет docker compose."; miss=1; }
    [[ -z "$NODE_CONTAINER" ]] && { warn "Контейнер ноды не найден."; miss=1; }
    [[ -z "$COMPOSE_FILE" ]] && { warn "compose-файл ноды не найден."; miss=1; }
    if [[ "$miss" -eq 1 ]]; then
        echo -e "  ${C_GR}Задай путь/контейнер вручную (пункт меню) или проверь, что нода запущена.${C_0}"
        return 1
    fi
    return 0
}

# compose-обёртка: работает и с v2, и с v1, с явным -f файлом
casc_dc(){ ( cd "$NODE_DIR" && $DC -f "$COMPOSE_FILE" "$@" ); }

# ─────────────── env helpers (изолированный cascade.env) ───────────────
casc_env_set(){
    local key="$1" val="$2"
    mkdir -p "$(dirname "$CASC_ENV")"; touch "$CASC_ENV"; chmod 600 "$CASC_ENV"
    local esc="${val//\\/\\\\}"; esc="${esc//\"/\\\"}"
    local tmp="${CASC_ENV}.tmp.$$"
    grep -vE "^${key}=" "$CASC_ENV" 2>/dev/null > "$tmp" || true
    printf '%s="%s"\n' "$key" "$esc" >> "$tmp"
    mv -f "$tmp" "$CASC_ENV"; chmod 600 "$CASC_ENV"
}
casc_env_get(){
    local key="$1"; [[ -f "$CASC_ENV" ]] || return 1
    local line; line="$(grep -E "^${key}=" "$CASC_ENV" 2>/dev/null | tail -1)" || return 1
    [[ -n "$line" ]] || return 1
    local v="${line#*=}"; v="${v%\"}"; v="${v#\"}"; printf '%s' "$v"
}
# гарантировать пароль SS: если нет — сгенерить и сохранить
casc_ss_pass(){
    local p; p="$(casc_env_get SS_PASSWORD)"
    if [[ -z "$p" ]]; then
        p="$(openssl rand -hex 16 2>/dev/null || head -c16 /dev/urandom | xxd -p)"
        casc_env_set SS_PASSWORD "$p"
    fi
    printf '%s' "$p"
}

# ═══════════════════ A) ss-zapret2 ═══════════════════
casc_install_zapret(){
    step "Установка ss-zapret2 (запрет)"
    [[ "$(id -u)" -eq 0 ]] || { warn "Нужен root."; return 1; }
    command -v docker >/dev/null 2>&1 || { info "Ставлю Docker…"; bash <(curl -fsSL https://get.docker.com); }
    command -v git >/dev/null 2>&1 || { apt-get update -qq; apt-get install -y -qq git curl ca-certificates >/dev/null; }

    local pass port socks
    pass="$(casc_ss_pass)"
    port="$(casc_env_get SS_PORT)";   [[ -z "$port" ]] && { port=8388; casc_env_set SS_PORT "$port"; }
    socks="$(casc_env_get SOCKS_PORT)"; [[ -z "$socks" ]] && { socks=1080; casc_env_set SOCKS_PORT "$socks"; }

    if [[ ! -d "$ZAPRET_DIR/.git" ]]; then
        info "Клонирую ss-zapret2 в $ZAPRET_DIR…"
        git clone https://github.com/vernette/ss-zapret2 "$ZAPRET_DIR" || { warn "Не удалось склонировать."; return 1; }
    else
        warn "$ZAPRET_DIR уже есть — пропускаю clone."
    fi
    cd "$ZAPRET_DIR" || return 1

    info "Пишу .env (пароль сгенерирован)…"
    cat > .env <<ENV_EOF
SS_PORT=${port}
SOCKS_PORT=${socks}
SS_PASSWORD=${pass}
SS_ENCRYPT_METHOD=chacha20-ietf-poly1305
SS_TIMEOUT=300
SS_VERBOSE=0

NFQWS2_ENABLE=1
NFQWS2_PORTS_TCP=80,443,2053,2083,2087,2096,8443
NFQWS2_PORTS_UDP=443,19294-19344,50000-50100
NFQWS2_TCP_PKT_OUT=20
NFQWS2_TCP_PKT_IN=10
NFQWS2_UDP_PKT_OUT=5
NFQWS2_UDP_PKT_IN=3
MODE_FILTER=none
FLOWOFFLOAD=donttouch
INIT_APPLY_FW=1
DISABLE_IPV6=1
FILTER_TTL_EXPIRED_ICMP=1
ENV_EOF

    info "Поднимаю ss-zapret2…"
    local dc; dc="$(casc_detect_dc)"
    [[ -z "$dc" ]] && { warn "Docker Compose не найден (ни v2, ни v1). Установи Docker Compose."; return 1; }
    $dc up -d || { warn "$dc up не поднялся — глянь логи."; return 1; }
    sleep 2
    ok "ss-zapret2 запущен."
    echo -e "  ${C_C}SS:${C_0}    127.0.0.1:${port}  (chacha20-ietf-poly1305)"
    echo -e "  ${C_C}SOCKS:${C_0} 127.0.0.1:${socks}"
    echo -e "  ${C_C}Пароль SS:${C_0} ${pass}"
    echo -e "  ${C_GR}Пароль сохранён в ${CASC_ENV}. Он нужен в конфиге ноды (zapret-out).${C_0}"
    echo -e "  ${C_GR}Подставь его через «Пример: вход + запрет».${C_0}"
}

# ── compose: вставка айтемов в volumes сервиса ноды ────────────────────
COMPOSE_BAK=""   # путь бэкапа compose после casc_compose_patch
#
# Движок общий для каскада и вкладки «Установка ноды»; вторая копия —
# ni_compose_insert в stage/node_install.sh: править обе.
#
# Проход 1 находит в секции services: ЦЕЛЕВОЙ сервис — по имени (типовые имена
# сервисов ноды + имя контейнера) либо по «container_name: <имя>» (имя
# контейнера или remnanode); имя приоритетнее. Проход 2 идёт только по ЕГО
# блоку — до следующего сервиса того же отступа, — поэтому в чужой сервис
# айтемы не попадают в принципе (BUG-14):
#   • есть volumes: — айтемы В НАЧАЛО списка с отступом его первого элемента.
#     Пустые строки и комментарии между volumes: и первым элементом
#     пропускаются и выводятся после вставки: глядя только на следующую строку,
#     фиксы «индент сервиса + 4» / «volumes: + 4» на чужом шаге (2 или 4)
#     вклеивали маунты в одну строку с родными — «too many colons», нода
#     потеряла /dev/shm и легла (инцидент 22.11);
#   • volumes: без элементов — список создаётся с шагом отступа самого файла;
#   • volumes: нет — ключ создаётся ВНУТРИ сервиса, перед его концом;
#   • после volumes: что-то есть (flow-вид [] либо inline-комментарий) —
#     отказ, файл не меняется;
#   • сервис берёт volumes из якоря (merge-ключ «<<: *base») и своего
#     volumes: не имеет — отказ: локальный ключ ПОДМЕНИЛ бы слитый, родные
#     маунты потерялись бы при валидном YAML (класс BUG-30).
# rc: 0 — вставлено; 1 — целевой сервис не найден; 2 — volumes: нестандартный
# либо merge-ключ без своего volumes:.
casc_compose_insert(){ # <cf> <контейнер> <айтем1> [айтем2] [айтем3]
    local cf="$1" rc mode
    awk -v CN="$2" -v I1="$3" -v I2="${4:-}" -v I3="${5:-}" -v Q="'" '
        BEGIN { split("remnanode remnawave-node rw-node marzban-node xray-node node " CN, K, " "); base = -1; svc = -1 }
        function indent(s) { match(s, /^[[:space:]]*/); return RLENGTH }
        function pad(n,   i, s) { s = ""; for (i = 0; i < n; i++) s = s " "; return s }
        function blank(s) { return s ~ /^[[:space:]]*($|#)/ }
        function in_list(v, A,   i) { for (i in A) if (A[i] == v) return 1; return 0 }
        function items(p) {
            if (I1 != "") print p "- " I1
            if (I2 != "") print p "- " I2
            if (I3 != "") print p "- " I3
        }
        # блок целевого сервиса — из буфера; айтемы только в него
        function flush(   i, last, ci, step, sp, vl, j, hold, p) {
            last = 1
            for (i = 2; i <= nb; i++) if (!blank(B[i])) last = i
            ci = 0
            for (i = 2; i <= nb; i++) if (!blank(B[i])) { ci = indent(B[i]); break }
            step = ci ? ci - svc : svc - base          # шаг отступа самого файла
            if (step < 1) step = 2
            if (!ci) ci = svc + step
            sp = pad(ci)
            vl = 0
            for (i = 2; i <= last; i++)
                if (B[i] ~ ("^" sp "volumes:")) {
                    if (B[i] ~ ("^" sp "volumes:[[:space:]]*$")) vl = i
                    else blocked = 1                   # flow-вид / inline-комментарий — не трогаем
                    break
                }
            # merge-ключ «<<:» в сервисе БЕЗ своего volumes: — локальный ключ
            # подменил бы слитый из якоря (родные /dev/shm и логи потерялись бы
            # при валидном YAML) — отказ. «<< : *base» (пробел до двоеточия)
            # docker compose читает так же — ловим и его. Отказываем и при якоре
            # без volumes: тело якоря движок не разбирает, а ложный отказ
            # безопасен (руками айтемы добавляются за минуту)
            if (!vl)
                for (i = 2; i <= last; i++)
                    if (B[i] ~ ("^" sp "<<[[:space:]]*:")) { blocked = 1; break }
            if (blocked) { for (i = 1; i <= nb; i++) print B[i]; return }
            if (vl) {
                hold = ""; j = vl + 1                 # пустые строки/комментарии до первого элемента
                while (j <= nb && blank(B[j])) { hold = hold B[j] "\n"; j++ }
                if (j <= nb && B[j] ~ /^[[:space:]]*-/) p = pad(indent(B[j]))
                else p = sp pad(step)                 # списка нет: следующий ключ / конец сервиса
                for (i = 1; i <= vl; i++) print B[i]
                items(p)
                if (hold != "") printf "%s", hold
                for (i = j; i <= nb; i++) print B[i]
                done = 1
                return
            }
            for (i = 1; i <= last; i++) print B[i]    # volumes: нет — создаём перед концом сервиса
            print sp "volumes:"
            items(sp pad(step))
            for (i = last + 1; i <= nb; i++) print B[i]
            done = 1
        }
        # проход 1: строка-заголовок целевого сервиса
        NR == FNR {
            if (blank($0)) next
            cur = indent($0)
            if (base < 0) { if ($0 ~ /^[[:space:]]*services:[[:space:]]*$/) base = cur; next }
            if (cur <= base) { base = -1; next }      # секция services: кончилась
            if (svc < 0) svc = cur                    # отступ ключей сервисов
            if (cur == svc) {                         # заголовок сервиса
                hdr = FNR
                name = $0
                if (name ~ /^[[:space:]]*[^[:space:]#]+:[[:space:]]*$/) {
                    sub(/^[[:space:]]*/, "", name); sub(/:[[:space:]]*$/, "", name)
                    if (!hname && in_list(name, K)) hname = FNR
                }
                next
            }
            if (cur > svc && !hcn && $0 ~ ("^[[:space:]]*container_name:[[:space:]]*[\"" Q "]?(" CN "|remnanode)[\"" Q "]?[[:space:]]*$")) hcn = hdr
            next
        }
        FNR == 1 { hdr = hname ? hname : hcn }        # начало прохода 2
        {
            if (inblk) {
                if (!blank($0) && indent($0) <= svc) { flush(); inblk = 0; print; next }
                B[++nb] = $0; next
            }
            if (FNR == hdr) { inblk = 1; nb = 0; B[++nb] = $0; next }
            print
        }
        END { if (inblk) flush(); exit (done ? 0 : (blocked ? 2 : 1)) }
    ' "$cf" "$cf" > "${cf}.new"
    rc=$?
    if (( rc == 0 )); then
        # режим файла сохраняем: compose бывает 600 (SECRET_KEY), а mv «как есть»
        # сделал бы его 644. chmod без --reference (урезанный) молча оставил бы
        # 644 — тогда тот же режим числом (stat); не вышло и там — закрываем файл
        # (600) и говорим об этом
        if ! chmod --reference="$cf" "${cf}.new" 2>/dev/null; then
            mode="$(stat -c %a "$cf" 2>/dev/null || true)"
            if [[ -z "$mode" ]] || ! chmod "$mode" "${cf}.new" 2>/dev/null; then
                chmod 600 "${cf}.new" 2>/dev/null || true
                warn "Не удалось перенести режим файла на новый compose (chmod без --reference) — поставлен 600: ${cf}"
            fi
        fi
        if ! mv -f "${cf}.new" "$cf"; then
            # подмена не прошла (read-only, занято) — файл остался прежним целиком
            rm -f "${cf}.new"
            warn "Не удалось подменить ${cf} новым файлом — compose не изменён."
            return 1
        fi
    else
        rm -f "${cf}.new"
    fi
    return "$rc"
}

# Вставка 3 гео-маунтов в volumes сервиса ноды (движок без бэкапа/валидации —
# рабочая обёртка с ними casc_compose_patch, её и зовёт casc_geo_files).
casc_geo_mounts_patch(){ # <cf> <asset-dir> <assets-dir> <контейнер>
    casc_compose_insert "$1" "$4" \
        "${3}/russia_geoip.dat:${2}/russia_geoip.dat:ro" \
        "${3}/russia_geosite.dat:${2}/russia_geosite.dat:ro" \
        "${3}/zapret.dat:${2}/zapret.dat:ro"
}

# Валиден ли compose: 0 — да; 1 — нет; 2 — валидатора нет; 3 — не проверить:
# compose ругался ЕЩЁ ДО правки, а парсера YAML нет. Основной — docker compose
# config (на ноде он есть). Если compose ругался ещё ДО правки (чужая
# проблема — нет .env и т.п.), его вердикт после правки ничего не доказывает:
# тогда решает парсер YAML (python3 + модуль yaml). Нет ни того, ни другого —
# 2: вызывающий остаётся на проверке наличия айтемов (grep). А вот «ругался
# до правки + нет парсера» grep'ом не лечится: битый отступами compose принял
# бы правку с rc 0 — 3, вызывающий катит назад.
casc_compose_valid(){ # <cf> [1 = до правки compose уже ругался]
    local cf="$1" was_bad="${2:-0}"
    if docker compose version >/dev/null 2>&1; then
        docker compose -f "$cf" config -q >/dev/null 2>&1 && return 0
        (( was_bad )) || return 1
    elif command -v docker-compose >/dev/null 2>&1 && docker-compose version >/dev/null 2>&1; then
        docker-compose -f "$cf" config -q >/dev/null 2>&1 && return 0
        (( was_bad )) || return 1
    else
        was_bad=0    # compose-валидатора нет — «ругался до правки» неприменимо
    fi
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
        python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$cf" >/dev/null 2>&1 && return 0
        return 1
    fi
    (( was_bad )) && return 3
    return 2
}

casc_compose_rollback(){ # <cf> <bak> — содержимое из бэкапа; режим файла на месте
    # бэкапа нет — НЕ трогаем compose: «cat bak > cf» сначала обрезал бы файл
    [[ -r "$2" ]] || return 1
    cat -- "$2" > "$1" 2>/dev/null || cp -- "$2" "$1"
}
# Откат с честным отчётом о СВОЁМ провале: «файл возвращён» при неудавшемся
# cat/cp (нет места, read-only) оставил бы правленый файл, который владелец
# считает исходным. Путь бэкапа при этом остаётся на руках. Всегда rc 1
casc_compose_undo(){ # <cf> <bak> <причина>
    local cf="$1" bak="$2" why="${3:-}"
    if casc_compose_rollback "$cf" "$bak"; then
        warn "${why:+${why} — }файл возвращён к исходному (бэкап: ${bak})."
    else
        warn "${why:+${why} — }ОТКАТ НЕ УДАЛСЯ: compose может остаться правленым или битым, восстанови вручную — cp ${bak} ${cf}"
    fi
    return 1
}

# Путь несуществующего бэкапа: две правки в одну секунду (ядро Xray, затем
# гео-файлы каскада) не должны перезаписывать ИСХОДНЫЙ бэкап первой правки.
casc_compose_bak_path(){ # <cf>
    local b="${1}.bak.$(date +%s)" i=0
    while [[ -e "$b" ]]; do i=$(( i + 1 )); b="${1}.bak.$(date +%s).${i}"; done
    printf '%s' "$b"
}

# Правка compose с бэкапом и валидацией итогового YAML. 0 — айтемы вставлены И
# compose валиден; 1 — не получилось: файл не менялся (COMPOSE_BAK пуста) либо
# восстановлен из бэкапа (путь — в COMPOSE_BAK).
casc_compose_patch(){ # <cf> <контейнер> <айтем>...
    local cf="$1" cn="$2" item rc base=0
    shift 2
    COMPOSE_BAK="$(casc_compose_bak_path "$cf")"
    cp -- "$cf" "$COMPOSE_BAK" || { COMPOSE_BAK=""; warn "Не удалось сохранить бэкап ${cf} — compose не трогаю."; return 1; }
    casc_compose_valid "$cf" >/dev/null 2>&1 || base=1
    # движок отказал — файл он не менял: бэкап не нужен, снимаем (иначе остаётся
    # осиротевший .bak, а caller печатает «бэкап: …»)
    casc_compose_insert "$cf" "$cn" "$@" || { rm -f "$COMPOSE_BAK"; COMPOSE_BAK=""; return 1; }
    for item in "$@"; do
        grep -qF -- "- ${item}" "$cf" || { casc_compose_undo "$cf" "$COMPOSE_BAK" "Вставленный айтем не обнаружился в compose"; return 1; }
    done
    casc_compose_valid "$cf" "$base" >/dev/null 2>&1; rc=$?
    case "$rc" in
        1)  casc_compose_undo "$cf" "$COMPOSE_BAK" "Итоговый compose не прошёл валидацию"; return 1 ;;
        3)  casc_compose_undo "$cf" "$COMPOSE_BAK" "Compose был битый ЕЩЁ ДО правки (docker compose config уже ругался), а парсера YAML (python3-yaml) нет — итог не проверить"; return 1 ;;
        2)  info "Итоговый YAML провалидировать нечем (нет docker compose и python3-yaml) — проверь руками: docker compose -f ${cf} config -q" ;;
    esac
    return 0
}

# ═══════════════════ B) гео-файлы ═══════════════════
casc_geo_files(){
    step "Установка/обновление гео-файлов"
    [[ "$(id -u)" -eq 0 ]] || { warn "Нужен root."; return 1; }
    casc_require_env || return 1
    mkdir -p "$ASSETS_DIR"

    # asset-каталог, куда Xray реально читает geodata (через определённый контейнер)
    local ASSET
    ASSET="$(docker exec "$NODE_CONTAINER" sh -lc 'p="$XRAY_LOCATION_ASSET"; [ -z "$p" ] && p=$(dirname "$(find / -name geosite.dat 2>/dev/null | head -1)"); echo "$p"' 2>/dev/null || true)"
    [[ -z "$ASSET" || "$ASSET" == "." ]] && ASSET=/usr/local/share/xray
    info "Xray asset dir = $ASSET  (контейнер: $NODE_CONTAINER)"

    # скачивание
    local ok_all=1
    _dl(){ local url="$1" dest="$2" tmp; tmp="$(mktemp "${dest}.XXXXXX")"
        if curl -fsSL --retry 3 --retry-delay 5 -o "$tmp" "$url" && [[ -s "$tmp" ]]; then
            cat "$tmp" > "$dest"; rm -f "$tmp"; echo -e "  ${C_G}[OK]${C_0} $(basename "$dest") ($(stat -c%s "$dest") B)"
        else rm -f "$tmp"; echo -e "  ${C_R}[X]${C_0} FAIL $(basename "$dest")"; ok_all=0; fi; }
    info "Качаю списки…"
    _dl "$GEOIP_URL"   "$ASSETS_DIR/russia_geoip.dat"
    _dl "$GEOSITE_URL" "$ASSETS_DIR/russia_geosite.dat"
    _dl "$ZAPRET_URL"  "$ASSETS_DIR/zapret.dat"
    [[ "$ok_all" -eq 1 ]] || { warn "Часть файлов не скачалась."; return 1; }

    # патч compose (3 отдельных маунта, родные не трогаем) — идемпотентно.
    # Сервис в compose ищем по ИМЕНИ контейнера ИЛИ по типовым (remnanode/xray-node/marzban-node).
    # Успех = айтемы вставлены И итоговый compose валиден (casc_compose_patch:
    # бэкап → правка → docker compose config; при провале файл возвращается).
    local CF="$COMPOSE_FILE"
    if grep -qF "$ASSET/russia_geosite.dat" "$CF"; then
        warn "Маунты уже прописаны — пропускаю патч."
    else
        local geo_items
        geo_items=(
            "${ASSETS_DIR}/russia_geoip.dat:${ASSET}/russia_geoip.dat:ro"
            "${ASSETS_DIR}/russia_geosite.dat:${ASSET}/russia_geosite.dat:ro"
            "${ASSETS_DIR}/zapret.dat:${ASSET}/zapret.dat:ro"
        )
        if casc_compose_patch "$CF" "$NODE_CONTAINER" "${geo_items[@]}"; then
            ok "Маунты добавлены (бэкап: ${COMPOSE_BAK})."
        else
            warn "Не удалось вставить маунты авто-патчем (нестандартный либо невалидный compose) — файл не изменён${COMPOSE_BAK:+ (восстановлен из бэкапа: ${COMPOSE_BAK})}."
            echo -e "  ${C_GR}Добавь вручную в volumes сервиса ноды:${C_0}"
            echo -e "    - ${ASSETS_DIR}/russia_geoip.dat:${ASSET}/russia_geoip.dat:ro"
            echo -e "    - ${ASSETS_DIR}/russia_geosite.dat:${ASSET}/russia_geosite.dat:ro"
            echo -e "    - ${ASSETS_DIR}/zapret.dat:${ASSET}/zapret.dat:ro"
            return 1
        fi
    fi

    info "Пересоздаю контейнер (bind-mounts применяются при пересоздании)…"
    casc_dc up -d --force-recreate "$NODE_CONTAINER" 2>/dev/null || casc_dc up -d --force-recreate
    # проверка
    if docker exec "$NODE_CONTAINER" sh -lc "grep -aoiq ru-blocked '$ASSET/russia_geosite.dat'" 2>/dev/null; then
        ok "russia_geosite.dat (ru-blocked) примонтирован."
    else
        warn "В $ASSET/russia_geosite.dat не нашёл ru-blocked — проверь docker inspect $NODE_CONTAINER."
    fi
    casc_env_set XRAY_ASSET "$ASSET"
    echo -e "  ${C_GR}Ссылки в роутинге: ext:russia_geosite.dat:<cat>, ext:russia_geoip.dat:<cat>, ext:zapret.dat:<cat>${C_0}"
}

# ═══════════════════ C) автообновление (systemd) ═══════════════════
casc_autoupdate(){
    step "Автообновление гео (systemd-таймер)"
    [[ "$(id -u)" -eq 0 ]] || { warn "Нужен root."; return 1; }
    casc_require_env || return 1

    local UPD="$NODE_DIR/update-geo.sh"
    # генерируемый скрипт САМ определяет compose-команду и контейнер (на случай их смены).
    cat > "$UPD" <<UPD_EOF
#!/usr/bin/env bash
set -euo pipefail
ASSETS="$ASSETS_DIR"
NODE_DIR="$NODE_DIR"
COMPOSE_FILE="$COMPOSE_FILE"
CONTAINER="$NODE_CONTAINER"
GEOIP_URL="$GEOIP_URL"; GEOSITE_URL="$GEOSITE_URL"; ZAPRET_URL="$ZAPRET_URL"

# определить docker compose (v2/v1)
if docker compose version >/dev/null 2>&1; then DC="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then DC="docker-compose"
else echo "[geo] no docker compose" >&2; exit 1; fi

mkdir -p "\$ASSETS"; changed=0; fail=0
dl(){ local url="\$1" dest="\$2" tmp; tmp="\$(mktemp "\${dest}.XXXXXX")"
  if curl -fsSL --retry 3 --retry-delay 5 -o "\$tmp" "\$url" && [ -s "\$tmp" ]; then
    if [ ! -f "\$dest" ] || ! cmp -s "\$tmp" "\$dest"; then cat "\$tmp" > "\$dest"; rm -f "\$tmp"
      echo "[geo] updated \$(basename "\$dest")"; changed=1
    else rm -f "\$tmp"; echo "[geo] unchanged \$(basename "\$dest")"; fi
  else rm -f "\$tmp"; echo "[geo] FAILED \$url" >&2; fail=1; fi; }
dl "\$GEOIP_URL"   "\$ASSETS/russia_geoip.dat"
dl "\$GEOSITE_URL" "\$ASSETS/russia_geosite.dat"
dl "\$ZAPRET_URL"  "\$ASSETS/zapret.dat"
if [ "\$changed" -eq 1 ]; then
  ( cd "\$NODE_DIR" && \$DC -f "\$COMPOSE_FILE" restart "\$CONTAINER" 2>/dev/null || \$DC -f "\$COMPOSE_FILE" restart )
  echo "[geo] restarted"
else echo "[geo] nothing changed"; fi
[ "\$fail" -eq 0 ] || exit 1
UPD_EOF
    chmod +x "$UPD"

    cat > /etc/systemd/system/remnanode-geo.service <<SVC_EOF
[Unit]
Description=Update geo/zapret lists for node
After=network-online.target docker.service
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=${UPD}
SVC_EOF

    cat > /etc/systemd/system/remnanode-geo.timer <<'TMR_EOF'
[Unit]
Description=Periodic geo/zapret list update for node
[Timer]
OnBootSec=10min
OnCalendar=*-*-* 04,16:00:00
RandomizedDelaySec=30min
Persistent=true
[Install]
WantedBy=timers.target
TMR_EOF

    systemctl daemon-reload
    systemctl enable --now remnanode-geo.timer
    ok "Таймер установлен (обновление в 04:00 и 16:00)."
    echo -e "  ${C_GR}update-geo.sh: ${UPD} (сам определяет compose и контейнер)${C_0}"
    echo -e "  ${C_GR}Проверка: systemctl list-timers remnanode-geo.timer${C_0}"
    echo -e "  ${C_GR}Логи:     journalctl -u remnanode-geo.service${C_0}"
}

# ═══════════════════ D) всё сразу ═══════════════════
casc_full(){
    step "Полная каскадная установка (A+B+C)"
    ask_yn "Установить ss-zapret2, гео-файлы и автообновление подряд?" Y || { info "Отменено."; return 0; }
    casc_install_zapret || { warn "ss-zapret2 не установлен — прерываю."; return 1; }
    casc_geo_files       || { warn "Гео-файлы не установлены — прерываю."; return 1; }
    casc_autoupdate      || { warn "Автообновление не настроено."; return 1; }
    echo; ok "Каскадная настройка завершена."
}

# ═══════════════════ Примеры конфига (вывод в терминал, значения из env) ═══════════════════
casc_ex_inbound(){
    step "Пример: вход (gRPC-Reality) + запрет (zapret-out)"
    local pass port; pass="$(casc_env_get SS_PASSWORD)"; port="$(casc_env_get SS_PORT)"
    [[ -z "$pass" ]] && pass="<SS_PASSWORD — сначала установи ss-zapret2>"
    [[ -z "$port" ]] && port=8388
    cat <<JSON
$(echo -e "${C_GR}// inbound: один VLESS gRPC+Reality вход${C_0}")
"inbounds": [{
  "tag": "gRPC-RU", "port": 443, "protocol": "vless",
  "settings": { "clients": [], "decryption": "none" },
  "sniffing": { "enabled": true, "destOverride": ["http","tls","quic"] },
  "streamSettings": {
    "network": "grpc", "security": "reality",
    "grpcSettings": { "multiMode": true, "serviceName": "cdn.media.global" },
    "realitySettings": {
      "dest": "/dev/shm/nginx.sock", "xver": 1, "show": false,
      "shortIds": ["<SHORT_ID>"],
      "privateKey": "<REALITY_PRIVATE_KEY>",
      "serverNames": ["<YOUR_SNI>"]
    }
  }
}]

$(echo -e "${C_GR}// outbound: локальный обход через ss-zapret2${C_0}")
{
  "tag": "zapret-out", "protocol": "shadowsocks",
  "settings": { "servers": [{
    "address": "127.0.0.1", "port": ${port},
    "method": "chacha20-ietf-poly1305",
    "password": "${pass}"
  }]},
  "streamSettings": { "network": "tcp", "security": "none" }
}
JSON
}

casc_ex_routing(){
    step "Пример: роутинг (каскад с приоритетами)"
    cat <<JSON
$(echo -e "${C_GR}// Порядок ВАЖЕН: BLOCK и DIRECT идут ДО заграничного выхода.${C_0}")
$(echo -e "${C_GR}// Не попало ни в одно правило -> первый outbound (freedom = DIRECT).${C_0}")
$(echo -e "${C_GR}// russia_geosite.dat -> ТОЛЬКО в \"domain\":[…], russia_geoip.dat -> ТОЛЬКО в \"ip\":[…]:${C_0}")
$(echo -e "${C_GR}// перепутать файл = Xray падает на старте (illegal domain rule / EOF).${C_0}")
"routing": {
  "domainStrategy": "IPIfNonMatch",
  "rules": [
    $(echo -e "${C_GR}// 1) мусор и слежка -> BLOCK${C_0}")
    { "type":"field", "protocol":["bittorrent"], "outboundTag":"BLOCK" },
    { "type":"field", "domain":["ext:russia_geosite.dat:category-ads-all","ext:russia_geosite.dat:category-ads-and-telemetry"], "outboundTag":"BLOCK" },
    { "type":"field", "domain":["ext:russia_geosite.dat:win-spy"], "outboundTag":"BLOCK" },
    { "type":"field", "ip":["geoip:private","ext:russia_geoip.dat:tor"], "outboundTag":"BLOCK" },

    $(echo -e "${C_GR}// 2) YouTube/Discord + QUIC -> локальный zapret (обход на ноде)${C_0}")
    { "type":"field", "domain":["ext:russia_geosite.dat:youtube","ext:russia_geosite.dat:discord"], "outboundTag":"zapret-out" },
    { "type":"field", "network":"udp", "port":"19294-19344,50000-50100", "outboundTag":"zapret-out" },

    $(echo -e "${C_GR}// 3) российское -> напрямую (по доменам и по IP)${C_0}")
    { "type":"field", "domain":["ext:russia_geosite.dat:yandex","ext:russia_geosite.dat:mailru","ext:russia_geosite.dat:vk","ext:russia_geosite.dat:ok","ext:russia_geosite.dat:sber","ext:russia_geosite.dat:sberbank","ext:russia_geosite.dat:rutube","ext:russia_geosite.dat:kinopoisk","ext:russia_geosite.dat:category-retail-ru","ext:russia_geosite.dat:category-gov-ru","ext:russia_geosite.dat:ru-available-only-inside"], "outboundTag":"DIRECT" },
    { "type":"field", "ip":["ext:russia_geoip.dat:yandex","ext:russia_geoip.dat:ru-whitelist"], "outboundTag":"DIRECT" },

    $(echo -e "${C_GR}// 4) заблокированное и «не обслуживающее RU-IP» -> заграничный выход${C_0}")
    { "type":"field", "domain":["ext:russia_geosite.dat:tiktok","ext:russia_geosite.dat:telegram","ext:russia_geosite.dat:google-gemini","ext:russia_geosite.dat:openai","ext:russia_geosite.dat:instagram","ext:russia_geosite.dat:facebook","ext:russia_geosite.dat:twitter","ext:russia_geosite.dat:netflix","ext:russia_geosite.dat:rutracker","ext:russia_geosite.dat:ru-blocked","ext:zapret.dat:zapret","ext:zapret.dat:zapret-zapad"], "outboundTag":"OUT-NL" },
    { "type":"field", "ip":["ext:russia_geoip.dat:telegram","ext:russia_geoip.dat:facebook","ext:russia_geoip.dat:twitter","ext:russia_geoip.dat:netflix","ext:russia_geoip.dat:ru-blocked"], "outboundTag":"OUT-NL" },

    $(echo -e "${C_GR}// 5) по портам inbound: какой порт выбрал клиент — такая страна.${C_0}")
    $(echo -e "${C_GR}// Вместо яруса 4, если страны раздают портами; outboundTag обязаны существовать.${C_0}")
    { "type":"field", "inboundTag":["VLESS-TCP-RE-29443"], "outboundTag":"PROXY-PL" },
    { "type":"field", "inboundTag":["VLESS-TCP-RE-29444"], "outboundTag":"PROXY-NL" },
    { "type":"field", "inboundTag":["VLESS-TCP-RE-29445"], "outboundTag":"PROXY-SE" }
  ]
}
JSON
    # справка по категориям: снято с релизов 21.11.2026 (runetfreedom + kutovoys);
    # магазинные категории перепроверены парсером .dat 04.12.2026 (wildberries появился апстримом после 21.11)
    echo
    echo -e "  ${C_GR}Имена в файлах лежат в ВЕРХНЕМ регистре; ext:/geoip: матчатся без учёта регистра — пишем строчными.${C_0}"
    echo -e "  ${C_GR}russia_geosite.dat -> только в domain-правилах, russia_geoip.dat -> только в ip-правилах (жилой инцидент: retail в geoip уронил ядро EOF).${C_0}"
    echo -e "  ${C_GR}geoip:x без ext: — это ТОЛЬКО штатный geoip.dat (yandex/tor/ru-whitelist там НЕТ) — нашим категориям нужен ext:russia_geoip.dat (инцидент: голый geoip:yandex уронил ядро).${C_0}"
    echo -e "  ${C_GR}ru-blocked-all (~700k доменов) мощнее ru-blocked, но тяжелее на матчинг; win-update/win-extra НЕ блокируем по умолчанию.${C_0}"
    echo -e "  ${C_GR}Магазины РФ (кандидаты в DIRECT): category-ecommerce-ru — маркетплейсы и объявления${C_0}"
    echo -e "  ${C_GR}(ozon + весь wb-зоопарк, avito, auto.ru, drom, cian, funpay); category-retail-ru — розничные сети${C_0}"
    echo -e "  ${C_GR}(X5/пятёрочка, магнит, лента, мвидео, dns, citilink, ростикс…). АЛИЭКСПРЕСС там НЕТ:${C_0}"
    echo -e "  ${C_GR}aliexpress.ru/.com — в alibaba (весь зоопарк taobao/tmall/alipay/alicdn) и category-cn-expat.${C_0}"
    echo
    echo -e "${C_C}russia_geosite.dat${C_0} — 1500+ категорий: весь v2fly community (google, youtube, openai,"
    echo -e "  instagram, steam, nvidia, reddit, twitch, spotify, microsoft, apple, …) + спец-категории:"
    echo -e "  ru-blocked · ru-blocked-all · ru-available-only-inside · category-ads-all ·"
    echo -e "  category-ads-and-telemetry · category-ecommerce-ru · category-retail-ru ·"
    echo -e "  category-gov-ru · google-gemini · antifilter-download ·"
    echo -e "  antifilter-download-community · win-spy · win-update · win-extra"
    echo -e "${C_C}russia_geoip.dat${C_0} — 266 записей: все страны (ru, by, kz, ua, …) + сетевые наборы:"
    echo -e "  yandex · google · telegram · facebook · twitter · netflix · cloudflare · cloudfront ·"
    echo -e "  fastly · ddos-guard · tor · private · ru-blocked · ru-blocked-community · ru-whitelist · re-filter"
    echo -e "${C_C}zapret.dat${C_0} — 2 категории: zapret (всё, заблокированное РКН) ·"
    echo -e "  zapret-zapad (ресурсы, не обслуживающие RU-IP — им нужен зарубежный выход)"
    echo
    echo -e "  ${C_GR}Полный живой список v2fly-категорий: github.com/v2fly/domain-list-community${C_0}"
}

casc_ex_full(){
    step "Пример: полный каскадный конфиг"
    local pass port; pass="$(casc_env_get SS_PASSWORD)"; port="$(casc_env_get SS_PORT)"
    [[ -z "$pass" ]] && pass="<SS_PASSWORD>"; [[ -z "$port" ]] && port=8388
    echo -e "  ${C_GR}Секреты (SS_PASSWORD) подставлены из env; Reality-ключи/UUID/выходы — плейсхолдеры.${C_0}"
    echo -e "  ${C_GR}Один вход (gRPC-RU) + DIRECT/BLOCK/zapret-out/OUT-NL + каскадный роутинг.${C_0}\n"
    cat <<JSON
{
  "log": { "loglevel": "warning" },
  "dns": { "servers": [{ "address":"https://dns.google/dns-query", "skipFallback":false }], "queryStrategy":"UseIPv4" },
  "inbounds": [{
    "tag":"gRPC-RU", "port":443, "protocol":"vless",
    "settings":{"clients":[],"decryption":"none"},
    "sniffing":{"enabled":true,"destOverride":["http","tls","quic"]},
    "streamSettings":{"network":"grpc","security":"reality",
      "grpcSettings":{"multiMode":true,"serviceName":"cdn.media.global"},
      "realitySettings":{"dest":"/dev/shm/nginx.sock","xver":1,"show":false,
        "shortIds":["<SHORT_ID>"],"privateKey":"<REALITY_PRIVATE_KEY>","serverNames":["<YOUR_SNI>"]}}
  }],
  "outbounds": [
    { "tag":"DIRECT","protocol":"freedom" },
    { "tag":"BLOCK","protocol":"blackhole" },
    { "tag":"zapret-out","protocol":"shadowsocks",
      "settings":{"servers":[{"address":"127.0.0.1","port":${port},"method":"chacha20-ietf-poly1305","password":"${pass}"}]},
      "streamSettings":{"network":"tcp","security":"none"} },
    { "tag":"OUT-NL","protocol":"vless",
      "settings":{"address":"<EXIT_HOST>","port":443,"id":"<UUID>","flow":"xtls-rprx-vision","encryption":"none"},
      "streamSettings":{"network":"tcp","security":"reality",
        "realitySettings":{"shortId":"<EXIT_SHORT_ID>","publicKey":"<EXIT_PUBKEY>","serverName":"<EXIT_HOST>","fingerprint":"firefox"}} }
  ],
  "routing": {
    "domainStrategy":"IPIfNonMatch",
    "rules": [
      { "type":"field","protocol":["bittorrent"],"outboundTag":"BLOCK" },
      { "type":"field","domain":["ext:russia_geosite.dat:category-ads-all","ext:russia_geosite.dat:category-ads-and-telemetry"],"outboundTag":"BLOCK" },
      { "type":"field","domain":["ext:russia_geosite.dat:win-spy"],"outboundTag":"BLOCK" },
      { "type":"field","ip":["geoip:private","ext:russia_geoip.dat:tor"],"outboundTag":"BLOCK" },
      { "type":"field","domain":["ext:russia_geosite.dat:youtube","ext:russia_geosite.dat:discord"],"outboundTag":"zapret-out" },
      { "type":"field","network":"udp","port":"19294-19344,50000-50100","outboundTag":"zapret-out" },
      { "type":"field","domain":["ext:russia_geosite.dat:yandex","ext:russia_geosite.dat:mailru","ext:russia_geosite.dat:vk","ext:russia_geosite.dat:ok","ext:russia_geosite.dat:sber","ext:russia_geosite.dat:sberbank","ext:russia_geosite.dat:rutube","ext:russia_geosite.dat:kinopoisk","ext:russia_geosite.dat:category-retail-ru","ext:russia_geosite.dat:category-gov-ru","ext:russia_geosite.dat:ru-available-only-inside"],"outboundTag":"DIRECT" },
      { "type":"field","ip":["ext:russia_geoip.dat:yandex","ext:russia_geoip.dat:ru-whitelist"],"outboundTag":"DIRECT" },
      { "type":"field","domain":["ext:russia_geosite.dat:tiktok","ext:russia_geosite.dat:telegram","ext:russia_geosite.dat:google-gemini","ext:russia_geosite.dat:openai","ext:russia_geosite.dat:instagram","ext:russia_geosite.dat:facebook","ext:russia_geosite.dat:twitter","ext:russia_geosite.dat:netflix","ext:russia_geosite.dat:rutracker","ext:russia_geosite.dat:ru-blocked","ext:zapret.dat:zapret","ext:zapret.dat:zapret-zapad"],"outboundTag":"OUT-NL" },
      { "type":"field","ip":["ext:russia_geoip.dat:telegram","ext:russia_geoip.dat:facebook","ext:russia_geoip.dat:twitter","ext:russia_geoip.dat:netflix","ext:russia_geoip.dat:ru-blocked"],"outboundTag":"OUT-NL" }
    ]
  }
}
JSON
    echo
    echo -e "  ${C_GR}Справка по ВСЕМ категориям трёх гео-файлов — пункт меню 6 («Пример: роутинг»).${C_0}"
    echo -e "  ${C_GR}RU-выход яруса 2: zapret-out (локальный ss-zapret2, ставит пункт 1) ИЛИ out-ru (удалённая RU-нода) — жилой профиль.${C_0}"
}

# ─────────────── меню ───────────────
cascade_menu(){
cat <<EOF

$(echo -e "${C_C}")╔═══════════════════════════════════════╗
║  Каскадная настройка RU-ноды          ║
╠═══════════════════════════════════════╣
║  ── Установка ──                      ║
║  1) Установить ss-zapret2 (запрет)    ║
║  2) Установить/обновить гео-файлы     ║
║  3) Автообновление гео (systemd)      ║
║  4) Полная установка (всё сразу)      ║
╠═══════════════════════════════════════╣
║  ── Примеры конфигов ──               ║
║  5) Пример: вход + запрет             ║
║  6) Пример: роутинг                   ║
║  7) Пример: полный конфиг             ║
╠═══════════════════════════════════════╣
║  ── Диагностика ──                    ║
║  8) Проверить окружение (диагностика) ║
║  9) Указать путь/контейнер вручную    ║
╠═══════════════════════════════════════╣
║  0) Назад                             ║
╚═══════════════════════════════════════╝$(echo -e "${C_0}")
EOF
}

cascade_run(){
    while true; do
        cascade_menu
        local c; ask "Выбор" c ""
        case "$c" in
            1) casc_install_zapret ;;
            2) casc_geo_files ;;
            3) casc_autoupdate ;;
            4) casc_full ;;
            5) casc_ex_inbound ;;
            6) casc_ex_routing ;;
            7) casc_ex_full ;;
            8) casc_show_detect ;;
            9) casc_set_manual ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
    done
}
