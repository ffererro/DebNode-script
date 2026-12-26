#!/usr/bin/env bash
# stage/node_install.sh — Вкладка «Установка ноды VPN».
# Свой скрипт, написан на основе лучших практик (xxphantom flow, DigneZzZ xray-update/shm,
# идеи vff smoke). API-интеграция с панелью (eGamesAPI) — отложена (soon).
# BBR/оптимизации НЕ дублируются — они в пункте «Оптимизация ноды» (prep_run);
# пункт установки предлагает прогнать их перед стартом.
#
# Конфиг вкладки: /opt/panel-configs/node.env
#   NODE_INSTALL_DIR, NODE_PORT_INST, NODE_SECRET (SECRET_KEY от панели),
#   NODE_INBOUND_PORTS (порты inbound из профиля панели — наружу в ufw),
#   SELFSTEAL_DOMAIN, SELFSTEAL_SOCK, SELFSTEAL_CERT_METHOD, SELFSTEAL_LINEAGE
#
# Selfsteal-сертификаты — в ФИКС-ПУТИ (путь в контейнере ноды одинаков на всех
# нодах): хост /opt/selfsteal/certs/{cert,key}.pem → контейнер /etc/selfsteal/certs.
# Метод выпуска: dns-cloudflare | dns-gcore | dns-bunny | http01 | own.
#
# Зависит от common.sh (цвета, step/info/ok/warn/ask/ask_yn) и — при наличии —
# от casc_detect/prep_run (переиспользуем, не дублируем).

NODEENV="${NODEENV:-${APERTURE_ETC:-/opt/panel-configs}/node.env}"
NODE_INSTALL_DIR_DEF="/opt/remnanode"
XRAY_DATA_DIR="/var/lib/remnanode"      # куда кладём обновлённое xray-ядро
XRAY_FILE="$XRAY_DATA_DIR/xray"

# ── env helpers ──
ni_env_set(){
    local key="$1" val="$2"
    # формат файла построчный: значение с переводом строки не записываем
    if [[ "$val" == *$'\n'* || "$val" == *$'\r'* ]]; then
        warn "ni_env_set ${key}: значение с переводом строки не поддерживается — не записано."
        return 1
    fi
    mkdir -p "$(dirname "$NODEENV")"; touch "$NODEENV"; chmod 600 "$NODEENV"
    local esc="${val//\\/\\\\}"; esc="${esc//\"/\\\"}"
    local tmp="${NODEENV}.tmp.$$"
    grep -vE "^${key}=" "$NODEENV" 2>/dev/null > "$tmp" || true
    printf '%s="%s"\n' "$key" "$esc" >> "$tmp"
    mv -f "$tmp" "$NODEENV"; chmod 600 "$NODEENV"
}
ni_env_get(){
    local key="$1"; [[ -f "$NODEENV" ]] || return 1
    local line; line="$(grep -E "^${key}=" "$NODEENV" 2>/dev/null | tail -1)" || return 1
    [[ -n "$line" ]] || return 1
    local v="${line#*=}"; v="${v%\"}"; v="${v#\"}"
    # раскрытие экранирования ni_env_set (\" и \\; порядок обратный записи) —
    # иначе roundtrip значений с кавычкой/слэшем бит (тот же дефект, что BUG-2
    # в envlib); ключи здесь без метасимволов, grep -E по имени безопасен
    v="${v//\\\"/\"}"; v="${v//\\\\/\\}"
    printf '%s' "$v"
}

# ── определить docker compose (v2/v1) — своя мелкая, чтоб не зависеть от cascade ──
ni_dc(){
    if docker compose version >/dev/null 2>&1; then printf 'docker compose'
    elif command -v docker-compose >/dev/null 2>&1; then printf 'docker-compose'
    else printf ''; fi
}

# ── арх для xray (логика DigneZzZ, переписана) ──
ni_arch(){
    case "$(uname -m)" in
        x86_64|amd64) printf '64' ;;
        aarch64|armv8) printf 'arm64-v8a' ;;
        armv7l|armv7) printf 'arm32-v7a' ;;
        *) printf '64' ;;
    esac
}

# ── проверка занятости порта ──
ni_port_busy(){ ss -tlnH "sport = :$1" 2>/dev/null | grep -q . ; }

# ── принадлежит ли IP этой ноде: egress-IP или любой адрес интерфейса ──
# (мульти-IP нода: A-запись может вести на доп. IP, а ipify покажет лишь
# основной egress — предупреждать о «чужом» IP надо только при полном промахе)
ni_ip_on_node(){ # <ip> <egress-ip> → rc0 если адрес ноды
    local ip="$1" egress="$2" all
    [[ -n "$ip" ]] || return 1
    [[ "$ip" == "$egress" ]] && return 0
    all=" $(hostname -I 2>/dev/null) "
    [[ "$all" == *" $ip "* ]]
}

# ── firewall VPN-ноды: СВОЯ политика, не firewall_setup из lib/firewall.sh ──
# (там 80/443 открыты всегда — под основной CDN/WAF-тракт с haproxy; чистой
# VPN-ноде без заглушки они не нужны). CDN-пресеты и прочие тракты не трогаем.

# Заглушка selfsteal стоит? (домен в node.env или поднят контейнер caddy-selfsteal)
ni_decoy_present(){
    [[ -n "$(ni_env_get SELFSTEAL_DOMAIN 2>/dev/null)" ]] && return 0
    docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx caddy-selfsteal
}

# Основной тракт (haproxy) на этой машине? Его firewall_setup держит 80/443
# легитимно — чистить «широкие» правила VPN-вкладке тогда нельзя.
# docker недоступен (daemon лежит/не ставился) → считаем тракт ЕСТЬ: лучше
# не почистить лишнее, чем снести легитимные 80/443 живого тракта.
ni_main_tract_present(){
    docker info >/dev/null 2>&1 || return 0
    docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx haproxy
}

# Порты, которые Xray (rw-core) слушает сейчас — по одному в строку
# (-p ОБЯЗАТЕЛЕН: без него ss не печатает процесс — grep по rw-core пуст)
ni_xray_ports(){ ss -tlnpH 2>/dev/null | awk '$0 ~ /rw-core/ { if ($4 ~ /^(127\.|\[::1\]|\[::ffff:127\.)/) next; n=split($4,a,":"); print a[n] }' | grep -xE '[0-9]+'; }
ni_xray_on(){ grep -qx "$1" <<<"$(ni_xray_ports)"; }

# Какой шаблон Caddyfile заглушки активен: full (витрина + фронт :80) или no80
# (только витрина на сокете). Фронт :80 держим, лишь пока Xray слушает :443 (301 →
# https имеет смысл только тогда) и :80 не занят самим Xray — за порт заглушка не
# дерётся. Проверено живьём (xray 26.11.9, caddy 2.11): оба биндятся с
# SO_REUSEPORT — при одном UID (напр. оба root) :80 делился бы между ними
# непредсказуемо, при разных ядро падает ЦЕЛИКОМ (Failed to start … bind:
# address already in use). На ноде с основным трактом :80 держит haproxy — не наш.
# Тот же предикат, что «port80-mode» в автосинке (standalone-копия без наших либ).
ni_port80_mode(){
    if ni_xray_on 443 && ! ni_xray_on 80 && ! ni_main_tract_present; then printf 'full'
    else printf 'no80'; fi
}

# Пара заглушки selfsteal: Reality :443 + фронт :80. Открываем ДО выпуска серта
# (HTTP-01 требует :80 снаружи уже на выпуске). Дальше пару ведёт автосинк
# (ni_fw_sync_install): держит, только пока Xray слушает :443, иначе снимает.
# Идемпотентно; без ufw — тихий выход (firewall ещё не настраивался, порты
# и так не фильтруются).
ni_fw_allow_decoy(){
    command -v ufw >/dev/null 2>&1 || return 0
    ufw allow 443/tcp comment 'Reality (selfsteal)' >/dev/null 2>&1 || true
    ufw allow 80/tcp  comment 'selfsteal :80'      >/dev/null 2>&1 || true
    return 0
}

# Полный firewall VPN-ноды: 22 + inbound-порты профиля панели — наружу;
# порт gRPC (панель → нода) — только с IP панели; 80/443 — лишь при заглушке
# selfsteal. Без заглушки сносим широкие 80/443, оставшиеся от старого
# firewall_setup — но только если здесь нет основного тракта (haproxy).
# Это стартовое состояние: дальше порты Xray (в т.ч. 80/443), пару заглушки и
# её фронт :80 ведёт автосинк по факту слушающих портов (ni_fw_sync_install).
ni_fw_vpn(){ # <panel_ip> <node_port> <inbound-порты (пробел/запятая)>
    local panel_ip="$1" node_port="$2" inbound="$3"
    step "Настройка firewall (UFW)"
    deps_check ufw
    is_ipv4 "$panel_ip" || die "PANEL_IP не похож на IPv4: ${panel_ip}"

    # Lockout-гвард SSH — общий для всех, кто включает ufw (common.sh:
    # fw_ssh_ports): открываем всё, где процесс sshd реально слушает, иначе
    # выбранный порт (NI_SSH_PORT / SSH_CONNECTION / 22), и он обязан
    # слушаться — иначе «allow 22 + enable» на sshd с нестандартным портом
    # запирал ноду (спасала только консоль провайдера). fw_ssh_allow die'ит
    # внутри подстановки — его rc проверяем здесь, до единого правила.
    fw_ssh_allow || die "Настройка firewall остановлена: без порта SSH включать UFW нельзя."
    local ssh_lbl="$FW_SSH_LABEL"

    # порт gRPC — точечно с панели (широкое правило снимаем, паттерн firewall_setup)
    ufw delete allow "${node_port}/tcp" >/dev/null 2>&1 || true
    ufw allow from "$panel_ip" to any port "$node_port" proto tcp \
        comment 'Remnawave node <- panel' >/dev/null 2>&1 \
        || die "Не удалось добавить правило для порта ${node_port}."

    # inbound-порты из профиля Remnawave: их слушает Xray внутри remnanode,
    # клиенты идут напрямую → наружу. 80/443 и порт ноды — НЕ отсюда.
    local p opened=""
    for p in ${inbound//,/ }; do
        if [[ ! "$p" =~ ^[0-9]+$ ]] || (( 10#$p<1 || 10#$p>65535 )); then
            warn "«${p}» — не порт, пропущен."
            continue
        fi
        # порт ноды — только для панели: широкое allow перебило бы точечное
        [[ "$p" == "$node_port" ]] && { warn "${p} — порт ноды (панель), наружу НЕ открываю."; continue; }
        # 80/443 — не из ручного списка: как inbound'ы их откроет автосинк, когда
        # Xray начнёт их слушать; пару под заглушку (Reality :443 + фронт :80) он
        # же ведёт, пока Xray на :443
        [[ "$p" == 80 || "$p" == 443 ]] && { warn "80/443 пропущены — их ведёт автосинк по портам Xray."; continue; }
        ufw allow "${p}/tcp" comment 'Remnawave inbound' >/dev/null 2>&1 \
            || { warn "Не удалось открыть порт ${p}."; continue; }
        opened+="${p} "
    done

    local decoy=0
    if ni_decoy_present; then
        decoy=1
        ni_fw_allow_decoy
    elif ! ni_main_tract_present; then
        ufw delete allow 443/tcp >/dev/null 2>&1 || true
        ufw delete allow 80/tcp  >/dev/null 2>&1 || true
    fi

    if ! LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        warn "Включаю UFW (SSH на ${ssh_lbl} уже разрешён, соединение не оборвётся)…"
        ufw --force enable >/dev/null 2>&1 || die "Не удалось включить UFW."
    fi
    ufw reload >/dev/null 2>&1 || true

    # ручной список inbound — только старт: дальше порты ведёт автосинк
    # (панель меняет профиль когда захочет, ufw догоняет сам)
    ni_fw_sync_install

    local extra=""
    (( decoy )) && extra=" · 80+443 под заглушку (ведёт автосинк: пока Xray на :443)"
    ok "Firewall: ${ssh_lbl} + ${opened:-без inbound} — наружу; ${node_port} — только с ${panel_ip}${extra}."
}

# ── автосинк UFW ↔ порты Xray (rw-core) + пара 80/443 заглушки ─────────
# Панель создаёт/меняет inbound-порты ПОСЛЕ установки вкладки — ручной
# NODE_INBOUND_PORTS протухает (инцидент pol4: Reality 55555 был закрыт,
# снаружи таймаут, «заглушка не завелась» при рабочей связке). Cron каждую
# минуту открывает слушаемые порты и закрывает брошенные (смена профиля на
# другой порт). Управляем ТОЛЬКО правилами со своим комментарием-тегом.
# Он же ведёт пару 80/443 заглушки selfsteal и её фронт :80 — по факту портов
# Xray (80 нужен, лишь пока Reality на :443; сам Xray на :80 — порт его).
# Обновляется и из пункта 2 (ni_selfsteal): живая нода получает свежую версию
# перезапуском selfsteal, без переустановки ноды.
NI_FW_SYNC_BIN="${NI_FW_SYNC_BIN:-/usr/local/bin/aperture-fw-sync.sh}"
# Разноверсие «новый автосинк + старые pre/post-хуки HTTP-01»: новый синк на ноде
# без Reality на :443 закрывает 80/443, а старый pre-хук умеет только стоп/старт
# caddy и :80 для валидации не открывает — продление серта сломалось бы молча.
# Хуки пишет пункт 2; при (пере)установке автосинка — пунктом 1 или 2 — тянем и их.
ni_http01_hooks_refresh(){
    [[ "$(ni_env_get SELFSTEAL_CERT_METHOD 2>/dev/null)" == http01 ]] || return 0
    local pre="${NI_LE_HOOKS_DIR:-${NI_LE_ROOT%/live}/renewal-hooks}/pre/aperture-selfsteal-free80.sh"
    [[ -f "$pre" ]] || return 0          # хуков ещё нет — пункт 2 не запускался
    grep -q 'aperture-selfsteal-http01.tmp' "$pre" && return 0
    local domain; domain="$(ni_env_get SELFSTEAL_DOMAIN 2>/dev/null)"
    [[ -n "$domain" ]] || return 0
    ni_certs_wire_renewal "http01" "$domain"
    info "Хуки продления HTTP-01 обновлены под новый автосинк (:80 на время валидации)."
}
ni_fw_sync_install(){
    # standalone-скрипт: cron гоняет его в голом окружении, без наших либ.
    # Пишем во временный файл и подменяем атомарно: перезапись на месте ловила бы
    # тик крона, зашедший в момент записи, на смеси старого и нового текста.
    local tmp="${NI_FW_SYNC_BIN}.tmp.$$"
    cat > "$tmp" <<'FWEOF'
#!/usr/bin/env bash
# aperture-fw-sync — ufw сам следит за портами Xray (rw-core, host-сеть):
# открыть слушаемые, закрыть брошенные (профиль ушёл на другой порт). Ставит
# node_install.sh (ni_fw_sync_install); APERTURE_FW_DRY=1 — только отчёт.
#   port80-mode  — напечатать full|no80: какой шаблон Caddyfile заглушки ДОЛЖЕН
#                  быть активен (спрашивает ni_selfsteal перед первым up)
#
# Зоны ответственности (остальное в ufw не трогаем):
#   • правила с тегом «Remnawave inbound» — порты, которые слушает Xray
#     (в т.ч. 80/443, если его inbound'ы стоят на них);
#   • пара заглушки selfsteal — «Reality (selfsteal)» (:443) + «selfsteal :80» —
#     держим, только пока заглушка установлена И Xray слушает :443 (80 нужен
#     фронту caddy-selfsteal: 301 → https по РКН-чеклисту). Xray ушёл с :443 —
#     оба закрылись, вернулся — открылись;
#   • фронт :80 у caddy-selfsteal (активный Caddyfile = копия шаблона
#     Caddyfile.full|.no80): держим, пока Xray на :443 и :80 не занят самим
#     Xray — иначе освобождаем: caddy и xray биндятся с SO_REUSEPORT, при одном
#     UID :80 делился бы непредсказуемо, при разных ядро падает целиком.
# Пока Xray ничего не слушает (рестарт ядра, старт ноды) — правила не трогаем.
# Провалы уходим в syslog (logger -t aperture-fw-sync): cron глушит вывод.
set -u
# окружение cron аскетично (PATH бывает без /usr/sbin, где лежит ufw) — не
# полагаемся на него: системные каталоги дописываются В КОНЕЦ (что уже есть в PATH,
# важнее — так работает и песочница тестов с моками). Блокировка: тик крона, ручной
# запуск и немедленный прогон из пункта 1/2 не должны топтаться друг по другу.
# Lock-файл не открылся (нет прав на каталог, песочница) — работаем без блокировки.
PATH="${PATH:-/usr/bin:/bin}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"; export PATH
LOCK="${APERTURE_FW_LOCK:-/run/aperture-fw-sync.lock}"
{ exec 9>"$LOCK"; } 2>/dev/null && { flock -n 9 || { echo "skip: locked"; exit 0; }; }
log(){ logger -t aperture-fw-sync -p user.warning -- "$*" 2>/dev/null || true; }

TAG="Remnawave inbound"
TAG_D443="Reality (selfsteal)"                           # :443 — пара заглушки
TAG_D80="selfsteal :80"                                  # :80  — пара заглушки
TAG_H01="selfsteal http01"                               # временное правило pre-хука HTTP-01
DRY="${APERTURE_FW_DRY:-0}"
SDIR="${APERTURE_SELFSTEAL_DIR:-/opt/selfsteal}"
BUSY="${APERTURE_SELFSTEAL_BUSY:-/run/aperture-selfsteal.busy}"   # идёт пункт 2
HB="${APERTURE_FW_HEARTBEAT:-/run/aperture-fw-sync.heartbeat}"    # «крон жив» — смотрит пункт 3

# порты, которые Xray слушает сейчас (-p ОБЯЗАТЕЛЕН: без него ss не печатает
# процесс — grep по rw-core пуст); пусто — ядро не поднято
xray_ports(){ ss -tlnpH 2>/dev/null | awk '$0 ~ /rw-core/ { if ($4 ~ /^(127\.|\[::1\]|\[::ffff:127\.)/) next; n=split($4,a,":"); print a[n] }' | grep -xE '[0-9]+'; }
ctr_exists(){ docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$1"; }
# основной тракт (haproxy)? его 80/443 легитимны — не трогаем. docker лежит →
# считаем «есть» (перестраховка в сторону «не трогать»)
main_tract(){ docker info >/dev/null 2>&1 || return 0; ctr_exists haproxy; }
# идёт пункт 2 (ni_selfsteal): в файле «PID starttime» его оболочки. Оболочка
# умерла (die, Ctrl-C, обрыв SSH) или PID успел занять другой процесс — флаг
# битый, не верим
selfsteal_busy(){
    local pid st
    [[ -r "$BUSY" ]] || return 1
    read -r pid st _ < "$BUSY" 2>/dev/null || return 1
    [[ "$pid" =~ ^[0-9]+$ && -n "$st" ]] || return 1
    [[ "$(awk '{print $22}' "/proc/${pid}/stat" 2>/dev/null)" == "$st" ]]
}
# контейнер Up меньше <сек> назад? старт ноды: Xray ещё не успел слушать
ctr_young(){ # <сек> <имя>
    local st now
    st="$(docker inspect --format '{{.State.StartedAt}}' "$2" 2>/dev/null)" || return 1
    now="$(date -u +%s)"; st="$(date -u -d "$st" +%s 2>/dev/null)" || return 1
    (( now - st < $1 ))
}
caddy_setcf(){ # full|no80 — активный Caddyfile = шаблон, контейнер пересоздать
    local src="$SDIR/Caddyfile.$1" dc="" rc=0
    docker compose version >/dev/null 2>&1 && dc="docker compose"
    [[ -n "$dc" ]] || { command -v docker-compose >/dev/null 2>&1 && dc="docker-compose"; }
    [[ -n "$dc" ]] || { log "compose недоступен — фронт :80 заглушки не переключён (нужно $1)"; return 1; }
    cp -f "$SDIR/Caddyfile" "$SDIR/Caddyfile.prev" 2>/dev/null || return 1
    # подмена атомарна; caddy живёт со старым inode до пересоздания (KB-19)
    cp -f "$src" "$SDIR/Caddyfile.tmp" 2>/dev/null && mv -f "$SDIR/Caddyfile.tmp" "$SDIR/Caddyfile" 2>/dev/null \
        || { rm -f "$SDIR/Caddyfile.prev"; return 1; }
    ( cd "$SDIR" && $dc up -d --force-recreate ) >/dev/null 2>&1 || rc=1
    if (( rc )); then
        # провал compose → откат файла: расхождение останется, следующий тик
        # повторит, dry-отчёт (смок №7, статус) это покажет. Без отката контейнер
        # молча жил бы со старым шаблоном при «сошедшемся» файле.
        log "compose up не удался ($1) — откат активного Caddyfile, повтор в следующий тик"
        mv -f "$SDIR/Caddyfile.prev" "$SDIR/Caddyfile" 2>/dev/null
        return 1
    fi
    rm -f "$SDIR/Caddyfile.prev"
    log "фронт :80 заглушки переключён: $1"
}

XPORTS="$(xray_ports)"
xray_on(){ grep -qx "$1" <<<"$XPORTS"; }

# ── port80-mode: какой шаблон Caddyfile активен (спрашивает ni_selfsteal) ──
if [[ "${1:-}" == "port80-mode" ]]; then
    if xray_on 443 && ! xray_on 80 && ! main_tract; then echo full; else echo no80; fi
    exit 0
fi

# контейнер не Up → цикл пропускаем: не сносим правила на рестарте Xray
if ! docker ps --filter name=remnanode --format '{{.Status}}' 2>/dev/null | grep -q '^Up '; then
    [[ "$DRY" == 1 ]] && echo "skip: remnanode not Up"
    [[ "$DRY" == 1 ]] || touch "$HB" 2>/dev/null
    exit 0
fi

# порты Xray; 22 — зона SSH, не его
declare -A want=()
while read -r p; do
    [[ "$p" =~ ^[0-9]+$ ]] || continue
    [[ "$p" == 22 ]] && continue
    want[$p]=1
done <<<"$XPORTS"

x443=0; xray_on 443 && x443=1
x80=0;  xray_on 80  && x80=1
xup=0;  (( ${#want[@]} > 0 )) && xup=1      # ядро поднято и что-то слушает
decoy=0; ctr_exists caddy-selfsteal && decoy=1
main=0;  main_tract && main=1
busy=0;  selfsteal_busy && busy=1

STATUS="$(LC_ALL=C ufw status 2>/dev/null || true)"
changed=0 report=""
# что сняли/добавили в этом цикле: STATUS — снимок ДО правок, сам себя он не увидит
# (иначе шаг 4 открывал бы 443 второй раз поверх правила пары из шага 3 — на
# настоящем ufw второй allow с тем же портом переписывает комментарий правила)
declare -A gone=() added=()
allowed(){ [[ -n "${added[$1]:-}" ]] && return 0
           [[ -z "${gone[$1]:-}" ]] && grep -qE "(^|[[:space:]])$1(/tcp)?([[:space:]]|$)" <<<"$STATUS"; }
del_spec(){ # <порт/tcp> <метка-отчёта> — снимает v4+v6 и все комментарии порта
    if [[ "$DRY" == 1 ]]; then report+="would-delete $2; "
    else ufw delete allow "$1" >/dev/null 2>&1 && changed=1; fi
    gone[${1%%/*}]=1
}
add_rule(){ # <порт> <комментарий> <метка-отчёта>
    if [[ "$DRY" == 1 ]]; then report+="would-allow $3; "
    else ufw allow "$1/tcp" comment "$2" >/dev/null 2>&1 && changed=1; fi
    unset "gone[$1]"; added[$1]=1
}

want_pair=0; (( decoy && x443 )) && want_pair=1
have_d443=0; grep -qF "# ${TAG_D443}" <<<"$STATUS" && have_d443=1
have_d80=0;  grep -qF "# ${TAG_D80}"  <<<"$STATUS" && have_d80=1

# 1) пара заглушки не нужна (Xray ушёл с :443 / заглушку снесли) — снимаем.
#    Только при ПОДНЯТОМ ядре: пока Xray ничего не слушает (рестарт), правила
#    не трогаем; пока идёт пункт 2 — тоже (HTTP-01 нужен :80 снаружи). Сняли
#    чужое право на этот порт (Xray сам на :80/:443) — вернёт шаг 4.
if (( !main && !want_pair && (have_d443 || have_d80) && xup && !busy )); then
    (( have_d443 )) && del_spec 443/tcp "decoy 443/tcp"
    (( have_d80 ))  && del_spec 80/tcp  "decoy 80/tcp"
fi

# 1b) протухшее временное правило HTTP-01 (перезагрузка посреди валидации: pre-хук
#     открыл :80, post-хук не успел снять). Certbot не работает — правило мусорное.
#     Во время валидации сам certbot — родитель pre-хука, и pgrep его видит.
if grep -qF "# ${TAG_H01}" <<<"$STATUS" && ! pgrep -f '[/]certbot( |$)' >/dev/null 2>&1; then
    del_spec 80/tcp "stale http01 80/tcp"
fi

# 2) закрыть брошенные — только свои, по тегу (delete by spec снимает v4+v6).
#    Только при ПОДНЯТОМ ядре: тик, попавший в окно «контейнер Up, ядро ещё не
#    слушает» (рестарт ядра, старт ноды), не должен гасить все inbound-порты
if (( xup )); then
    while read -r spec; do
        [[ -n "$spec" ]] || continue
        [[ -n "${want[${spec%%/*}]:-}" ]] && continue
        [[ -n "${gone[${spec%%/*}]:-}" ]] && continue
        del_spec "$spec" "$spec"
    done < <(grep -F "# ${TAG}" <<<"$STATUS" | awk '{print $1}' | sort -u)
fi

# 3) пара нужна — добавить недостающее. 80, если его слушает сам Xray, — не наш
#    (откроет шаг 4 как inbound)
if (( !main && want_pair )); then
    allowed 443 || add_rule 443 "$TAG_D443" "decoy 443/tcp"
    (( x80 )) || allowed 80 || add_rule 80 "$TAG_D80" "decoy 80/tcp"
fi

# 4) открыть недостающие
for p in "${!want[@]}"; do
    allowed "$p" && continue
    add_rule "$p" "$TAG" "${p}/tcp"
done

# 5) фронт :80 у caddy-selfsteal — только пока Xray на :443 и сам не на :80.
#    Активный Caddyfile — копия шаблона (пишет ni_selfsteal); при расхождении
#    подменяем и пересоздаём контейнер. Идемпотентно: после сходки файл равен
#    шаблону → повторных пересозданий нет. Не трогаем: ручной активный файл
#    (не равен ни одному шаблону), установки без шаблонов, пункт 2 в работе.
#    Нода только что стартовала (Xray ещё не слушает) — до 120 с с момента старта
#    remnanode фронт не трогаем.
if (( !main && decoy && !busy )) && [[ -s "$SDIR/Caddyfile" && -s "$SDIR/Caddyfile.full" && -s "$SDIR/Caddyfile.no80" ]]; then
    cur=""; cmp -s "$SDIR/Caddyfile" "$SDIR/Caddyfile.full" && cur=full
    [[ -z "$cur" ]] && cmp -s "$SDIR/Caddyfile" "$SDIR/Caddyfile.no80" && cur=no80
    wantcf=no80; (( x443 && !x80 )) && wantcf=full
    young=0; (( !xup )) && ctr_young 120 remnanode && young=1
    if [[ -n "$cur" && "$cur" != "$wantcf" ]]; then
        if (( young )); then
            [[ "$DRY" == 1 ]] && report+="would-caddy ${cur} -> ${wantcf} (ждём подъёма Xray); "
        elif [[ "$DRY" == 1 ]]; then report+="would-caddy ${cur} -> ${wantcf}; "
        else caddy_setcf "$wantcf"; fi
    fi
fi

if [[ "$DRY" == 1 ]]; then [[ -n "$report" ]] && echo "$report"; exit 0; fi
(( changed )) && ufw reload >/dev/null 2>&1
touch "$HB" 2>/dev/null   # «крон жив» — смотрит пункт 3
exit 0
FWEOF
    chmod 755 "$tmp" && mv -f "$tmp" "$NI_FW_SYNC_BIN"
    # cron-строка идемпотентна: перезаливаем crontab без старых копий пути
    ( crontab -l 2>/dev/null | grep -vF "$NI_FW_SYNC_BIN"
      echo "* * * * * ${NI_FW_SYNC_BIN} >/dev/null 2>&1" ) | crontab - 2>/dev/null \
        || warn "Не удалось поставить cron автосинка — смену порта профиля ufw не догонит."
    command -v systemctl >/dev/null 2>&1 && ! systemctl is-active cron >/dev/null 2>&1 \
        && warn "Служба cron не активна — автосинк не будет запускаться по расписанию."
    "$NI_FW_SYNC_BIN" || true   # применить сразу, не ждать минуты (кейс pol4)
    ni_http01_hooks_refresh
    info "Автосинк ufw ↔ порты Xray (и пара 80/443 + фронт :80 заглушки): ${NI_FW_SYNC_BIN} (cron, каждую минуту)."
}

# ── selfsteal: сертификаты в фикс-пути ────────────────────────────────
# Требование: путь серта в контейнере ноды ОДИНАКОВ на всех нодах (карточка
# Host в панели не зависит от хоста). Хостовая сторона переопределяется в
# песочнице ПОСЛЕ source (паттерн CERT_MOUNT_ROOT); контейнерная — фиксирована
# и НЕ переопределяется. Renewal-поддерево выводится из переопределяемого
# корня (урок tests/03_certs: хардкод /etc не перенаправить в песочницу).
NI_CERT_HOST_DIR="${NI_CERT_HOST_DIR:-/opt/selfsteal/certs}"  # хост: cert.pem + key.pem
NI_CERT_DIR_C="/etc/selfsteal/certs"                          # контейнер (фиксирован)
NI_WEBROOT_SELF="${NI_WEBROOT_SELF:-/var/www/selfsteal}"      # СВОЙ вебрут (НЕ /var/www/html!)
NI_RUN_DIR="${NI_RUN_DIR:-/run}"                              # runtime-флаги (tmpfs)
NI_SELFSTEAL_BUSY="${NI_SELFSTEAL_BUSY:-${NI_RUN_DIR}/aperture-selfsteal.busy}"   # «идёт пункт 2»
NI_LE_ROOT="${NI_LE_ROOT:-/etc/letsencrypt/live}"
NI_LE_HOOKS_DIR="${NI_LE_HOOKS_DIR:-${NI_LE_ROOT%/live}/renewal-hooks}"
# Глобалы обмена между ni_cert_method_choose / ni_cert_issue_* / ni_selfsteal
NI_CERT_METHOD=""     # dns-cloudflare | dns-gcore | dns-bunny | http01 | own
NI_CERT_EMAIL=""      # email LE; пусто = --register-unsafely-without-email
NI_CERT_LINEAGE=""    # lineage выпуска; пусто для own

# SAN-список серта (построчно); пусто, если серт без SAN.
ni_cert_read_san(){
    openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null \
        | grep -o 'DNS:[^ ,]*' | sed 's/^DNS://'
}

# Покрывает ли список SAN/CN домен: точное имя или wildcard РОВНО один уровень
# (*.example.com закрывает sub.example.com, но НЕ deep.sub.example.com и НЕ
# голый example.com). Список передаётся построчно.
ni_cert_covers_domain(){
    local domain="$1" list="$2" entry base label
    while IFS= read -r entry; do
        entry="${entry//[[:space:]]/}"
        [[ -z "$entry" ]] && continue
        [[ "$entry" == "$domain" ]] && return 0
        case "$entry" in
            \*.*)
                base="${entry#\*.}"
                case "$domain" in
                    *."$base")
                        label="${domain%."$base"}"
                        [[ -n "$label" && "$label" != *.* ]] && return 0
                        ;;
                esac
                ;;
        esac
    done <<< "$list"
    return 1
}

# Дней до истечения (вход — значение notAfter из openssl). rc!=0 на пусто/мусоре.
ni_cert_days_left(){
    local end_date="$1" end_epoch
    [[ -n "$end_date" ]] || return 1
    # notAfter из openssl всегда английский («Nov 04 … GMT») — парсим в C-локали:
    # на ru-локали хоста «Nov» не парсится и срок молча не читается
    end_epoch="$(LC_ALL=C TZ=UTC date -d "$end_date" +%s 2>/dev/null)" || return 1
    echo $(( (end_epoch - $(date +%s)) / 86400 ))
}

# Реальный certbot-lineage, покрывающий домен: wildcard-методы называют его по
# базовой зоне, перевыпуски добавляют суффиксы -0001. Кандидат без SAN-покрытия
# не считается (совпавшее имя каталога — ещё не покрытие). Печатает имя lineage.
ni_resolve_lineage(){
    local domain="${1#\*.}" candidate name parent sans
    local cert_root="$NI_LE_ROOT"
    [[ "$domain" =~ ^[a-zA-Z0-9.-]+$ ]] || return 1
    parent="$domain"
    while [[ "$parent" == *.* ]]; do
        while IFS= read -r candidate; do
            name="${candidate##*/}"
            if [[ "$name" != "$parent" ]]; then
                [[ "${name#"$parent"-}" =~ ^[0-9]+$ ]] || continue
            fi
            [[ -s "$candidate/fullchain.pem" && -s "$candidate/privkey.pem" ]] || continue
            sans="$(ni_cert_read_san "$candidate/fullchain.pem")"
            if [[ -z "$sans" ]]; then
                # серт без SAN — fallback на CN
                sans="$(openssl x509 -in "$candidate/fullchain.pem" -noout -subject -nameopt RFC2253 2>/dev/null \
                    | sed -n 's/.*CN=\([^,]*\).*/\1/p')"
            fi
            if ni_cert_covers_domain "$domain" "$sans"; then
                printf '%s\n' "$name"; return 0
            fi
        done < <(find "$cert_root" -mindepth 1 -maxdepth 1 -type d \
            \( -name "$parent" -o -name "$parent-[0-9]*" \) 2>/dev/null | sort -V -r)
        parent="${parent#*.}"
    done
    return 1
}

# Фикс-серт валиден для домена? (openssl по фикс-пути + ключ соответствует
# серту + SAN/CN покрывает домен + срок не истёк). Успех selfsteal = ЭТА
# проверка серта, а не статус контейнера (урок KB-19: «Up» при бесконечном
# ACME-ретрае — враньё).
ni_selfsteal_verify_ok(){
    local domain="$1" cert="${NI_CERT_HOST_DIR}/cert.pem"
    [[ -s "$cert" && -s "${NI_CERT_HOST_DIR}/key.pem" ]] || return 1
    openssl x509 -in "$cert" -noout >/dev/null 2>&1 || return 1
    # сверка публичных ключей (паттерн ni_verify_cert_pair): частичный провал
    # ni_certs_install_fixed (серт mv-нут, ключ нет) или ручная замена cert.pem
    # оставляют рассинхронную пару — без сверки reuse-ветка и финальный гейт
    # её благословляют, а caddy TLS с ней не грузит
    local cpub kpub
    cpub="$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null | md5sum | cut -d' ' -f1)"
    kpub="$(openssl pkey -in "${NI_CERT_HOST_DIR}/key.pem" -pubout 2>/dev/null | md5sum | cut -d' ' -f1)"
    [[ -n "$cpub" && "$cpub" == "$kpub" ]] || return 1
    ni_cert_covers_domain "$domain" "$(ni_cert_read_san "$cert")"$'\n'"$(openssl x509 -in "$cert" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*//p')" \
        || return 1
    local days
    days="$(ni_cert_days_left "$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | cut -d= -f2-)")" || return 1
    (( days > 0 )) || return 1
    return 0
}

# Полная проверка пары серт+ключ (образец — verify_manual_certificate донора):
# оба PEM парсятся, публичные ключи совпадают, SAN/CN покрывает домен, срок
# не истёк (days>=0: день истечения «сегодня» ещё принимаем — огонь по краям
# гасит финальная ni_selfsteal_verify_ok с days>0).
ni_verify_cert_pair(){
    local domain="$1" dir="$2"
    local cert="$dir/cert.pem" key="$dir/key.pem"
    [[ -s "$cert" ]] || { warn "Сертификат пуст."; return 1; }
    [[ -s "$key" ]]  || { warn "Ключ пуст."; return 1; }
    openssl x509 -in "$cert" -noout >/dev/null 2>&1 || { warn "Сертификат не парсится (не x509/PEM)."; return 1; }
    openssl pkey -in "$key"  -noout >/dev/null 2>&1 || { warn "Ключ не парсится."; return 1; }
    local cpub kpub
    cpub="$(openssl x509 -in "$cert" -pubkey -noout 2>/dev/null | md5sum | cut -d' ' -f1)"
    kpub="$(openssl pkey -in "$key" -pubout 2>/dev/null | md5sum | cut -d' ' -f1)"
    [[ -n "$cpub" && "$cpub" == "$kpub" ]] || { warn "Ключ не соответствует сертификату."; return 1; }
    ni_cert_covers_domain "$domain" "$(ni_cert_read_san "$cert")"$'\n'"$(openssl x509 -in "$cert" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*//p')" \
        || { warn "SAN/CN не покрывает ${domain}."; return 1; }
    local days
    days="$(ni_cert_days_left "$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | cut -d= -f2-)")" \
        || { warn "Срок сертификата не читается."; return 1; }
    (( days >= 0 )) || { warn "Сертификат истёк $((-days)) дн. назад."; return 1; }
    return 0
}

# ═══════════════ 1) УСТАНОВКА НОДЫ ═══════════════
ni_install(){
    step "Установка ноды VPN"
    [[ "$(id -u)" -eq 0 ]] || { warn "Нужен root."; return 1; }

    # предложить оптимизацию ПЕРЕД установкой (зовём prep_run, НЕ дублируем BBR)
    if declare -f prep_run >/dev/null 2>&1; then
        if ask_yn "Прогнать оптимизацию системы (BBR/sysctl/ulimit) перед установкой?" Y; then
            detect_os 2>/dev/null || true
            prep_run
            echo
        fi
    fi

    # docker
    if ! command -v docker >/dev/null 2>&1; then
        info "Ставлю Docker…"
        # файлом через run_remote_script (common.sh), не «bash <(curl …)»:
        # обрыв загрузки не должен исполнять обрезанный root-скрипт
        run_remote_script https://get.docker.com >/dev/null 2>&1 || { warn "Docker не установился."; return 1; }
    fi
    local dc; dc="$(ni_dc)"; [[ -z "$dc" ]] && { warn "Docker Compose не найден."; return 1; }

    # каталог
    local dir; ask "Каталог установки ноды" dir "$NODE_INSTALL_DIR_DEF"
    [[ -z "$dir" ]] && dir="$NODE_INSTALL_DIR_DEF"
    mkdir -p "$dir"

    # порт ноды
    local port
    while true; do
        ask "Порт ноды (NODE_PORT, для связи с панелью)" port "$(ni_env_get NODE_PORT_INST)"
        [[ -z "$port" ]] && port=2222
        if [[ ! "$port" =~ ^[0-9]+$ ]] || (( port<1 || port>65535 )); then warn "Некорректный порт."; continue; fi
        if ni_port_busy "$port"; then
            # Переустановка поверх живой ноды: порт слушает наш же remnanode —
            # НЕ гоняем порт вверх (2222→2223→2224… ломает карточку ноды в панели).
            # compose up -d ниже пересоздаст контейнер на том же порту.
            if remnanode_owns_port "$port"; then
                ok "Порт $port слушает наша же нода — переустановка поверх, порт не меняю."
                break
            fi
            warn "Порт $port занят ЧУЖИМ процессом (кто держит: ss -tlnp | grep :$port). Выбери другой."
            continue
        fi
        break
    done

    # порты inbound из профиля Remnawave — их слушает Xray внутри remnanode,
    # клиенты подключаются напрямую → открываем наружу. 80/443 из списка
    # пропускаются — их ведёт автосинк (ni_fw_sync_install).
    local inbound
    ask "Порты inbound из профиля Remnawave (пробел/запятая; пусто — нет)" \
        inbound "$(ni_env_get NODE_INBOUND_PORTS 2>/dev/null)"

    # SECRET_KEY (SSL сертификат ноды из панели)
    echo -e "\n  ${C_Y}Вставь SECRET_KEY (SSL-сертификат ноды из панели Remnawave).${C_0}"
    echo -e "  ${C_GR}Панель → Nodes → создать/выбрать ноду → скопировать SECRET_KEY (одна строка base64).${C_0}"
    echo -e "  ${C_GR}Заверши ввод пустой строкой (Enter на пустой).${C_0}\n"
    local secret="" line
    while IFS= read -r line; do [[ -z "$line" ]] && break; secret+="$line"; done
    [[ -z "$secret" ]] && { warn "SECRET_KEY пустой — без него нода не подключится."; return 1; }

    # панель IP (для UFW-разрешения) — из основного env или спросить
    local panel_ip
    env_load 2>/dev/null || true
    panel_ip="$(env_get PANEL_IP 2>/dev/null)"
    # Валидный из env — берём молча. Иначе переспрашиваем до валидного: кривое
    # значение в deploy.env не должно заводить в тупик (после fail-closed на
    # firewall вводить корректный IP было негде). Неинтерактивно (stdin не
    # терминал) ask вернул бы пусто бесконечно — там честный die сразу.
    if ! is_ipv4 "${panel_ip:-}"; then
        [[ -n "$panel_ip" ]] && warn "PANEL_IP в deploy.env невалиден («${panel_ip}»)."
        if [[ ! -t 0 ]]; then
            die "PANEL_IP не задан/невалиден, а ввод невозможен (stdin не терминал). Без валидного IP панели нода не поднимается: порт API был бы открыт всем. Пропишите PANEL_IP в deploy.env и повторите."
        fi
        local __ip_tries=0
        while ! is_ipv4 "${panel_ip:-}"; do
            (( ++__ip_tries > 5 )) && die "PANEL_IP: пять попыток без корректного IPv4 — остановка, нода не поднята."
            ask "IP панели (для firewall-разрешения порта, IPv4)" panel_ip ""
        done
    fi

    # docker-compose (эталон xxphantom: host net, NET_ADMIN, ulimits, /dev/shm, log-rotate)
    info "Пишу docker-compose.yml…"
    local tag; ask "Тег образа remnawave/node" tag "latest"; [[ -z "$tag" ]] && tag="latest"
    cat > "$dir/docker-compose.yml" <<COMPOSE_EOF
services:
    remnanode:
        container_name: remnanode
        hostname: remnanode
        image: remnawave/node:${tag}
        network_mode: host
        restart: always
        cap_add:
            - NET_ADMIN
        ulimits:
            nofile:
                soft: 1048576
                hard: 1048576
        environment:
            - NODE_PORT=${port}
            - SECRET_KEY=${secret}
        volumes:
            - /dev/shm:/dev/shm
            - /var/log/remnanode:/var/log/remnanode
        logging:
            driver: 'json-file'
            options:
                max-size: '100m'
                max-file: '5'
COMPOSE_EOF
    # в compose — SECRET_KEY ноды (серт + приватный ключ + CA): файл только
    # для root (compose читает root; 644 отдавал ключ любому локальному юзеру)
    chmod 600 "$dir/docker-compose.yml"
    mkdir -p /var/log/remnanode

    # firewall: СВОЯ политика VPN-ноды (ni_fw_vpn), не firewall_setup основного
    # тракта: наружу — 22 и inbound-порты профиля (дальше их и 80/443 ведёт
    # автосинк по портам Xray); порт gRPC — точечно с IP панели. ufw ставится внутри.
    # Без валидного PANEL_IP — СТОП (fail-closed): продолжать значило бы поднять
    # ноду с портом API, открытым всему интернету. Сюда попасть можно только с
    # валидным значением (выше — цикл ввода); страховка от правок цикла.
    if [[ -n "$panel_ip" ]] && is_ipv4 "$panel_ip"; then
        ni_fw_vpn "$panel_ip" "$port" "$inbound"
    else
        die "PANEL_IP не задан/невалиден («${panel_ip:-—}») — без него порт API ноды остался бы открыт всем. Контейнер ноды этим запуском не перезапускался: повтори установку с корректным PANEL_IP."
    fi

    # старт
    info "Поднимаю ноду…"
    ( cd "$dir" && $dc up -d ) || { warn "Нода не поднялась — глянь логи ($dc logs)."; return 1; }
    sleep 3

    # сохранить в env
    ni_env_set NODE_INSTALL_DIR "$dir"
    ni_env_set NODE_PORT_INST "$port"
    ni_env_set NODE_INBOUND_PORTS "$inbound"

    # быстрый статус
    local st; st="$(docker ps --filter name=remnanode --format '{{.Status}}' 2>/dev/null)"
    if [[ -n "$st" ]] && printf '%s' "$st" | grep -q 'Up'; then
        ok "Нода запущена: $st"
    else
        warn "Контейнер не в состоянии Up. Проверь: cd $dir && $dc logs"
    fi
    echo -e "  ${C_GR}Каталог: ${dir}  ·  порт: ${port}${C_0}"
    echo -e "  ${C_GR}Дальше — «Smoke-тест» проверит, что всё взлетело.${C_0}"
}

# ═══════════════ 2) SELFSTEAL: сертификаты (3 DNS-метода / HTTP-01 / свои) ═══════════════

# ── выбор метода выпуска ──
# Метод пишем в env СРАЗУ при выборе (до выпуска): deploy-хук продления читает
# этот же ключ — собственные серты хук обязан пропускать (guard уровня 1).
ni_cert_method_choose(){
    local def=1 cur
    cur="$(ni_env_get SELFSTEAL_CERT_METHOD 2>/dev/null)"
    case "$cur" in
        dns-cloudflare) def=1 ;;
        dns-gcore)      def=2 ;;
        dns-bunny)      def=3 ;;
        http01)         def=4 ;;
        own)            def=5 ;;
    esac
    echo -e "  ${C_C}Метод выпуска сертификата selfsteal:${C_0}"
    echo -e "   1) Cloudflare DNS  (wildcard DNS-01)"
    echo -e "   2) Gcore DNS      (wildcard DNS-01)"
    echo -e "   3) Bunny DNS      (wildcard DNS-01)"
    echo -e "   4) ACME HTTP-01   (нужен свободный :80)"
    echo -e "   5) Собственный серт (вставка PEM, продление вручную)"
    local ch
    while true; do
        ask "Выбор" ch "$def"
        case "$ch" in
            1) NI_CERT_METHOD="dns-cloudflare"; break ;;
            2) NI_CERT_METHOD="dns-gcore"; break ;;
            3) NI_CERT_METHOD="dns-bunny"; break ;;
            4) NI_CERT_METHOD="http01"; break ;;
            5) NI_CERT_METHOD="own"; break ;;
            *) warn "Нет такого пункта." ;;
        esac
    done
    ni_env_set SELFSTEAL_CERT_METHOD "$NI_CERT_METHOD"
    NI_CERT_EMAIL=""
    # email нужен только certbot-методам; пустой ответ = регистрация без email
    if [[ "$NI_CERT_METHOD" != "own" ]]; then
        ask "Email для Let's Encrypt (пусто — без email)" NI_CERT_EMAIL ""
    fi
}

# Аргументы регистрации LE: пустой email → безemail-режим (LE допускает).
ni_cert_email_args(){
    if [[ -n "${NI_CERT_EMAIL:-}" ]]; then
        printf '%s\n%s\n' --email "$NI_CERT_EMAIL"
    else
        printf '%s\n' --register-unsafely-without-email
    fi
}

# ── выпуск wildcard DNS-01 (cloudflare | gcore | bunny) ──
# Креды — /root/.secrets/certbot/<prov>.ini (umask 077 + chmod 600, значения
# не логируются). База wildcard: base+*.base обязаны покрывать домен — wildcard
# закрывает ровно один уровень, глубокий субдомен требует зоной родителя
# (panel.vpn.example.com → vpn.example.com). После выпуска lineage обязан
# покрывать домен: неудавшийся выпуск не прикрывается старым lineage
# (урок certificates.sh:330-338).
ni_cert_issue_dns(){
    local prov="$1" domain="$2"
    local base; base="$(extract_base_domain "$domain")"
    ni_cert_covers_domain "$domain" "$base"$'\n'"*.${base}" || base="${domain#*.}"

    deps_check certs      # certbot + pip + dns-cloudflare из apt (живучесть APT_TOPTS)

    local cfg="/root/.secrets/certbot/${prov}.ini" tok tok2=""
    mkdir -p /root/.secrets/certbot
    umask 077
    case "$prov" in
        cloudflare)
            ask "Cloudflare API-токен (или глобальный ключ)" tok ""
            [[ -n "$tok" ]] || { warn "Токен пуст — метод отменён."; return 1; }
            ask "Почта Cloudflare (пусто = используется API-токен)" tok2 ""
            if [[ -n "$tok2" ]]; then
                printf 'dns_cloudflare_email = %s\ndns_cloudflare_api_key = %s\n' "$tok2" "$tok" > "$cfg"
            else
                printf 'dns_cloudflare_api_token = %s\n' "$tok" > "$cfg"
            fi
            ;;
        gcore|bunny)
            # плагин только через pip; провал = отказ метода, не смерть вкладки.
            # PEP 668: флаг --break-system-packages появился только в pip 23 —
            # на поддерживаемой Ubuntu 22.04 pip навсегда 22.0.2 и флага не
            # знает («no such option»). Детектим поддержку по --help; старому
            # pip флаг НЕ передаём (там нет externally-managed-ограничения).
            local pkg="certbot-dns-${prov}"
            if ! python3 -c "import certbot_dns_${prov}" >/dev/null 2>&1; then
                info "Ставлю плагин ${pkg} (pip)…"
                local pipargs=(install)
                python3 -m pip install --help 2>&1 | grep -q 'break-system-packages' \
                    && pipargs+=(--break-system-packages)
                python3 -m pip "${pipargs[@]}" "$pkg" >/dev/null 2>&1 \
                    || { warn "Плагин ${pkg} не установился. Вручную: python3 -m pip install ${pkg} (на pip>=23 добавь --break-system-packages), затем повтори пункт."; return 1; }
            fi
            ask "API-токен ${prov}" tok ""
            [[ -n "$tok" ]] || { warn "Токен пуст — метод отменён."; return 1; }
            if [[ "$prov" == "gcore" ]]; then
                printf 'dns_gcore_apitoken = %s\n' "$tok" > "$cfg"
            else
                printf 'dns_bunny_api_key = %s\n' "$tok" > "$cfg"
            fi
            ;;
        *) warn "Неизвестный DNS-провайдер: ${prov}"; return 1 ;;
    esac
    chmod 600 "$cfg"

    local email_args; mapfile -t email_args < <(ni_cert_email_args)
    local prop=30; [[ "$prov" == "bunny" ]] && prop=120
    info "Выпускаю wildcard для ${base} + *.${base} (${prov} DNS-01)…"
    certbot certonly --non-interactive --agree-tos "${email_args[@]}" \
        --authenticator "dns-${prov}" "--dns-${prov}-credentials" "$cfg" \
        "--dns-${prov}-propagation-seconds" "$prop" \
        --cert-name "$base" -d "$base" -d "*.${base}" --key-type ecdsa \
        || { warn "certbot не выпустил серт (${prov}). Проверь токен и зону DNS."; return 1; }

    NI_CERT_LINEAGE="$(ni_resolve_lineage "$domain")" \
        || { warn "Серт выпущен, но покрывающего ${domain} lineage не нашлось."; return 1; }
    ok "Серт получен: lineage ${NI_CERT_LINEAGE}"
}

# ── выпуск HTTP-01 (standalone на :80) ──
# :80 на selfsteal-ноде держит caddy-selfsteal — стопим его на время выпуска и
# возвращаем на ЛЮБОМ выходе (паттерн certs.sh вокруг haproxy). Если :80 занят
# ЧУЖИМ процессом (напр. haproxy основного тракта) — standalone невозможен,
# надёжнее DNS-метод. Firewall НЕ трогаем: :80 уже открыла заглушка
# (ni_fw_allow_decoy в ni_selfsteal).
ni_cert_issue_http01(){
    local domain="$1" caddy_stopped=0 rc
    deps_check certs
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx caddy-selfsteal; then
        caddy_stopped=1
        docker stop caddy-selfsteal >/dev/null 2>&1
        warn ":80 освобождён для HTTP-01 (caddy-selfsteal остановлен)"
    fi
    if ni_port_busy 80; then
        warn ":80 держит чужой процесс (напр. haproxy основного тракта) — используй DNS-метод."
        if ! ask_yn "Всё равно пробовать HTTP-01?" N; then
            if (( caddy_stopped )); then docker start caddy-selfsteal >/dev/null 2>&1; fi
            return 1
        fi
    fi
    local email_args; mapfile -t email_args < <(ni_cert_email_args)
    certbot certonly --non-interactive --agree-tos "${email_args[@]}" \
        --standalone --http-01-port 80 -d "$domain" --key-type ecdsa
    rc=$?
    # возврат контейнера на ЛЮБОМ выходе — иначе заглушка :80 останется лежать
    if (( caddy_stopped )); then docker start caddy-selfsteal >/dev/null 2>&1; fi
    (( rc == 0 )) || { warn "certbot не выпустил серт по HTTP-01 (см. вывод выше)."; return 1; }
    NI_CERT_LINEAGE="$(ni_resolve_lineage "$domain")" \
        || { warn "Серт выпущен, но покрывающего ${domain} lineage не нашлось."; return 1; }
    ok "Серт получен: lineage ${NI_CERT_LINEAGE}"
}

# Прочитать PEM от пользователя: вставка до пустой строки (паттерн чтения
# SECRET_KEY) ИЛИ путь к файлу одной строкой. Печатает содержимое; rc=1 — пусто.
# КОНТРАКТ: stdout — ТОЛЬКО PEM. Функция зовётся из ni_cert_own в command
# substitution: окажись промпты в stdout — они уйдут в переменную (оператор
# вставляет вслепую), а мусорный префикс — в cert.pem фикс-путей (openssl
# прощает мусор перед -----BEGIN, т.е. падает не сразу). Весь диалог — в stderr.
ni_read_pem(){
    local prompt="$1" first="" line body=""
    echo -e "\n  ${C_Y}${prompt}${C_0}" >&2
    echo -e "  ${C_GR}Вставь PEM (заверши пустой строкой) или путь к файлу:${C_0}" >&2
    IFS= read -r first || return 1
    [[ -z "$first" ]] && return 1
    if [[ "$first" == -----BEGIN* ]]; then
        body="$first"$'\n'
        while IFS= read -r line; do [[ -z "$line" ]] && break; body+="$line"$'\n'; done
        printf '%s' "$body"
    elif [[ -s "$first" ]]; then
        cat "$first"
    else
        warn "«${first}» — не PEM и не существующий файл."
        return 1
    fi
}

# ── собственные серты: вставка PEM / путь, полная проверка, фикс-пути ──
# Продления НЕТ — статус честно показывает «продление вручную».
ni_cert_own(){
    local domain="$1" cert key
    mkdir -p "$NI_CERT_HOST_DIR"
    while true; do
        cert="$(ni_read_pem "Сертификат (fullchain PEM) для ${domain}:")" \
            || { ask_yn "Отказаться от собственных сертов?" Y && return 1; continue; }
        key="$(ni_read_pem "Приватный ключ (PEM):")" \
            || { ask_yn "Отказаться от собственных сертов?" Y && return 1; continue; }
        # пару проверяем во временном каталоге — фикс-пути не трогаем до успеха
        local tmp="${NI_CERT_HOST_DIR}/.own.$$"
        mkdir -p "$tmp"
        printf '%s\n' "$cert" > "$tmp/cert.pem"
        printf '%s\n' "$key"  > "$tmp/key.pem"
        if ni_verify_cert_pair "$domain" "$tmp"; then
            mv -f "$tmp/cert.pem" "${NI_CERT_HOST_DIR}/cert.pem"
            mv -f "$tmp/key.pem"  "${NI_CERT_HOST_DIR}/key.pem"
            rm -rf "$tmp"
            chmod 644 "${NI_CERT_HOST_DIR}/cert.pem"; chmod 600 "${NI_CERT_HOST_DIR}/key.pem"
            NI_CERT_LINEAGE=""
            ok "Собственный серт принят: ${NI_CERT_HOST_DIR}"
            return 0
        fi
        rm -rf "$tmp"
        warn "Пара не прошла проверку — попробуй ещё раз."
    done
}

# Копия live-lineage в фикс-пути АТОМАРНО (cp -L в *.tmp + mv): каталог
# монтируется в контейнеры целиком, подмена inode видна без пересборки.
# Права: ключ 600, серт 644.
ni_certs_install_fixed(){
    local live="${NI_LE_ROOT}/$1"
    [[ -s "${live}/fullchain.pem" && -s "${live}/privkey.pem" ]] || return 1
    mkdir -p "$NI_CERT_HOST_DIR"
    cp -L "${live}/fullchain.pem" "${NI_CERT_HOST_DIR}/cert.pem.tmp" \
        && mv -f "${NI_CERT_HOST_DIR}/cert.pem.tmp" "${NI_CERT_HOST_DIR}/cert.pem" || return 1
    cp -L "${live}/privkey.pem" "${NI_CERT_HOST_DIR}/key.pem.tmp" \
        && mv -f "${NI_CERT_HOST_DIR}/key.pem.tmp" "${NI_CERT_HOST_DIR}/key.pem" || return 1
    chmod 644 "${NI_CERT_HOST_DIR}/cert.pem"
    chmod 600 "${NI_CERT_HOST_DIR}/key.pem"
}

# ── продление selfsteal-серта: ТОЛЬКО глобальные renewal-hooks ────────
# Renewal-конфиги certbot НЕ правим ВООБЩЕ: свой renew_hook туда пишет
# lib/certs.sh основного тракта — гейт/правка с нашей стороны молча рвала бы
# его продление. Certbot исполняет глобальные хуки независимо от конфига: при
# общем wildcard-lineage сработают ОБА (conf-хук certs.sh + наш deploy).
# Набор хуков сходится к состоянию ТЕКУЩЕГО метода при каждом запуске: смена
# http01→DNS не оставляет мёртвых стопов :80, own — лишних хуков.
ni_certs_wire_renewal(){
    local method="$1" domain="$2"
    local hooks="${NI_LE_HOOKS_DIR:-${NI_LE_ROOT%/live}/renewal-hooks}"
    local dep="$hooks/deploy/aperture-selfsteal-deploy.sh"
    local pre="$hooks/pre/aperture-selfsteal-free80.sh"
    local post="$hooks/post/aperture-selfsteal-restore.sh"
    mkdir -p "$hooks/deploy" "$hooks/pre" "$hooks/post"

    # deploy-хук самодостаточен (живёт вне нашей оболочки). Guard ТРЁХУРОВНЕВЫЙ:
    # (1) метод из node.env — только certbot-методы: own/пусто → выход, иначе
    #     покрывающий wildcard-lineage основного тракта молча затёр бы свой серт
    #     и рестартил контейнеры; (2) домен непуст; (3) SAN продлённого lineage
    #     покрывает домен (lineage мог смениться — фикс-пути не затираются чужим
    #     сертом). Пути подставляются sed-ом (запекание, паттерн firewall.sh).
    sed -e "s|__NIENV__|${NODEENV}|g" -e "s|__NI_CERT_DST__|${NI_CERT_HOST_DIR}|g" \
        > "$dep" <<'HOOK_DEPLOY'
#!/usr/bin/env bash
# APERTURE selfsteal deploy-хук: после ПРОДЛЕНИЯ серта копирует его в фикс-пути
# и рестартит caddy-selfsteal. Certbot запускает хук на КАЖДОМ продлении любого
# серта ноды — все guard'ы ниже выходят мгновенно для чужих продлений.

# Guard 1: метод выпуска из node.env — только certbot-методы.
env_file="__NIENV__"
method=""
[[ -r "$env_file" ]] && method="$(grep -E '^SELFSTEAL_CERT_METHOD=' "$env_file" | tail -1 | cut -d= -f2- | tr -d '"')"
case "$method" in
    dns-cloudflare|dns-gcore|dns-bunny|http01) ;;
    *) exit 0 ;;
esac

# Guard 2: домен selfsteal обязан быть известен.
domain=""
[[ -r "$env_file" ]] && domain="$(grep -E '^SELFSTEAL_DOMAIN=' "$env_file" | tail -1 | cut -d= -f2- | tr -d '"')"
[[ -n "$domain" ]] || exit 0

# Guard 3: SAN продлённого lineage покрывает домен (wildcard — ровно один
# уровень). Не покрывает — молчаливый skip.
lineage="${RENEWED_LINEAGE:-}"
[[ -n "$lineage" && -s "$lineage/fullchain.pem" ]] || exit 0
sans="$(openssl x509 -in "$lineage/fullchain.pem" -noout -ext subjectAltName 2>/dev/null | grep -o 'DNS:[^ ,]*' | sed 's/^DNS://')"
cn="$(openssl x509 -in "$lineage/fullchain.pem" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*//p')"
covered=""
while IFS= read -r entry; do
    entry="${entry//[[:space:]]/}"
    [[ -z "$entry" ]] && continue
    [[ "$entry" == "$domain" ]] && covered=1 && break
    case "$entry" in
        \*.*)
            base="${entry#\*.}"
            case "$domain" in
                *."$base")
                    label="${domain%."$base"}"
                    [[ -n "$label" && "$label" != *.* ]] && covered=1 && break ;;
            esac ;;
    esac
done <<< "$sans"$'\n'"$cn"
[[ -n "$covered" ]] || exit 0

# Копия атомарно: cp -L (live — симлинки) в *.tmp + mv.
dst="__NI_CERT_DST__"
mkdir -p "$dst"
cp -L "$lineage/fullchain.pem" "$dst/cert.pem.tmp" && mv -f "$dst/cert.pem.tmp" "$dst/cert.pem"
cp -L "$lineage/privkey.pem"   "$dst/key.pem.tmp"  && mv -f "$dst/key.pem.tmp"  "$dst/key.pem"
chmod 644 "$dst/cert.pem"; chmod 600 "$dst/key.pem"
# caddy-selfsteal держит серт в памяти — рестартим (секунды недоступности сокета
# приняты). remnanode (Xray Reality) подхватывает файлы сам — его НЕ трогаем.
docker restart caddy-selfsteal 2>/dev/null || true
HOOK_DEPLOY
    # certbot исполняет в renewal-hooks ТОЛЬКО executable-файлы — без бита хук
    # молча не работает (тихо неработающее продление хуже отсутствия хука)
    chmod +x "$dep"

    # pre/post освобождают/возвращают :80 ТОЛЬКО для http01 (его standalone-
    # продлению нужен порт). Для остальных методов файлы УДАЛЯЕМ: смена метода
    # не должна оставлять мёртвые стопы живого caddy. ufw — только когда :80
    # закрыт (Xray не на :443: автосинк держит пару заглушки снятой): на время
    # валидации ставим своё правило и снимаем его в post-хуке (метка в /run).
    # Пока Xray на :443, правило заглушки уже есть — firewall не трогаем.
    if [[ "$method" == "http01" ]]; then
        sed -e "s|__NI_RUN_DIR__|${NI_RUN_DIR}|g" > "$pre" <<'HOOK_PRE'
#!/usr/bin/env bash
# APERTURE selfsteal: перед HTTP-01-продлением освобождаем :80 — его держит
# caddy-selfsteal (когда Xray на :443). Если :80 в ufw закрыт (Xray не на :443 —
# автосинк снимает пару заглушки), открываем на время валидации: правило
# помечаем файлом, post-хук его снимет. Уже открыт (заглушка / inbound Xray) —
# firewall не трогаем.
docker stop caddy-selfsteal 2>/dev/null || true
if ! LC_ALL=C ufw status 2>/dev/null | grep -qE '^80(/tcp)?[[:space:]]+ALLOW([[:space:]]+IN)?[[:space:]]+Anywhere'; then
    ufw allow 80/tcp comment 'selfsteal http01' >/dev/null 2>&1 && touch "__NI_RUN_DIR__/aperture-selfsteal-http01.tmp"
fi
HOOK_PRE
        sed -e "s|__NI_RUN_DIR__|${NI_RUN_DIR}|g" > "$post" <<'HOOK_POST'
#!/usr/bin/env bash
# APERTURE selfsteal: после попытки HTTP-01-продления возвращаем заглушку :80
# (post-хук исполняется и при НЕУДАЧНОМ renewal — caddy не зависает лежащим)
# и снимаем временное правило :80, если ставили его в pre-хуке.
docker start caddy-selfsteal 2>/dev/null || true
if [[ -f "__NI_RUN_DIR__/aperture-selfsteal-http01.tmp" ]]; then
    ufw delete allow 80/tcp >/dev/null 2>&1 || true
    rm -f "__NI_RUN_DIR__/aperture-selfsteal-http01.tmp"
fi
HOOK_POST
        chmod +x "$pre" "$post"
    else
        rm -f "$pre" "$post"
    fi

    # автопродление: таймер certbot может быть выключен (minimal-образы) —
    # включаем, но провал не фатален (warn-only; ручной вариант — из «Статуса»)
    systemctl enable --now certbot.timer >/dev/null 2>&1 \
        || warn "certbot.timer не включился — проверь: systemctl status certbot.timer"
}

# ── маунт фикс-сертов в remnanode (docker-compose.override.yml) ──
# Идемпотентно: перезапись идентичным содержимым. Основной compose и SECRET_KEY
# НЕ трогаем — override ложится поверх базового compose при up.
ni_remnanode_cert_override(){
    local dir; dir="$(ni_env_get NODE_INSTALL_DIR 2>/dev/null)"; [[ -z "$dir" ]] && dir="$NODE_INSTALL_DIR_DEF"
    mkdir -p "$dir"
    cat > "$dir/docker-compose.override.yml" <<COMPOSE_EOF
# APERTURE selfsteal: маунт фикс-сертификатов. Генерируется node_install.sh,
# вручную НЕ редактировать — перезаписывается идентично при каждом запуске.
services:
    remnanode:
        volumes:
            - ${NI_CERT_HOST_DIR}:/etc/selfsteal/certs:ro
COMPOSE_EOF
    # guard «пункт 2 до пункта 1»: up осмыслен только при установленной ноде
    if [[ -f "$dir/docker-compose.yml" ]]; then
        warn "Первый up с override пересоздаст remnanode — секунда даунтайма ноды."
        local dc; dc="$(ni_dc)"
        ( cd "$dir" && $dc up -d ) || { warn "compose up не удался — маунт применится при следующем up."; return 1; }
        ok "Серты подключены к ноде: ${NI_CERT_HOST_DIR} → ${NI_CERT_DIR_C}:ro"
    else
        info "Нода ещё не установлена (пункт 1) — override записан, маунт подхватится при первом up."
    fi
    return 0
}

# Caddyfile selfsteal — два шаблона в <dir>: .no80 (витрина на unix-сокете) и
# .full (= .no80 + фронт :80). Активный Caddyfile — копия одного из них: какой —
# решает ni_port80_mode при установке, дальше ведёт aperture-fw-sync.sh.
# listener_wrappers { proxy_protocol tls } — Caddy терминирует TLS нашим сертом,
# Reality (в панели) шлёт на сокет с xver:2 и КРАДЁТ этот TLS. Порт 443 НЕ занят
# — там слушает Xray Reality. Пути в конфигах — литералы (контейнерная сторона
# фиксирована; ФС-операции — через аргументы).
ni_caddyfiles_write(){ # <dir> <домен> <сокет>
    local d="$1" domain="$2" SOCK="$3" front
    cat > "$d/Caddyfile.no80" <<CADDY_EOF
{
    admin off
    servers {
        listener_wrappers {
            proxy_protocol
            tls
        }
    }
    auto_https disable_redirects
}

https://${domain} {
    bind unix/${SOCK}
    tls /etc/selfsteal/certs/cert.pem /etc/selfsteal/certs/key.pem
    # HSTS — по РКН-чеклисту: edge перед заглушкой нет, шлёт сама витрина
    header Strict-Transport-Security "max-age=31536000; includeSubDomains"
    root * /var/www/selfsteal
    try_files {path} /index.html
    file_server
}
CADDY_EOF
    # Фронт :80 (РКН-чеклист «HTTP 301 на 80 порту»: заглушка ведёт себя как
    # настоящий сайт). :80 открыт в ufw, лишь пока Xray на :443, и проверяющий
    # видит его снаружи — catch-all по IP/чужому Host раньше отвечал пустым 204
    # без заголовков. Значение HSTS — как в заглушке основного тракта (gen.sh).
    front="$(cat <<CADDY_EOF

# :80 по домену: 301 на https. HSTS на :80 браузеры игнорируют (RFC 6797 —
# только по TLS), заголовок для чек-листов/сканеров: настоящие сайты с
# add_header на уровне server шлют его и в редиректе.
http://${domain} {
    bind 0.0.0.0
    header Strict-Transport-Security "max-age=31536000; includeSubDomains"
    redir https://${domain}{uri} permanent
}

# Прочий Host (по IP, чужой домен) — тот же 301, Host сохраняем: как
# «redirect scheme https» у HAProxy основного тракта (домен заглушки по IP не светим)
:80 {
    bind 0.0.0.0
    header Strict-Transport-Security "max-age=31536000; includeSubDomains"
    redir https://{host}{uri} permanent
}
CADDY_EOF
)"
    { cat "$d/Caddyfile.no80"; printf '%s\n' "$front"; } > "$d/Caddyfile.full"
}

# ═══════════════ 2) SELFSTEAL маскировка (серт в фикс-пути, Reality крадёт TLS) ═══════════════
# Случайная тема из каталога наших заглушек dist/decoys (lib/decoys.sh) →
# СВОЙ вебрут /var/www/selfsteal, Caddy отдаёт на unix-socket /dev/shm/nginx.sock
# (его слушает Xray Reality). Сертификат выпускаем МЫ (certbot/собственный) в
# фикс-пути: хост ${NI_CERT_HOST_DIR} → контейнеры ${NI_CERT_DIR_C}.
ni_selfsteal(){
    step "Selfsteal маскировка (серт в фикс-пути, Caddy на сокете)"
    [[ "$(id -u)" -eq 0 ]] || { warn "Нужен root."; return 1; }
    local dc; dc="$(ni_dc)"; [[ -z "$dc" ]] && { warn "Docker Compose не найден."; return 1; }
    # «Идёт установка»: автосинк (aperture-fw-sync.sh) на это время не трогает
    # пару 80/443 заглушки и её фронт :80 — HTTP-01 нужен :80 снаружи, пока Xray
    # ещё не на :443. В файле — «PID starttime» оболочки: оболочка умерла (die,
    # Ctrl-C, обрыв SSH) или PID занял другой процесс — флаг не читают.
    NI_SELFSTEAL_BUSY="${NI_SELFSTEAL_BUSY:-${NI_RUN_DIR}/aperture-selfsteal.busy}"
    mkdir -p "$(dirname "$NI_SELFSTEAL_BUSY")" 2>/dev/null
    echo "$$ $(awk '{print $22}' "/proc/$$/stat" 2>/dev/null)" > "$NI_SELFSTEAL_BUSY"
    trap 'rm -f "$NI_SELFSTEAL_BUSY"' RETURN
    command -v unzip >/dev/null 2>&1 || { apt-get update -qq; apt-get install -y -qq unzip wget >/dev/null; }

    # ── СПРАШИВАЕМ ТОЛЬКО ДОМЕН (как eGamesAPI). Серты Caddy делает сам, ключи Reality — в панели ──
    local domain
    ask "Домен для selfsteal-маскировки (A-запись должна вести на эту ноду)" domain "$(ni_env_get SELFSTEAL_DOMAIN)"
    [[ -n "$domain" ]] || { warn "Домен обязателен для selfsteal."; return 1; }
    # Домен уходит в Caddyfile и в shell-команды — отсекаем мусор/инъекции
    [[ "$domain" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$ ]] \
        || { warn "«${domain}» не похоже на домен (латиница, FQDN)."; return 1; }

    # Заглушка ставится → 80/443 нужны наружу (caddy :80, Reality :443).
    # Открываем ДО выпуска серта: HTTP-01 требует :80 снаружи уже на выпуске.
    ni_fw_allow_decoy

    # ── пре-чек DNS ДО установки: без A-записи Caddy будет вечно фейлить ACME,
    #    а молча пропавший серт оставляет Reality без хендшейка (инцидент PL-ноды:
    #    запуск с apex-доменом, у которого записи нет вовсе)
    local dom_ip node_ip
    dom_ip="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1; exit}')"
    if [[ -z "$dom_ip" ]]; then
        warn "У «${domain}» НЕТ A-записи: Let's Encrypt не выпустит серт, сайт и Reality-клиенты работать НЕ будут."
        ask_yn "Продолжать всё равно?" N || return 1
    else
        node_ip="$(curl -fs --max-time 10 https://api.ipify.org 2>/dev/null || curl -fs --max-time 10 https://ifconfig.me 2>/dev/null)"
        # расхождение не всегда ошибка (CDN/NAT; мульти-IP нода — A-запись на
        # доп. IP при другом egress) — предупреждаем только если IP чужой ноде
        if [[ -n "$node_ip" ]] && ! ni_ip_on_node "$dom_ip" "$node_ip"; then
            warn "A-запись ${domain} → ${dom_ip}, а публичный IP ноды, похоже, ${node_ip}."
        fi
    fi

    # ── выбор темы-заглушки: каталог dist/decoys (наши шаблоны; чужие
    #    GitHub-сборки eGamesAPI/distillium/prettyleaf выпилены — палевный
    #    источник и случайное качество). Дефолт — случайная тема. ──
    decoys_fetch_list || { warn "Не удалось получить каталог заглушек."; return 1; }
    local decoy_name
    decoy_choose "Тема заглушки" decoy_name random

    # ── скачать и разложить сайт в СВОЙ вебрут ${NI_WEBROOT_SELF} ──
    # (общий вебрут заглушки StreamHub НЕ трогаем — раньше затирали и ломали
    # маскировку CDN-тракта, KB-12/BUG-4)
    info "Качаю тему «${decoy_name}»…"
    mkdir -p "$NI_WEBROOT_SELF"; rm -rf "${NI_WEBROOT_SELF:?}"/* 2>/dev/null
    if ! decoy_fetch "$decoy_name" "$NI_WEBROOT_SELF"; then
        warn "Не удалось скачать тему-заглушку."
        return 1
    fi
    # бренд — дефолт темы из meta.conf; домен — домен selfsteal (правдоподобие
    # футера); контакт не нужен; маркер — рандом (единый механизм рендера)
    if ! decoy_render "$NI_WEBROOT_SELF" "$DECOY_BRAND" "$domain" "" ""; then
        warn "Рендер темы-заглушки не удался."
        return 1
    fi
    [[ -f "${NI_WEBROOT_SELF}/index.html" ]] || { warn "index.html не появился."; return 1; }
    ok "Сайт-заглушка «${DECOY_TITLE}» разложена в ${NI_WEBROOT_SELF}"

    # ── сертификат: reuse валидного фикс-серта → иначе выпуск методом ──
    # (идемпотентность повторных запусков, паттерн certs_acquire)
    local lineage="" need_cert=1
    if ni_selfsteal_verify_ok "$domain"; then
        local vdays
        vdays="$(ni_cert_days_left "$(openssl x509 -in "${NI_CERT_HOST_DIR}/cert.pem" -noout -enddate 2>/dev/null | cut -d= -f2-)")" || vdays="?"
        if ask_yn "Фикс-серт для ${domain} уже валиден (${vdays} дн.). Переиспользовать?" Y; then
            need_cert=0
            lineage="$(ni_resolve_lineage "$domain" 2>/dev/null || true)"
        fi
    fi
    if (( need_cert )); then
        ni_cert_method_choose
        local issued=0
        case "$NI_CERT_METHOD" in
            dns-cloudflare|dns-gcore|dns-bunny)
                ni_cert_issue_dns "${NI_CERT_METHOD#dns-}" "$domain" && issued=1 ;;
            http01) ni_cert_issue_http01 "$domain" && issued=1 ;;
            own)    ni_cert_own "$domain" && issued=1 ;;
        esac
        if (( ! issued )); then
            warn "Серт не получен — продолжать бессмысленно (Caddy останется без TLS)."
            warn "Откат старого конфига: cp /opt/selfsteal/Caddyfile.bak /opt/selfsteal/Caddyfile (если существует)."
            return 1
        fi
        if [[ "$NI_CERT_METHOD" != "own" ]]; then
            lineage="$NI_CERT_LINEAGE"
            ni_certs_install_fixed "$lineage" || { warn "Не смог скопировать серт в фикс-пути."; return 1; }
        fi
    fi
    # продление: набор хуков сходится к ТЕКУЩЕМУ методу (для own deploy-хук
    # остаётся — защита guard'ом внутри скрипта, не отсутствием файла)
    ni_certs_wire_renewal "$(ni_env_get SELFSTEAL_CERT_METHOD 2>/dev/null)" "$domain"

    # ── Caddyfile: TLS из фикс-маунта, свой вебрут; шаблоны .no80/.full
    #    (ni_caddyfiles_write), активный — по факту портов Xray (ni_port80_mode):
    #    фронт :80 у заглушки, только пока Reality на :443 и :80 не занят самим
    #    Xray (иначе :80 делился бы с ним или ядро падало бы). Дальше это ведёт
    #    автосинк. Копия перед перезаписью: при провале выше есть что вернуть ──
    local SOCK="/dev/shm/nginx.sock"
    local cdir="/opt/selfsteal"; mkdir -p "$cdir" "$NI_CERT_HOST_DIR"
    [[ -f "$cdir/Caddyfile" ]] && cp -f "$cdir/Caddyfile" "$cdir/Caddyfile.bak"
    ni_caddyfiles_write "$cdir" "$domain" "$SOCK"
    local p80; p80="$(ni_port80_mode)"
    cp -f "$cdir/Caddyfile.${p80}" "$cdir/Caddyfile"

    cat > "$cdir/docker-compose.yml" <<COMPOSE_EOF
services:
    caddy-selfsteal:
        image: caddy:2-alpine
        container_name: caddy-selfsteal
        hostname: caddy-selfsteal
        restart: always
        network_mode: host
        volumes:
            - ./Caddyfile:/etc/caddy/Caddyfile:ro
            - /var/www/selfsteal:/var/www/selfsteal:ro
            - /dev/shm:/dev/shm:rw
            - ${NI_CERT_HOST_DIR}:/etc/selfsteal/certs:ro
        command: sh -c 'rm -f ${SOCK} && caddy run --config /etc/caddy/Caddyfile --adapter caddyfile'
        logging:
            driver: json-file
            options: { max-size: 20m, max-file: 3 }
COMPOSE_EOF
    # ACME-volume Caddy из compose УДАЛЁН: серты Caddy больше не выпускает
    # (certbot/own). Старый volume после перехода осиротеет — НЕ удаляем
    # автоматически (там единственная копия старого серта до конца миграции).

    info "Поднимаю Caddy-вебсервер на сокете…"
    # --force-recreate обязателен (KB-19): compose не замечает правку
    # СОДЕРЖИМОГО bind-mounted Caddyfile — без пересоздания caddy живёт со
    # старым доменом в памяти (caddy за файлом не следит)
    ( cd "$cdir" && $dc up -d --force-recreate ) || { warn "Caddy не поднялся."; return 1; }

    # Up-чек ДО файловой проверки серта (нужны ОБЕ проверки): Up-чек ловит
    # опечатки в Caddyfile (caddy падает на старте), а серт при этом валиден и
    # файловая проверка молчит — сообщение об успехе без Up-чека = враньё (Reality
    # мёртв). Раньше здесь же ловился crash-loop из-за занятого :80 (haproxy
    # основного тракта, inbound самого Xray) — теперь там активен шаблон no80.
    sleep 3
    if docker ps --filter name=caddy-selfsteal --format '{{.Status}}' 2>/dev/null | grep -q Up; then
        [[ "$p80" == full ]] && ok "Контейнер Up: unix-socket ${SOCK} + фронт :80 (301 → https)" \
                               || ok "Контейнер Up, слушает unix-socket ${SOCK} (без фронта :80)"
    else
        warn "Контейнер caddy-selfsteal не Up. Логи: cd $cdir && $dc logs"
        return 1
    fi

    # ── успех = контейнер Up И валидный фикс-серт (семантика KB-19: Up без
    #    серта при бесконечном ACME-ретрае — враньё) ──
    if ! ni_selfsteal_verify_ok "$domain"; then
        warn "Фикс-серт НЕ прошёл проверку — Reality-клиенты НЕ подключатся."
        warn "Откат: cp ${cdir}/Caddyfile.bak ${cdir}/Caddyfile (если был); логи: cd $cdir && $dc logs"
        return 1
    fi
    ok "Selfsteal активен: фикс-серт ${domain} валиден, сайт на unix-socket ${SOCK}"

    # маунт сертов в ноду (идемпотентный override; первый up пересоздаст remnanode)
    ni_remnanode_cert_override

    ni_env_set SELFSTEAL_DOMAIN "$domain"
    ni_env_set SELFSTEAL_SOCK "$SOCK"
    ni_env_set SELFSTEAL_LINEAGE "$lineage"

    # автосинк уже стоит (пункт 1) — обновить до версии этой вкладки и сойтись
    # сразу, не ждать тика cron: пара 80/443 и фронт :80 — по портам Xray
    if [[ -x "$NI_FW_SYNC_BIN" ]]; then
        rm -f "$NI_SELFSTEAL_BUSY"
        ni_fw_sync_install
    fi

    echo -e "\n  ${C_C}Путь серта в контейнере ноды одинаков на всех нодах:${C_0}"
    echo -e "    ${C_GR}${NI_CERT_DIR_C}/cert.pem   (хост: ${NI_CERT_HOST_DIR}/cert.pem)${C_0}"
    echo -e "  ${C_C}Теперь в ПАНЕЛИ настрой Reality-inbound так:${C_0}"
    echo -e "    ${C_GR}serverNames: [ \"${domain}\" ]${C_0}"
    echo -e "    ${C_GR}dest (target): ${SOCK}${C_0}"
    echo -e "    ${C_GR}xver: 2   (proxy_protocol — чтобы Caddy отдал реальный TLS)${C_0}"
    echo -e "  ${C_GR}Reality возьмёт серт с Caddy сам (selfsteal — маскировка под ТВОЙ сайт).${C_0}"
    echo -e "  ${C_GR}x25519-ключи и shortId сгенерируешь в панели (кнопка генерации Reality).${C_0}"
    echo -e "  ${C_GR}Порт 443 держит Xray Reality; Caddy на сокете — камуфляж-сайт.${C_0}"
    if [[ "$p80" == full ]]; then
        echo -e "  ${C_GR}Xray на :443 → 443 и 80 открыты, фронт :80 заглушки: http → 301 на https + HSTS.${C_0}"
    elif ni_main_tract_present; then
        echo -e "  ${C_GR}Нода с основным трактом: 80 и 443 держит haproxy, заглушка — только витрина на сокете.${C_0}"
    else
        echo -e "  ${C_Y}Xray сейчас НЕ на :443 (или сам слушает :80) → 443 и 80 закрыты, заглушка только${C_0}"
        echo -e "  ${C_Y}на сокете. Поставишь Reality на :443 в панели — 443, 80 и фронт :80 откроются сами.${C_0}"
    fi
    echo -e "  ${C_GR}Проверка сайта: curl -I https://${domain} · статус — пункт 3 меню.${C_0}"
}

# ═══════════════ 3) СТАТУС SELFSTEAL (истина — фикс-серт, не контейнер) ═══════════════
ni_selfsteal_status(){
    step "Статус selfsteal (серт)"
    local cert="${NI_CERT_HOST_DIR}/cert.pem" days="" lineage method subj sans
    if [[ -s "$cert" ]]; then
        subj="$(openssl x509 -in "$cert" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject=//')"
        sans="$(ni_cert_read_san "$cert" | tr '\n' ' ')"
        days="$(ni_cert_days_left "$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | cut -d= -f2-)")"
        echo -e "  ${C_C}Сертификат:${C_0} ${cert}"
        echo -e "    субъект: ${subj:-—}"
        echo -e "    SAN: ${sans:---}"
        echo -e "    до истечения: ${days:--?} дн."
    else
        echo -e "  ${C_C}Сертификат:${C_0} ${cert} — НЕ найден (selfsteal не настроен, пункт 2)"
    fi

    # метод — из renewal-conf фактически продлевающего lineage (certbot пишет
    # туда authenticator/credentials); нет conf — значит серт собственный
    lineage="$(ni_env_get SELFSTEAL_LINEAGE 2>/dev/null)"
    local conf="${NI_LE_ROOT%/live}/renewal/${lineage}.conf"
    if [[ -n "$lineage" && -f "$conf" ]]; then
        if   grep -Eq 'dns[-_]cloudflare' "$conf" 2>/dev/null; then method="Cloudflare DNS-01 (wildcard)"
        elif grep -Eq 'dns[-_]gcore'      "$conf" 2>/dev/null; then method="Gcore DNS-01 (wildcard)"
        elif grep -Eq 'dns[-_]bunny'      "$conf" 2>/dev/null; then method="Bunny DNS-01 (wildcard)"
        elif grep -q  'standalone'        "$conf" 2>/dev/null; then method="ACME HTTP-01 (standalone)"
        else method="certbot (метод не определён)"; fi
    else
        method="собственный серт (продление вручную)"
    fi
    echo -e "  ${C_C}Метод выпуска:${C_0} ${method}"

    local c st
    for c in caddy-selfsteal remnanode; do
        st="$(docker ps -a --filter "name=^/${c}$" --format '{{.Status}}' 2>/dev/null)"
        echo -e "  ${C_C}${c}:${C_0} ${st:-не найден}"
    done

    local ndir; ndir="$(ni_env_get NODE_INSTALL_DIR 2>/dev/null)"; [[ -z "$ndir" ]] && ndir="$NODE_INSTALL_DIR_DEF"
    echo -e "  ${C_C}Пути:${C_0}"
    echo -e "    серты: ${NI_CERT_HOST_DIR} (хост) → ${NI_CERT_DIR_C} (контейнер)"
    echo -e "    Caddyfile: /opt/selfsteal/Caddyfile (откат: Caddyfile.bak)"
    echo -e "    override ноды: ${ndir}/docker-compose.override.yml"
    echo -e "    сокет: $(ni_env_get SELFSTEAL_SOCK 2>/dev/null || echo '/dev/shm/nginx.sock')"
    echo -e "    вебрут: ${NI_WEBROOT_SELF}"

    # фронт :80: каким он должен быть по портам Xray (ni_port80_mode) и каким
    # является (активный Caddyfile); расхождение выправит автосинк за тик
    local p80 act="—"
    p80="$(ni_port80_mode)"
    if [[ -f /opt/selfsteal/Caddyfile ]]; then
        act="ручной (не равен шаблонам)"
        cmp -s /opt/selfsteal/Caddyfile /opt/selfsteal/Caddyfile.full && act="full (с :80)"
        cmp -s /opt/selfsteal/Caddyfile /opt/selfsteal/Caddyfile.no80 && act="no80 (без :80)"
    fi
    echo -e "  ${C_C}Фронт :80 заглушки:${C_0} Xray на :443: $(ni_xray_on 443 && echo да || echo нет) · Xray на :80: $(ni_xray_on 80 && echo да || echo нет) → должен быть ${p80}"
    echo -e "    активный Caddyfile: ${act}"
    if [[ ! -x "$NI_FW_SYNC_BIN" ]]; then
        echo -e "    ${C_Y}автосинк не установлен (пункт 1) — пара 80/443 и фронт :80 не ведутся:${C_0}"
        echo -e "    ${C_Y}443+80 остаются открытыми после пункта 2, фронт :80 выбран один раз при установке${C_0}"
    elif ! grep -q 'port80-mode' "$NI_FW_SYNC_BIN" 2>/dev/null; then
        echo -e "    ${C_Y}автосинк СТАРОЙ версии (не ведёт пару 80/443 и фронт :80) — перезапусти пункт 1 или 2${C_0}"
    else
        # «крон жив»: скрипт трогает heartbeat в каждом цикле; молчит дольше трёх
        # тиков — до автосинка по расписанию дело не доходит (cron, PATH)
        local hb="/run/aperture-fw-sync.heartbeat" hbage=""
        [[ -e "$hb" ]] && hbage=$(( $(date +%s) - $(stat -c %Y "$hb" 2>/dev/null || echo 0) ))
        if [[ -z "$hbage" || "$hbage" -gt 180 ]]; then
            echo -e "    ${C_Y}автосинк кроном не запускался ($([[ -n "$hbage" ]] && echo "последний цикл $((hbage/60)) мин назад" || echo 'ни разу с загрузки')) — проверь службу cron${C_0}"
        else
            echo -e "    ${C_GR}автосинк жив: последний цикл крона — $((hbage/60)) мин $((hbage%60)) с назад${C_0}"
        fi
        local drift; drift="$(APERTURE_FW_DRY=1 "$NI_FW_SYNC_BIN" 2>/dev/null)"
        if [[ "$drift" == *"ждём подъёма Xray"* ]]; then
            echo -e "    ${C_Y}автосинк: ждёт подъёма Xray (старт ноды) — фронт :80 приведёт в течение пары минут${C_0}"
        elif [[ "$drift" == "skip:"* ]]; then
            echo -e "    ${C_Y}автосинк: цикл пропущен — ${drift#skip: }${C_0}"
        elif [[ -z "$drift" ]]; then
            echo -e "    ${C_GR}автосинк: ufw и фронт :80 сходятся с портами Xray${C_0}"
        else
            echo -e "    ${C_Y}автосинк: сделает в ближайший тик — ${drift}${C_0}"
        fi
    fi

    if [[ "$days" =~ ^-?[0-9]+$ ]] && (( days <= 14 )); then
        if (( days < 0 )); then
            warn "Сертификат ИСТЁК $((-days)) дн. назад — Reality-клиенты не подключатся!"
        else
            warn "Сертификат истекает через ${days} дн."
        fi
        if [[ -n "$lineage" ]]; then
            echo -e "    ${C_GR}Продлить сейчас: certbot renew --cert-name ${lineage}${C_0}"
        else
            echo -e "    ${C_GR}Собственный серт — замени файлы в ${NI_CERT_HOST_DIR} и перезапусти caddy-selfsteal.${C_0}"
        fi
    fi
    return 0
}
# ═══════════════ 4) TLS/SNI-СКАНЕР (оркестр RealiTLScanner, официальный XTLS) ═══════════════
ni_tls_scan(){
    step "TLS/SNI сканер для Reality (RealiTLScanner)"
    [[ "$(id -u)" -eq 0 ]] || { warn "Нужен root (для установки бинаря)."; return 1; }

    echo -e "  ${C_Y}ВНИМАНИЕ:${C_0} XTLS рекомендует запускать сканер ${C_Y}локально, НЕ на VPS-ноде${C_0}"
    echo -e "  ${C_GR}— массовое сканирование из облака может привести к флагу/бану IP датацентра.${C_0}"
    echo -e "  ${C_GR}Идеально: гонять на своей машине, найденный SNI вписать в ноду.${C_0}\n"

    echo -e "  ${C_C}▸ Как запустить ЛОКАЛЬНО (с твоего ПК — рекомендуется):${C_0}"
    echo -e "  ${C_GR}Linux/Mac:${C_0}"
    echo -e "    # скачать бинарь (пример для linux x64; для Mac — darwin-64/arm64-v8a):"
    echo -e "    ${C_GR}curl -L -o RealiTLScanner \\\\${C_0}"
    echo -e "    ${C_GR}  https://github.com/XTLS/RealiTLScanner/releases/latest/download/RealiTLScanner-linux-64${C_0}"
    echo -e "    ${C_GR}chmod +x RealiTLScanner${C_0}"
    echo -e "    # сканить диапазон датацентра твоей ноды (подставь IP ноды):"
    echo -e "    ${C_GR}./RealiTLScanner -addr <IP_НОДЫ>/24 -thread 10 -timeout 8 -out out.csv${C_0}"
    echo -e "  ${C_GR}Windows:${C_0} скачать RealiTLScanner-windows-64.exe со страницы релизов, запустить в PowerShell:"
    echo -e "    ${C_GR}.\\RealiTLScanner-windows-64.exe -addr <IP_НОДЫ>/24 -out out.csv${C_0}"
    echo -e "  ${C_GR}Готовые бинари всех платформ: https://github.com/XTLS/RealiTLScanner/releases/latest${C_0}"
    echo -e "  ${C_GR}Смысл: сканишь /24 вокруг IP СВОЕЙ ноды — находишь TLS1.3+H2 соседей в том же ДЦ${C_0}"
    echo -e "  ${C_GR}(SNI из того же датацентра = трафик выглядит естественно, ниже задержка).${C_0}\n"

    ask_yn "Всё же запустить ЗДЕСЬ, на этом сервере?" N || { info "Ок — гоняй локально по инструкции выше."; return 0; }

    # установить бинарь, если нет
    local bin="/usr/local/bin/RealiTLScanner"
    if [[ ! -x "$bin" ]]; then
        info "Ставлю RealiTLScanner (последний релиз XTLS)…"
        local arch asset
        case "$(uname -m)" in
            x86_64|amd64) arch="64" ;;
            aarch64|armv8) arch="arm64-v8a" ;;
            *) arch="64" ;;
        esac
        # имя ассета релиза XTLS: RealiTLScanner-linux-<arch>
        asset="RealiTLScanner-linux-${arch}"
        local url="https://github.com/XTLS/RealiTLScanner/releases/latest/download/${asset}"
        if curl -fsSL "$url" -o "$bin" 2>/dev/null && [[ -s "$bin" ]]; then
            chmod +x "$bin"; ok "Установлен: $bin"
        else
            warn "Не удалось скачать бинарь ($asset)."
            echo -e "  ${C_GR}Проверь релизы: https://github.com/XTLS/RealiTLScanner/releases${C_0}"
            return 1
        fi
    else
        info "RealiTLScanner уже установлен."
    fi

    # режим сканирования
    echo -e "\n  ${C_C}Что сканировать:${C_0}"
    echo -e "   1) Свой IP-диапазон (найти соседей в датацентре)"
    echo -e "   2) Конкретный CIDR (напр. 104.16.0.0/24)"
    echo -e "   3) Домен или IP (проверить конкретный)"
    echo -e "   4) Из URL (краул ссылок и скан)"
    local m; ask "Выбор" m ""
    # BUG-13: каталог конфигов может ещё не существовать (свежая нода, вкладка
    # запущена до install.sh) — сканер не смог бы записать CSV. Путь — через
    # APERTURE_ETC (как весь node_install), а не хардкод.
    mkdir -p -m 700 "${APERTURE_ETC:-/opt/panel-configs}"
    local out="${APERTURE_ETC:-/opt/panel-configs}/reality-sni-$(date +%Y%m%d-%H%M%S).csv"
    local threads timeout; ask "Потоков" threads "10"; ask "Таймаут, сек" timeout "8"

    case "$m" in
        1)
            local myip; myip="$(curl -s4 ifconfig.me 2>/dev/null)"
            [[ -z "$myip" ]] && { warn "Не удалось определить свой IP."; return 1; }
            # /24 вокруг своего IP
            local cidr="${myip%.*}.0/24"
            info "Сканирую свой диапазон ${cidr}…"
            "$bin" -addr "$cidr" -thread "$threads" -timeout "$timeout" -out "$out" ;;
        2)
            local cidr; ask "CIDR для скана" cidr ""
            [[ -z "$cidr" ]] && { warn "Пусто."; return 1; }
            "$bin" -addr "$cidr" -thread "$threads" -timeout "$timeout" -out "$out" ;;
        3)
            local t; ask "Домен или IP" t ""
            [[ -z "$t" ]] && { warn "Пусто."; return 1; }
            "$bin" -addr "$t" -thread "$threads" -timeout "$timeout" -out "$out" ;;
        4)
            local u; ask "URL для краула" u ""
            [[ -z "$u" ]] && { warn "Пусто."; return 1; }
            "$bin" -url "$u" -thread "$threads" -timeout "$timeout" -out "$out" ;;
        *) warn "Нет такого пункта."; return 1 ;;
    esac

    echo
    if [[ -f "$out" ]]; then
        ok "Готово. Результаты: $out"
        local n; n="$(($(wc -l < "$out") - 1))"; (( n<0 )) && n=0
        echo -e "  ${C_C}Найдено годных доменов: ${n}${C_0}"
        if (( n > 0 )); then
            echo -e "  ${C_GR}Топ (host / TLS / ALPN / domain / issuer):${C_0}"
            tail -n +2 "$out" | head -10 | while IFS=, read -r host tls alpn domain issuer _; do
                printf '    %s%s%s  tls=%s alpn=%s %s%s%s\n' "$C_C" "${domain:-$host}" "$C_0" "$tls" "$alpn" "$C_GR" "$issuer" "$C_0"
            done
            echo -e "\n  ${C_GR}Критерии Reality: TLS 1.3 + ALPN h2 + valid issuer + без редиректа.${C_0}"
            echo -e "  ${C_GR}Выбранный домен впиши в serverNames и dest Reality-inbound.${C_0}"
        fi
    else
        warn "Файл результатов не создан (возможно, годных доменов не найдено)."
    fi
}

# ── compose: вставка айтемов в volumes сервиса ноды ────────────────────
COMPOSE_BAK=""   # путь бэкапа compose после ni_compose_patch
#
# КОПИЯ движка из stage/cascade.sh (casc_compose_insert): править обе.
#
# Проход 1 находит в секции services: ЦЕЛЕВОЙ сервис — по имени (типовые имена
# сервисов ноды + имя контейнера) либо по «container_name: <имя>» (имя
# контейнера или remnanode); имя приоритетнее. Проход 2 идёт только по ЕГО
# блоку — до следующего сервиса того же отступа, — поэтому в чужой сервис
# айтемы не попадают в принципе (BUG-14: раньше брался первый volumes: в файле):
#   • есть volumes: — айтемы В НАЧАЛО списка с отступом его первого элемента.
#     Пустые строки и комментарии между volumes: и первым элементом
#     пропускаются и выводятся после вставки: глядя только на следующую строку,
#     фикса «volumes: + 4» на 2-шаговом compose клеила строку с соседними
#     маунтами — «too many colons» (инцидент 22.11, нода потеряла /dev/shm);
#   • volumes: без элементов — список создаётся с шагом отступа самого файла;
#   • volumes: нет — ключ создаётся ВНУТРИ сервиса, перед его концом;
#   • после volumes: что-то есть (flow-вид [] либо inline-комментарий) —
#     отказ, файл не меняется;
#   • сервис берёт volumes из якоря (merge-ключ «<<: *base») и своего
#     volumes: не имеет — отказ: локальный ключ ПОДМЕНИЛ бы слитый, родные
#     маунты потерялись бы при валидном YAML (класс BUG-30).
# rc: 0 — вставлено; 1 — целевой сервис не найден; 2 — volumes: нестандартный
# либо merge-ключ без своего volumes:.
ni_compose_insert(){ # <cf> <контейнер> <айтем1> [айтем2] [айтем3]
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

# Вставка одной volume-строки (ядро Xray) в volumes сервиса remnanode.
ni_compose_insert_volume(){ # <cf> <айтем>
    ni_compose_insert "$1" remnanode "$2"
}

# КОПИЯ из stage/cascade.sh (casc_compose_valid): править обе.
# Валиден ли compose: 0 — да; 1 — нет; 2 — валидатора нет; 3 — не проверить:
# compose ругался ЕЩЁ ДО правки, а парсера YAML нет. Основной — docker compose
# config (на ноде он есть). Если compose ругался ещё ДО правки (чужая
# проблема — нет .env и т.п.), его вердикт после правки ничего не доказывает:
# тогда решает парсер YAML (python3 + модуль yaml). Нет ни того, ни другого —
# 2: вызывающий остаётся на проверке наличия айтемов (grep). А вот «ругался
# до правки + нет парсера» grep'ом не лечится: битый отступами compose принял
# бы правку с rc 0 — 3, вызывающий катит назад.
ni_compose_valid(){ # <cf> [1 = до правки compose уже ругался]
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

ni_compose_rollback(){ # <cf> <bak> — содержимое из бэкапа; режим файла на месте
    # бэкапа нет — НЕ трогаем compose: «cat bak > cf» сначала обрезал бы файл
    [[ -r "$2" ]] || return 1
    cat -- "$2" > "$1" 2>/dev/null || cp -- "$2" "$1"
}
# КОПИЯ из stage/cascade.sh (casc_compose_undo): править обе.
# Откат с честным отчётом о СВОЁМ провале: «файл возвращён» при неудавшемся
# cat/cp (нет места, read-only) оставил бы правленый файл, который владелец
# считает исходным. Путь бэкапа при этом остаётся на руках. Всегда rc 1
ni_compose_undo(){ # <cf> <bak> <причина>
    local cf="$1" bak="$2" why="${3:-}"
    if ni_compose_rollback "$cf" "$bak"; then
        warn "${why:+${why} — }файл возвращён к исходному (бэкап: ${bak})."
    else
        warn "${why:+${why} — }ОТКАТ НЕ УДАЛСЯ: compose может остаться правленым или битым, восстанови вручную — cp ${bak} ${cf}"
    fi
    return 1
}

# КОПИЯ из stage/cascade.sh (casc_compose_bak_path): править обе.
# Путь несуществующего бэкапа: две правки в одну секунду (ядро Xray, затем
# гео-файлы каскада) не должны перезаписывать ИСХОДНЫЙ бэкап первой правки.
ni_compose_bak_path(){ # <cf>
    local b="${1}.bak.$(date +%s)" i=0
    while [[ -e "$b" ]]; do i=$(( i + 1 )); b="${1}.bak.$(date +%s).${i}"; done
    printf '%s' "$b"
}

# КОПИЯ из stage/cascade.sh (casc_compose_patch): править обе.
# Правка compose с бэкапом и валидацией итогового YAML. 0 — айтемы вставлены И
# compose валиден; 1 — не получилось: файл не менялся (COMPOSE_BAK пуста) либо
# восстановлен из бэкапа (путь — в COMPOSE_BAK).
ni_compose_patch(){ # <cf> <контейнер> <айтем>...
    local cf="$1" cn="$2" item rc base=0
    shift 2
    COMPOSE_BAK="$(ni_compose_bak_path "$cf")"
    cp -- "$cf" "$COMPOSE_BAK" || { COMPOSE_BAK=""; warn "Не удалось сохранить бэкап ${cf} — compose не трогаю."; return 1; }
    ni_compose_valid "$cf" >/dev/null 2>&1 || base=1
    # движок отказал — файл он не менял: бэкап не нужен, снимаем (иначе остаётся
    # осиротевший .bak, а caller печатает «бэкап: …»)
    ni_compose_insert "$cf" "$cn" "$@" || { rm -f "$COMPOSE_BAK"; COMPOSE_BAK=""; return 1; }
    for item in "$@"; do
        grep -qF -- "- ${item}" "$cf" || { ni_compose_undo "$cf" "$COMPOSE_BAK" "Вставленный айтем не обнаружился в compose"; return 1; }
    done
    ni_compose_valid "$cf" "$base" >/dev/null 2>&1; rc=$?
    case "$rc" in
        1)  ni_compose_undo "$cf" "$COMPOSE_BAK" "Итоговый compose не прошёл валидацию"; return 1 ;;
        3)  ni_compose_undo "$cf" "$COMPOSE_BAK" "Compose был битый ЕЩЁ ДО правки (docker compose config уже ругался), а парсера YAML (python3-yaml) нет — итог не проверить"; return 1 ;;
        2)  info "Итоговый YAML провалидировать нечем (нет docker compose и python3-yaml) — проверь руками: docker compose -f ${cf} config -q" ;;
    esac
    return 0
}

# ═══════════════ 6) ОБНОВИТЬ XRAY-ЯДРО (логика DigneZzZ) ═══════════════
ni_xray_update(){
    step "Обновление Xray-ядра"
    [[ "$(id -u)" -eq 0 ]] || { warn "Нужен root."; return 1; }
    local dir; dir="$(ni_env_get NODE_INSTALL_DIR)"; [[ -z "$dir" ]] && dir="$NODE_INSTALL_DIR_DEF"
    [[ -f "$dir/docker-compose.yml" ]] || { warn "Нода не найдена в $dir."; return 1; }

    mkdir -p "$XRAY_DATA_DIR"; cd "$XRAY_DATA_DIR" || return 1
    command -v unzip >/dev/null 2>&1 || { apt-get update -qq; apt-get install -y -qq unzip >/dev/null; }

    # ВАЖНО (из DigneZzZ): берём /releases?per_page=1 а НЕ /latest —
    # нода часто требует pre-release Xray, а /latest отдаёт только stable.
    info "Узнаю последнюю версию Xray-core (включая pre-release)…"
    local rj tag pre
    rj="$(curl -s 'https://api.github.com/repos/XTLS/Xray-core/releases?per_page=1')"
    tag="$(printf '%s' "$rj" | grep -oP '"tag_name":\s*"\K[^"]+' | head -1)"
    pre="$(printf '%s' "$rj" | grep -oP '"prerelease":\s*\K(true|false)' | head -1)"
    [[ -z "$tag" ]] && { warn "Не удалось узнать версию Xray."; return 1; }
    [[ "$pre" == "true" ]] && warn "Последняя версия — pre-release: $tag"
    info "Версия: $tag"

    local arch fn url
    arch="$(ni_arch)"; fn="Xray-linux-${arch}.zip"
    url="https://github.com/XTLS/Xray-core/releases/download/${tag}/${fn}"
    info "Качаю $fn…"
    wget -q "$url" || { warn "Не удалось скачать Xray."; return 1; }
    # Целостность: SHA2-256 из «<файл>.dgst» того же релиза. Бинарь монтируется
    # в контейнер ноды и исполняется — «последний pre-release» без сверки хеша
    # = слепое доверие аккаунту репозитория/зеркалу. Нет .dgst или хеш не
    # сошёлся — СТОП, файл удаляется.
    wget -q "${url}.dgst" || { warn "Нет файла хешей ${fn}.dgst — обновление прервано: целостность не проверить."; rm -f "$fn"; return 1; }
    local want have
    want="$(awk -F'= *' '$1=="SHA2-256"{print $2}' "${fn}.dgst" | tr -d '[:space:]')"
    have="$(sha256sum "$fn" | awk '{print $1}')"
    rm -f "${fn}.dgst"
    if [[ -z "$want" || "$want" != "$have" ]]; then
        warn "Хеш Xray не сошёлся (в .dgst: ${want:-нет строки SHA2-256}; у файла: ${have}) — обновление прервано, файл удалён."
        rm -f "$fn"; return 1
    fi
    ok "Целостность Xray: SHA2-256 совпал с ${fn}.dgst"
    unzip -o "$fn" -d "$XRAY_DATA_DIR" >/dev/null 2>&1 || { warn "Не распаковалось."; rm -f "$fn"; return 1; }
    rm -f "$fn"; chmod +x "$XRAY_FILE"
    [[ -f "$XRAY_FILE" ]] && ok "xray-ядро обновлено: $XRAY_FILE ($tag)" || { warn "xray не найден после распаковки."; return 1; }

    # смонтировать ядро в контейнер: добавить volume + env XRAY_LOCATION (идемпотентно).
    # Успех = айтем вставлен И итоговый compose валиден (ni_compose_patch: бэкап →
    # правка → docker compose config; при провале файл возвращается).
    local cf="$dir/docker-compose.yml"
    if ! grep -qF "$XRAY_FILE:/usr/local/bin/xray" "$cf"; then
        if ni_compose_patch "$cf" remnanode "$XRAY_FILE:/usr/local/bin/xray"; then
            ok "Ядро примонтировано в compose (бэкап: ${COMPOSE_BAK})."
        else
            warn "Не удалось авто-добавить volume (нестандартный либо невалидный compose) — файл не изменён; смонтируй вручную: - $XRAY_FILE:/usr/local/bin/xray"
        fi
    fi

    local dc; dc="$(ni_dc)"
    ask_yn "Перезапустить ноду с новым ядром?" Y && { ( cd "$dir" && $dc up -d --force-recreate ); ok "Нода перезапущена."; }
}

# ═══════════════ 7) РОТАЦИЯ ЛОГОВ ═══════════════
ni_logrotate(){
    step "Ротация логов ноды"
    [[ "$(id -u)" -eq 0 ]] || { warn "Нужен root."; return 1; }
    cat > /etc/logrotate.d/remnanode <<'LR_EOF'
/var/log/remnanode/*.log {
    size 50M
    rotate 5
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
LR_EOF
    ok "logrotate настроен: /var/log/remnanode/*.log (50M ×5, compress)."
    echo -e "  ${C_GR}Docker-логи уже ограничены в compose (json-file 100m×5).${C_0}"
    echo -e "  ${C_GR}Проверка: logrotate -d /etc/logrotate.d/remnanode${C_0}"
}

# ═══════════════ 8) BACKUP / RESTORE ═══════════════
ni_backup(){
    step "Backup / Restore ноды"
    local dir; dir="$(ni_env_get NODE_INSTALL_DIR)"; [[ -z "$dir" ]] && dir="$NODE_INSTALL_DIR_DEF"
    echo -e "  ${C_C}1)${C_0} Создать бэкап"
    echo -e "  ${C_C}2)${C_0} Восстановить из бэкапа"
    local c; ask "Выбор" c ""
    case "$c" in
        1)
            [[ -d "$dir" ]] || { warn "Каталог ноды $dir не найден."; return 1; }
            # каталог бэкапов — 700 и архив сразу 600 (umask в subshell): в нём
            # node.env и deploy.env (куки); прежде tar создавал архив 644 и
            # прерывание до chmod оставляло секреты читаемыми всеми
            local bdir="/opt/aperture-backups"; install -d -m 700 "$bdir"
            # бэкапим compose + override + Caddyfile selfsteal + env + node_profile
            # (не весь /opt — только конфиги). Сертификаты сознательно НЕ в бэкапе:
            # перевыпускаемы certbot'ом, а приватный ключ — лишний секрет в архиве.
            # deploy.env основного тракта, cdn-presets/ и env вкладок Яндекс/Каскад —
            # если есть на ноде (BUG-5: без главного конфига восстановление ноды по
            # бэкапу невозможно). Ошибки tar больше не глушатся «успехом» (BUG-5):
            # проверяем rc и непустоту архива.
            local ni_etc="${APERTURE_ETC:-/opt/panel-configs}"
            local bf="$bdir/remnanode-$(date +%Y%m%d-%H%M%S).tar.gz" tar_rc=0
            ( umask 077; tar czf "$bf" -C / \
                "${dir#/}/docker-compose.yml" \
                $( [[ -f "$dir/docker-compose.override.yml" ]] && echo "${dir#/}/docker-compose.override.yml" ) \
                $( [[ -f /opt/selfsteal/Caddyfile ]] && echo "opt/selfsteal/Caddyfile" ) \
                $( [[ -f /opt/selfsteal/Caddyfile.full ]] && echo "opt/selfsteal/Caddyfile.full" ) \
                $( [[ -f /opt/selfsteal/Caddyfile.no80 ]] && echo "opt/selfsteal/Caddyfile.no80" ) \
                $( [[ -f /opt/panel-configs/node_profile.json ]] && echo "opt/panel-configs/node_profile.json" ) \
                $( [[ -f "$NODEENV" ]] && echo "${NODEENV#/}" ) \
                $( [[ -f "$ENV_FILE" ]] && echo "${ENV_FILE#/}" ) \
                $( [[ -d "$ni_etc/cdn-presets" ]] && echo "${ni_etc#/}/cdn-presets" ) \
                $( [[ -f "$ni_etc/yandex.env" ]] && echo "${ni_etc#/}/yandex.env" ) \
                $( [[ -f "$ni_etc/cascade.env" ]] && echo "${ni_etc#/}/cascade.env" ) \
                2>/dev/null ) || tar_rc=$?
            if (( tar_rc != 0 )) || [[ ! -s "$bf" ]]; then
                rm -f "$bf"
                warn "Бэкап НЕ создан: tar завершился с ошибкой (rc=${tar_rc}) или архив пуст."
                return 1
            fi
            chmod 600 "$bf"   # в архиве node.env (домен/метод серта) и deploy.env (куки)
            ok "Бэкап создан: $bf ($(du -h "$bf" | cut -f1))"
            ;;
        2)
            local bdir="/opt/aperture-backups"
            [[ -d "$bdir" ]] || { warn "Нет каталога бэкапов ($bdir)."; return 1; }
            echo -e "  ${C_GR}Доступные бэкапы:${C_0}"
            ls -1t "$bdir"/*.tar.gz 2>/dev/null | head -10 | nl -w2 -s') '
            local f; ask "Путь к бэкапу для восстановления" f ""
            # только обычный файл прямо в каталоге бэкапов: без symlink и без
            # «../» в середине пути (распаковка идёт в корень — чужие пути не берём)
            [[ -f "$f" && ! -L "$f" && "$(dirname -f "$f")" == "$bdir" && "$f" == "$bdir"/*.tar.gz ]] \
                || { warn "Нужен существующий архив *.tar.gz прямо в каталоге ${bdir} (без symlink и подкаталогов — распаковка идёт в корень)."; return 1; }
            ask_yn "Восстановить $f? (перезапишет текущие конфиги)" N || { info "Отменено."; return 0; }
            tar xzf "$f" -C / && ok "Восстановлено из $f." || warn "Ошибка распаковки."
            echo -e "  ${C_GR}Перезапусти ноду: cd $dir && $(ni_dc) up -d${C_0}"
            ;;
        *) warn "Нет такого пункта." ;;
    esac
}

# ═══════════════ 9) SMOKE-ТЕСТ (идея vff, своя реализация) ═══════════════
ni_smoke(){
    step "Smoke-тест ноды (взлетело?)"
    local dir port; dir="$(ni_env_get NODE_INSTALL_DIR)"; [[ -z "$dir" ]] && dir="$NODE_INSTALL_DIR_DEF"
    port="$(ni_env_get NODE_PORT_INST)"; [[ -z "$port" ]] && port=2222
    local pass=0 fail=0

    _check(){ local name="$1" cond="$2"
        if eval "$cond"; then echo -e "  ${C_G}[✓]${C_0} $name"; pass=$((pass+1)); else echo -e "  ${C_R}[✗]${C_0} $name"; fail=$((fail+1)); fi; }

    # 1. контейнер Up
    _check "Контейнер remnanode запущен" \
        "docker ps --filter name=remnanode --format '{{.Status}}' 2>/dev/null | grep -q Up"
    # 2. порт ноды слушается
    _check "Порт ноды :$port слушается" "ni_port_busy $port"
    # 3. /dev/shm смонтирован в контейнер
    _check "/dev/shm проброшен в контейнер" \
        "docker inspect remnanode --format '{{range .Mounts}}{{.Source}}{{end}}' 2>/dev/null | grep -q /dev/shm"
    # 4. образ remnawave/node
    _check "Образ remnawave/node" \
        "docker inspect remnanode --format '{{.Config.Image}}' 2>/dev/null | grep -qi remnawave/node"
    # 5. логи без крит-ошибок за последнюю минуту
    _check "Нет фатальных ошибок в логах (1 мин)" \
        "! docker logs remnanode --since 1m 2>&1 | grep -qiE 'panic|fatal|failed to start'"
    # 6. cap NET_ADMIN
    _check "cap NET_ADMIN присутствует" \
        "docker inspect remnanode --format '{{.HostConfig.CapAdd}}' 2>/dev/null | grep -q NET_ADMIN"
    # 7. ufw и фронт :80 заглушки следуют портам Xray (автосинк установлен):
    #    dry-режим скрипта печатает «would-…» на каждое расхождение — их нет = синхронно
    _check "UFW и фронт :80 заглушки синхронны с портами Xray (fw-sync)" \
        "[[ -x '${NI_FW_SYNC_BIN}' ]] && ! APERTURE_FW_DRY=1 '${NI_FW_SYNC_BIN}' 2>/dev/null | grep -q 'would-'"

    echo
    if [[ "$fail" -eq 0 ]]; then
        ok "Все проверки пройдены ($pass/$((pass+fail))) — нода взлетела."
    else
        warn "Провалено проверок: $fail из $((pass+fail)). Смотри детали выше."
        echo -e "  ${C_GR}Логи: cd $dir && $(ni_dc) logs --tail 50${C_0}"
    fi
}

# ═══════════════ 10) ДИАГНОСТИКА (переиспользуем casc_detect) ═══════════════
ni_diag(){
    if declare -f casc_show_detect >/dev/null 2>&1; then
        casc_show_detect
    else
        step "Диагностика окружения"
        echo -e "  ${C_C}docker compose:${C_0} $(ni_dc || echo 'НЕ НАЙДЕН')"
        local st; st="$(docker ps --filter name=remnanode --format '{{.Names}}: {{.Status}}' 2>/dev/null)"
        echo -e "  ${C_C}нода:${C_0} ${st:-не запущена}"
        local dir; dir="$(ni_env_get NODE_INSTALL_DIR)"; echo -e "  ${C_C}каталог:${C_0} ${dir:-—}"
    fi
}

# ─────────────── меню ───────────────
node_install_menu(){
cat <<EOF

$(echo -e "${C_C}")╔═══════════════════════════════════════╗
║  Установка ноды VPN                   ║
╠═══════════════════════════════════════╣
║  ── Установка ──                      ║
║  1) Установить ноду                   ║
║  (предложит оптимизацию сначала)      ║
║  2) Selfsteal маскировка              ║
║  3) Статус selfsteal (серт)           ║
║  4) TLS/SNI сканер (Reality)          ║
║  5) Добавить в панель (API)   soon    ║
╠═══════════════════════════════════════╣
║  ── Обслуживание ──                   ║
║  6) Обновить Xray-ядро                ║
║  7) Ротация логов                     ║
║  8) Backup / Restore ноды             ║
╠═══════════════════════════════════════╣
║  ── Диагностика ──                    ║
║  9) Smoke-тест (взлетело?)            ║
║ 10) Диагностика окружения             ║
╠═══════════════════════════════════════╣
║  0) Назад                             ║
╚═══════════════════════════════════════╝$(echo -e "${C_0}")
EOF
}

node_install_run(){
    while true; do
        node_install_menu
        local c; ask "Выбор" c ""
        case "$c" in
            1) ni_install ;;
            2) ni_selfsteal ;;
            3) ni_selfsteal_status ;;
            4) ni_tls_scan ;;
            5) info "Добавление в панель через API — пока не готово (soon)." ;;
            6) ni_xray_update ;;
            7) ni_logrotate ;;
            8) ni_backup ;;
            9) ni_smoke ;;
            10) ni_diag ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
    done
}
