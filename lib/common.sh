#!/usr/bin/env bash
# lib/common.sh — общие функции для всех модулей APERTURE NODE.
# Подключается через source в начале каждого стейджа и в активаторе.

# ── Цвета ────────────────────────────────────────────────────────────
C_R='\033[0;31m'; C_G='\033[0;32m'; C_Y='\033[1;33m'
C_B='\033[0;34m'; C_C='\033[0;36m'; C_GR='\033[0;90m'; C_0='\033[0m'

# ── Логирование ──────────────────────────────────────────────────────
info(){ echo -e "${C_B}[*]${C_0} $*"; }
ok(){   echo -e "${C_G}[OK]${C_0} $*"; }
warn(){ echo -e "${C_Y}[!]${C_0} $*"; }
err(){  echo -e "${C_R}[ERR]${C_0} $*" >&2; }
die(){  echo -e "${C_R}[ERR]${C_0} $*" >&2; exit 1; }
step(){ echo -e "\n${C_C}━━━ $* ━━━${C_0}"; }

# ── Интерактив ───────────────────────────────────────────────────────
# ask "Вопрос" varname [default]
# Локалы ask — ТОЛЬКО с __-префиксом: результат пишется в переменную
# КОЛЛЕРА по имени (printf -v), и «обычное» имя (ans/def/…) затенялось бы
# local-строкой здесь — коллер с тем же именем ловил unbound variable под
# set -u (BUG-28: selfsteal умирал «ans: unbound variable» в decoy_choose).
# Передавать сюда __-имена нельзя — это зарезервировано за самим ask.
ask(){
    local __prompt="$1" __var="$2" __def="${3:-}"
    local __hint=""; [[ -n "$__def" ]] && __hint=" [${__def}]"
    local __ans
    read -rp "$(echo -e "${C_G}[?]${C_0} ${C_Y}${__prompt}${__hint}:${C_0} ")" __ans
    __ans="${__ans:-$__def}"
    printf -v "$__var" '%s' "$__ans"
}
# ask_yn "Вопрос?" [Y|N]  → 0=да, 1=нет
ask_yn(){
    local __prompt="$1" __def="${2:-Y}" __ans
    local __hint="[y/N]"; [[ "$__def" =~ ^[Yy] ]] && __hint="[Y/n]"
    read -rp "$(echo -e "${C_G}[?]${C_0} ${C_Y}${__prompt} ${__hint}:${C_0} ")" __ans
    __ans="${__ans:-$__def}"
    [[ "$__ans" =~ ^[Yy] ]]
}

# ── Базовые проверки ─────────────────────────────────────────────────
need_root(){ [[ $EUID -eq 0 ]] || die "Запускать от root."; }

# Поддерживаемые: Debian 12/13 (bookworm/trixie), Ubuntu 22.04/24.04 (jammy/noble)
detect_os(){
    [[ -r /etc/os-release ]] || die "Не найден /etc/os-release."
    . /etc/os-release
    OS_ID="${ID:-}"; OS_CODENAME="${VERSION_CODENAME:-}"
    case "$OS_ID:$OS_CODENAME" in
        debian:bookworm|debian:trixie) OS_FAMILY="debian" ;;
        ubuntu:jammy|ubuntu:noble)     OS_FAMILY="ubuntu" ;;
        *) die "ОС не поддерживается: ${OS_ID} ${OS_CODENAME}. Нужны Debian 12/13 или Ubuntu 22.04/24.04." ;;
    esac
    ok "ОС: ${PRETTY_NAME:-$OS_ID $OS_CODENAME} (${OS_FAMILY})"
}

# ── ДОСКОНАЛЬНЫЙ чек зависимостей ────────────────────────────────────
# Базовые утилиты, нужные инструменту повсеместно. Ставит чего нет.
# PATH у piped-инсталла (`bash <(curl…)`) может не содержать sbin —
# поэтому наличие проверяем ещё и по абсолютным путям (ufw живёт в /usr/sbin).
_have_bin(){
    command -v "$1" >/dev/null 2>&1 \
        || [[ -x "/usr/sbin/$1" || -x "/usr/bin/$1" || -x "/sbin/$1" || -x "/bin/$1" ]]
}
APT_UPDATED=0
# Живучесть apt (аудит надёжности установки пакетов): на свежей VPS первые
# минуты dpkg-lock держат unattended-upgrades/cloud-init, а сеть к зеркалам
# рвётся. Поэтому каждый вызов apt-get идёт с этими опциями: ждать лок до
# 120с + до 3 ретраев скачиваний. Одна точка правды — APT_TOPTS.
APT_TOPTS=(-o Acquire::Retries=3 -o DPkg::Lock::Timeout=120)
apt_refresh(){
    [[ $APT_UPDATED -eq 1 ]] && return 0
    export DEBIAN_FRONTEND=noninteractive
    local attempt log
    # лог — через mktemp: предсказуемый root-путь в /tmp (….$$.log) — тот же
    # класс дефектов, что BUG-11/KB-13 (symlink-гонка при локальном юзере)
    log="$(mktemp "${TMPDIR:-/tmp}/aperture-apt-update.XXXXXX" 2>/dev/null)" \
        || log="${TMPDIR:-/tmp}/aperture-apt-update.$$.log"
    for attempt in 1 2 3; do
        # -qq глушит прогресс; вывод собираем в лог — пригодится на провале
        if apt-get update "${APT_TOPTS[@]}" -qq >"$log" 2>&1; then
            APT_UPDATED=1; rm -f "$log"; return 0
        fi
        warn "apt-get update: попытка ${attempt}/3 не удалась$([[ $attempt -lt 3 ]] && echo ' — повтор через 10 сек')…"
        [[ $attempt -lt 3 ]] && sleep 10
    done
    # Провал: реальная причина (Could not get lock, 404 зеркала, unmet deps,
    # кончившееся место) должна попасть на экран, а не умереть в -qq.
    err "apt-get update не обновил списки пакетов. Вывод последней попытки:"
    tail -n 15 "$log" >&2 || true
    rm -f "$log"
    # Частичный провал (легла сторонняя репа, базовые обновились): если кеш
    # ещё способен резолвить установки — продолжаем; если нужного пакета там
    # нет, сама установка покажет внятную ошибку вместо безликого die.
    if apt-get -s install apt >/dev/null 2>&1; then
        warn "Часть реп недоступна, но кеш пакетов рабочий — продолжаю без свежего update."
        APT_UPDATED=1
        return 0
    fi
    die "apt-get update провалился. Проверь: не занят ли apt (ps aux | grep -E 'apt|dpkg' — на свежей VPS подожди завершения unattended-upgrades), зеркала в /etc/apt/sources*, место на диске (df -h)."
}
# Тихая установка пакета с живучестью: первая попытка молча (lock-wait +
# ретраи скачиваний), при провале — повтор с ПОЛНЫМ выводом, без -qq и без
# редиректа, чтобы реальная причина осталась на экране (аудит: двойное
# глушение -qq + >/dev/null полностью прятало «Could not get lock»/404).
_apt_install(){ # <pkg...> ; rc=0 — поставилось
    apt-get install -y -qq "${APT_TOPTS[@]}" "$@" >/dev/null 2>&1 && return 0
    warn "Повторяю установку с полным выводом — смотрим причину…"
    apt-get install -y "${APT_TOPTS[@]}" "$@"
}
# ensure_pkg <бинарь> <apt-пакет> [описание]
ensure_pkg(){
    local bin="$1" pkg="$2" desc="${3:-$pkg}"
    if _have_bin "$bin"; then ok "  ${desc} — есть"; return 0; fi
    warn "  ${desc} — нет, ставлю (${pkg})…"
    apt_refresh
    _apt_install "$pkg" \
        || die "Не удалось установить ${pkg} — см. вывод выше. Если apt занят (ps aux | grep -E 'apt|dpkg') — подожди и перезапусти; также проверь зеркала и место (df -h)."
    _have_bin "$bin" || die "${pkg} установлен, но ${bin} не найден."
    ok "  ${desc} — установлен"
}
# ensure_dpkg <apt-пакет> [описание] — для пакетов БЕЗ одноимённого бинаря
# (напр. ca-certificates). Проверка через dpkg. Не падает, если не вышло.
ensure_dpkg(){
    local pkg="$1" desc="${2:-$pkg}"
    if dpkg -s "$pkg" >/dev/null 2>&1; then ok "  ${desc} — есть"; return 0; fi
    warn "  ${desc} — нет, ставлю (${pkg})…"
    apt_refresh
    if _apt_install "$pkg"; then
        ok "  ${desc} — установлен"
    else
        warn "  ${desc} не установился (некритично) — продолжаю."
    fi
}
# Ждать освобождения dpkg-lock (unattended-upgrades/cloud-init на свежей VPS).
# Нужно перед ВНЕШНИМИ инсталляторами (get.docker.com): их собственный apt-get
# не умеет DPkg::Lock::Timeout и падает сразу. fuser есть не везде (минимальные
# образы) — тогда не ждём: наш собственный apt всё равно ждёт через APT_TOPTS.
_wait_dpkg_lock(){ # <макс-секунд> ; rc=0 — дождались/нечего ждать
    command -v fuser >/dev/null 2>&1 || return 0
    local deadline=$(( $(date +%s) + ${1:-120} ))
    while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock \
          >/dev/null 2>&1; do
        [[ $(date +%s) -ge $deadline ]] && return 1
        sleep 5
    done
    return 0
}
# Запустить удалённый скрипт ФАЙЛОМ, а не «curl | sh»: скачать в mktemp-файл,
# убедиться, что он непустой и проходит bash -n (обрыв сети или заглушка
# провайдера вместо скрипта не исполняются), исполнить тем же парсером, снять.
# Причина отказа скачивания/проверки — в stderr; rc = код скрипта, 1 — отказ.
run_remote_script(){ # <url> [args…]
    local url="${1:-}"; shift
    [[ -n "$url" ]] || { err "run_remote_script: не задан URL скрипта."; return 1; }
    local tmp
    tmp="$(mktemp "${TMPDIR:-/tmp}/aperture-remote.XXXXXX")" \
        || { err "Не создать временный файл для скрипта ${url}."; return 1; }
    # Как fetch в m.sh: для https-адресов — только HTTPS и по редиректам (скрипт
    # исполняется от root). Лимит и ретраи — на скачивание; сам скрипт исполняется
    # без лимита (установщики долгие).
    local proto=()
    [[ "$url" == https://* ]] && proto=(--proto '=https' --proto-redir '=https')
    if ! curl -fsSL ${proto[@]+"${proto[@]}"} --retry 2 --max-time 60 "$url" -o "$tmp"; then
        rm -f "$tmp"; err "Скрипт не скачался: ${url}"; return 1
    fi
    if [[ ! -s "$tmp" ]]; then
        rm -f "$tmp"; err "Скачанный скрипт пуст: ${url}"; return 1
    fi
    local syn
    if ! syn="$(bash -n "$tmp" 2>&1)"; then
        rm -f "$tmp"; err "Скачанный скрипт не проходит проверку синтаксиса (bash -n): ${url} — ${syn%%$'\n'*}"; return 1
    fi
    local rc=0
    # В subshell со своими ловушками: tmp-файл снимается и при обрыве по INT/TERM
    # (EXIT-ловушка родителя на сигнале не гарантирована).
    (
        __rr_cleanup(){ rm -f -- "$tmp"; }
        trap __rr_cleanup EXIT
        trap '__rr_cleanup; exit 130' INT
        trap '__rr_cleanup; exit 143' TERM
        bash "$tmp" "$@"
    ) || rc=$?
    rm -f "$tmp"   # страховка после subshell
    return "$rc"
}
# Docker отдельно (не из apt-бинаря, а через офиц.скрипт если нет)
ensure_docker(){
    if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
        ok "  docker + compose — есть"; return 0
    fi
    warn "  docker — нет, ставлю через get.docker.com…"
    apt_refresh
    # Инсталлер docker запускает СВОЙ apt-get без Lock::Timeout — лок ждём сами,
    # иначе dpkg-lock от unattended-upgrades роняет установку docker целиком.
    _wait_dpkg_lock 120 || warn "  dpkg-lock не освободился за 120с — пробую всё равно."
    # Скрипт get.docker.com — файлом (run_remote_script, не «curl | sh»); вывод
    # собираем в лог: на провале показываем хвост — реальная причина на экране.
    local dlog
    dlog="$(mktemp)" || die "Не создать временный лог установки docker (mktemp)."
    if ! run_remote_script https://get.docker.com >"$dlog" 2>&1; then
        err "Установка docker провалилась. Вывод (хвост):"
        tail -n 15 "$dlog" >&2 || true
        rm -f "$dlog"
        die "Не удалось поставить docker через get.docker.com — проверь сеть к get.docker.com и download.docker.com и запусти повторно."
    fi
    rm -f "$dlog"
    docker compose version >/dev/null 2>&1 || die "docker есть, но 'docker compose' не работает."
    systemctl enable --now docker >/dev/null 2>&1 || true
    ok "  docker + compose — установлен"
}

# Полная проверка всех зависимостей инструмента (вызывается стейджами).
# Аргументы: список «профилей» — base, certs, media, docker, jq, ufw,
# logrotate, fail2ban
deps_check(){
    step "Проверка зависимостей"
    local profiles=("$@"); [[ ${#profiles[@]} -eq 0 ]] && profiles=(base)
    for p in "${profiles[@]}"; do
        case "$p" in
            base)
                ensure_pkg curl curl "curl"
                ensure_pkg wget wget "wget"
                ensure_pkg openssl openssl "openssl"
                ensure_pkg ss iproute2 "iproute2 (ss)"
                ensure_dpkg ca-certificates "ca-certificates"
                # xz — распаковка бандла сайта StreamHub (.tar.xz) в mask.sh;
                # на чистой ноде его нет → tar -xJf падал после скачивания 400+ МБ
                ensure_pkg xz xz-utils "xz (распаковка бандла сайта)"
                # python3 — рендер заглушек decoys (подстановка плейсхолдеров)
                ensure_pkg python3 python3 "python3 (рендер заглушек)"
                ;;
            jq)     ensure_pkg jq jq "jq (парсер пресетов)";;
            media)  ensure_pkg ffmpeg ffmpeg "ffmpeg (нарезка HLS)";;
            certs)
                ensure_pkg certbot certbot "certbot"
                # pip — нужен для плагина certbot-dns-gcore (метод 3)
                ensure_pkg pip3 python3-pip "python3-pip"
                # python3-certbot-dns-cloudflare — для CF метода
                if ! python3 -c 'import certbot_dns_cloudflare' >/dev/null 2>&1; then
                    warn "  certbot-dns-cloudflare — нет, ставлю…"
                    apt_refresh
                    if _apt_install python3-certbot-dns-cloudflare; then
                        ok "  certbot-dns-cloudflare — установлен"
                    else
                        warn "  Не удалось поставить dns-cloudflare (нужно только для CF-метода) — см. вывод выше."
                    fi
                else ok "  certbot-dns-cloudflare — есть"; fi
                ;;
            docker) ensure_docker;;
            ufw)    ensure_pkg ufw ufw "ufw (firewall)";;
            # ipset — наборы подсетей AntiScanner (hash:net): тысячи deny-правил
            # в user.rules ufw не масштабируются (список сканеров ~2000 подсетей)
            ipset)  ensure_pkg ipset ipset "ipset (наборы подсетей AntiScanner)";;
            logrotate) ensure_pkg logrotate logrotate "logrotate (ротация логов)";;
            fail2ban)
                # ВНИМАНИЕ: бинаря "fail2ban" в пакете НЕТ (Debian/Ubuntu
                # ставят только fail2ban-client/server/regex) — чекаем client.
                ensure_pkg fail2ban-client fail2ban "fail2ban (brute-force защита SSH)"
                # backend=systemd читает журнал через python3-systemd;
                # Debian 13 (trixie) убрал его из Recommends fail2ban — ставим явно
                ensure_dpkg python3-systemd "python3-systemd (журнал для fail2ban)"
                ;;
            *) warn "  неизвестный профиль зависимостей: $p";;
        esac
    done
    ok "Зависимости готовы."
}

# ── Прочие helpers ───────────────────────────────────────────────────
# extract_base_domain sub.example.com → example.com (грубо, для 2-уровневых TLD)
extract_base_domain(){
    local d="$1"
    echo "$d" | awk -F. '{ if (NF>=2) print $(NF-1)"."$NF; else print $0 }'
}
# валидация IPv4
is_ipv4(){ [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=.; local -a o=($1); for n in "${o[@]}"; do ((n<=255)) || return 1; done; }
# порт занят?
port_busy(){ ss -tlnH "( sport = :$1 )" 2>/dev/null | grep -q .; }

# Порт слушает НАША нода (remnanode Up + NODE_PORT=порт)? — признак
# идемпотентной переустановки поверх живой ноды: порт менять НЕ надо,
# compose up -d пересоздаст контейнер на нём же. Чужой процесс → false.
remnanode_owns_port(){
    docker ps --filter name=remnanode --filter status=running --format '{{.ID}}' 2>/dev/null | grep -q . \
        || return 1
    docker inspect remnanode --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
        | grep -qx "NODE_PORT=$1"
}

# ── Lockout-гвард SSH: общий для всех, кто включает ufw ─────────────────
# fw_ssh_ports [<порт>] → порты SSH, которые нужно открыть (по строке в stdout),
# с гвардом ДО единого правила. Открыть всё, где процесс sshd РЕАЛЬНО слушает
# (ss -ltnp): одна проверка «выбранный порт кто-то слушает» пропускала чужой
# процесс на :22 при sshd на 2222 (запуск из веб-консоли) — и нода запиралась
# после enable. Если sshd в списке нет (ssh через сокет systemd — слушает PID 1),
# берётся выбранный порт: аргумент, иначе NI_SSH_PORT, иначе SSH_CONNECTION
# (сессия оператора), иначе 22 — и он обязан слушаться. Пустой слушатель
# неинтерактивно = die, в интерактиве — подтверждение (ask_yn, дефолт N).
# Гвард зовут в командной подстановке — rc обязаны проверять:
#   list="$(fw_ssh_ports)" || die "…"
fw_ssh_ports(){   # <порт-по-умолчанию> (опц.)
    local port="${1:-}" sp
    [[ "$port" =~ ^[0-9]+$ ]] || port="${NI_SSH_PORT:-${SSH_CONNECTION:-}}"
    [[ "$port" =~ ^[0-9]+$ ]] || port="${port##* }"
    port="${port:-22}"
    [[ "$port" =~ ^[0-9]+$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) \
        || die "Некорректный SSH-порт: «${port}» (NI_SSH_PORT)."
    port=$((10#$port))   # ведущие нули («0222») — числом, одинаково для ss и ufw
    local -a ports=()
    # Loopback-слушатели sshd пропускаем: обратный туннель (ssh -R) слушает
    # сам sshd, но на 127.0.0.1/[::1] — снаружи порт не виден, это не порт SSH
    # (иначе в ufw открывался лишний «SSH 8080»). Остаются wildcard и публичные.
    while read -r sp; do [[ "$sp" =~ ^[0-9]+$ ]] && ports+=("$sp"); done \
        < <(ss -H -ltnp 2>/dev/null | awk '$0 ~ /"sshd"/ {
                if ($4 ~ /^127\./ || $4 ~ /^\[::1\]/ || $4 ~ /^\[::ffff:127\./) next
                n = split($4, a, ":"); print a[n]
            }' | sort -u)
    if (( ${#ports[@]} == 0 )); then
        if [[ -z "$(ss -H -ltn "sport = :${port}" 2>/dev/null)" ]]; then
            ask_yn "Порт ${port} (SSH) никто не слушает — после включения UFW вход останется только на нём. Всё равно открыть только его?" N \
                || die "Остановлено: задайте фактический порт sshd (ss -ltnp | grep sshd) в NI_SSH_PORT и запустите снова."
        fi
        ports=("$port")
    fi
    printf '%s\n' "${ports[@]}"
}
# Открыть в ufw порты из fw_ssh_ports (каждый с тегом 'SSH'); FW_SSH_LABEL —
# перечень открытых портов для итоговых сообщений. rc=1 — гвард не прошёл или
# правило не встало (тогда включать UFW нельзя: оборвёт доступ).
fw_ssh_allow(){
    local list="" sp
    FW_SSH_LABEL=""
    list="$(fw_ssh_ports)" || return 1
    local -a ports=()
    while read -r sp; do [[ -n "$sp" ]] && ports+=("$sp"); done <<<"$list"
    for sp in "${ports[@]}"; do
        ufw allow "${sp}/tcp" comment 'SSH' >/dev/null 2>&1 \
            || { err "Не удалось открыть SSH-порт ${sp} в ufw — без него включение UFW оборвёт доступ."; return 1; }
    done
    FW_SSH_LABEL="${ports[*]}"
}

# Пути на ноде (единые для всех модулей)
APERTURE_ETC="/opt/panel-configs"
ENV_FILE="${APERTURE_ETC}/deploy.env"
PRESET_DIR="${APERTURE_ETC}/cdn-presets"
CADDY_DIR="/opt/caddy"
HAPROXY_DIR="/opt/haproxy"
NODE_DIR="/opt/remnanode"
WEBROOT="/var/www/html"            # заглушка StreamHub (режим CDN)
STREAM_DIR="${WEBROOT}/stream"
# WAF-режим (stage/waf.sh): магазин-заглушка на unix-сокете
WAF_WEBROOT="/var/www/shop"        # витрина магазина (режим WAF)
CADDY_RUN_DIR="/run/caddy"         # каталог unix-сокета Caddy (WAF)
CADDY_SOCK="${CADDY_RUN_DIR}/site.sock"
