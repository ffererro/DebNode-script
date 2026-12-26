#!/usr/bin/env bash
# lib/firewall.sh — UFW-политика ноды + модуль AntiScanner.
#
# Базовая логика (eGamesAPI): наружу SSH(22) + HTTP(80, постоянно — РКН-чеклист)
# + HTTPS(443); сервисный порт ноды (NODE_PORT, по умолч. 2222) открыт ТОЛЬКО
# для IP сервера панели.
#
# AntiScanner (интеграция github.com/sngvy/AntiScanner, GPL-3.0; архитектура
# ipset — как в актуальной версии апстрима):
#   • блок-лист ~2000 подсетей (ГРЧЦ/CyberOK, ESPD/RSNet, Nessly Group, Censys,
#     Shodan, VK LLC, Group-IB, Netlas, FOFA/ZoomEye/360 Quake… + IPv6) живёт в
#     НАБОРАХ ipset hash:net (aperture_as4/aperture_as6); ufw-файлы не раздуваются,
#     обновление = атомарный ipset swap за доли секунды;
#   • два независимых источника МЕРЖАТСЯ: агрегатор sngvy (мировые+РУ) и
#     профильный список СКИПА/CyberOK (tread-lightly/CyberOK_Skipa_ips — самый
#     свежий по госсканерам); у каждого свой кеш с sha256 — даун одного не
#     сужает список, в логе видно «обновлён/не изменился/из кеша»; мерж без
#     изменений (хэш совпал) не трогает наборы — но пропуск только при сверке
#     ЖИВЫХ наборов (число элементов): опустевший после неудачного restore
#     набор перезагружается, а не остаётся пустым;
#   • защита от испорченного ответа: тело источника проверяется ДО записи в его
#     кеш (<10 валидных CIDR или <25% прежнего кеша — ответ бракуется, работает
#     старый кеш); мерж, схлопнувшийся до <25% прошлой сборки, не применяется;
#   • before.rules ссылается на наборы по имени (`-m set --match-set`) ПЕРВЫМ
#     правилом цепочки; на старте наборы восстанавливает юнит ДО ufw —
#     iptables-restore падает целиком, если набора ещё нет;
#   • источники: gist sngvy + raw СКИПА → снапшот на раздаче APERTURE — вторая
#     ступень за КАЖДЫМ первичным: тянется, когда хоть один первичный не дал
#     ни сети, ни кеша (иначе свежая нода с недоступным gist'ом жила бы на
#     одном СКИПА, а нода со старым кешем падала в «мерж сузился») → локальный
#     кеш мержа (правила не слетают даже без сети); валидация CIDR (маска не
#     шире /8 и /16);
#   • защита от аномальных TCP-флагов (NULL/Xmas/SYN-FIN/SYN-RST, NEW без SYN)
#     в /etc/ufw/before{,6}.rules;
#   • освежение: systemd-таймер 03:20 с джиттером (Persistent — простой ноды
#     догоняется) + два oneshot на старте; logrotate на лог обновлений. Старая
#     cron-запись снимается только когда таймер реально включён, «залипший»
#     update-юнит прежней версии гасится — иначе таймер по нему no-op.
# Зависит от common.sh.

# ── Константы AntiScanner ────────────────────────────────────────────
ANTISCANNER_URL="https://gist.githubusercontent.com/sngvy/07cee7ac810c9d222fbebddff8c1d1b8/raw/blacklist.txt"
ANTISCANNER_URL_SKIPA="https://raw.githubusercontent.com/tread-lightly/CyberOK_Skipa_ips/main/lists/skipa_cidr.txt"
ANTISCANNER_FALLBACK="${DIST_BASE:-https://raw.githubusercontent.com/ffererro/DebNode-script/main}/waf/antiscanner.list"
ANTISCANNER_LIST="${APERTURE_ETC}/antiscanner.list"     # кеш итогового мержа (последняя успешная сборка)
ANTISCANNER_SRC_DIR="${APERTURE_ETC}/antiscanner-src"   # по-источниковые кеши: <имя>.list + <имя>.sha256
ANTISCANNER_UPDATER="/usr/local/bin/aperture-antiscanner.sh"
ANTISCANNER_LOG="/var/log/aperture-antiscanner.log"
ANTISCANNER_UNIT="aperture-antiscanner.service"          # обновление: boot + по таймеру
ANTISCANNER_UNIT_IPSET="aperture-antiscanner-ipset.service" # restore наборов ДО ufw на старте
ANTISCANNER_TIMER="aperture-antiscanner.timer"           # ежедневное освежение (вместо cron)
ANTISCANNER_SET4="aperture_as4"                          # ipset hash:net, сканеры v4
ANTISCANNER_SET6="aperture_as6"                          # ipset hash:net, сканеры v6
ANTISCANNER_TAG="AntiScanner-Block"                      # тег легаси-правил ufw (до-ipset версии)
FW_UFW_DIR="${FW_UFW_DIR:-/etc/ufw}"                     # перенаправляется тестами
FW_SYSTEMD_DIR="${FW_SYSTEMD_DIR:-/etc/systemd/system}"  # каталог юнитов (перенаправляется тестами)

firewall_setup(){
    local panel_ip="$1" node_port="${2:-2222}"
    step "Настройка firewall (UFW)"
    deps_check ufw

    is_ipv4 "$panel_ip" || die "PANEL_IP не похож на IPv4: ${panel_ip}"

    # SSH — через общий lockout-гвард (common.sh: fw_ssh_allow): открываем всё,
    # где процесс sshd реально слушает, иначе выбранный порт (NI_SSH_PORT /
    # SSH_CONNECTION / 22) — и он обязан слушаться. Прежде был хардкод 22 с
    # заглушённой ошибкой: на sshd с нестандартным портом «allow 22 + enable»
    # запирал ноду (спасала только консоль провайдера). Гвард — ДО любых правил.
    fw_ssh_allow || die "Настройка firewall остановлена: без порта SSH включать UFW нельзя."

    # базовые правила
    ufw allow 443/tcp comment 'HTTPS' >/dev/null 2>&1 || true
    # :80 открыт ПОСТОЯННО: HAProxy держит на нём 301-редирект (РКН-чеклист)
    # и/или mts-ориджин — закрывать нельзя, продление сертов стопит сам haproxy
    ufw allow 80/tcp  comment 'HTTP 301 (RKN)' >/dev/null 2>&1 || true

    # сервисный порт ноды — только с IP панели
    # сначала снимем возможное широкое правило, затем добавим точечное
    ufw delete allow "${node_port}/tcp" >/dev/null 2>&1 || true
    ufw allow from "$panel_ip" to any port "$node_port" proto tcp \
        comment 'Remnawave node <- panel' >/dev/null 2>&1 \
        || die "Не удалось добавить правило для порта ${node_port}."

    # включить, если выключен (не трогаем, если уже активен с правилами)
    if ! ufw status | grep -q "Status: active"; then
        warn "Включаю UFW (SSH на ${FW_SSH_LABEL} уже разрешён, соединение не оборвётся)…"
        ufw --force enable >/dev/null 2>&1 || die "Не удалось включить UFW."
    fi
    ufw reload >/dev/null 2>&1 || true

    ok "Firewall: ${FW_SSH_LABEL} + 80 + 443 — наружу; ${node_port} — только с ${panel_ip}."
}

# Показать релевантные правила (для статуса)
firewall_status(){
    command -v ufw >/dev/null 2>&1 || { warn "ufw не установлен."; return 1; }
    # BUG-18: прежний grep по подстрокам «22|443|2222» матчит цифры внутри IP
    # и комментариев (правило с адресом .22 попадало в вывод). Порт — ТОЛЬКО
    # первое поле строки («<порт>[/tcp|udp]», как его печатает ufw; для v6
    # строк то же «22/tcp»), плюс строки ноды (теги Remnawave) и статус.
    # Матч по всей строке снова зацепал бы комментарии правил: «8443/tcp …
    # # like 443 for tests» попадал в вывод как «правило 443».
    ufw status | awk '/^Status:/ || /Remnawave/ || $1 ~ /^(22|80|443|2222)(\/(tcp|udp))?$/' || true
}

# ══════════════════════════════════════════════════════════════════════
#  МОДУЛЬ ANTISCANNER — блок сканеров (ГРЧЦ/Shodan/Censys/VK/Netlas/…)
# ══════════════════════════════════════════════════════════════════════

# Рендер блока TCP-flags для ufw before.rules (iptables-restore синтаксис).
# Аномальные сканы: NULL, Xmas, SYN+FIN, SYN+RST, «все флаги», NEW без SYN.
_fw_tcpflags_lines(){ # <chain>
    cat <<EOF
# --- AntiScanner-TCP-Flags: начало ---
-A $1 -p tcp --tcp-flags ALL NONE -j DROP
-A $1 -p tcp --tcp-flags ALL ALL -j DROP
-A $1 -p tcp --tcp-flags ALL FIN,URG,PSH -j DROP
-A $1 -p tcp --tcp-flags ALL SYN,RST,ACK,FIN,URG -j DROP
-A $1 -p tcp --tcp-flags SYN,RST SYN,RST -j DROP
-A $1 -p tcp --tcp-flags SYN,FIN SYN,FIN -j DROP
-A $1 -p tcp ! --syn -m conntrack --ctstate NEW -j DROP
# --- AntiScanner-TCP-Flags: конец ---
EOF
}

# Вставка блока TCP-flags перед первым COMMIT в before{,6}.rules.
# Идемпотентно: по маркеру AntiScanner-TCP-Flags. ufw reload зовёт вызывающий.
_fw_tcpflags_install(){
    local f chain tmp
    for f in "${FW_UFW_DIR}/before.rules" "${FW_UFW_DIR}/before6.rules"; do
        [[ -f "$f" ]] || continue
        chain="ufw-before-input"
        [[ "$f" == *before6* ]] && chain="ufw6-before-input"
        grep -q "AntiScanner-TCP-Flags" "$f" && continue
        tmp="$(mktemp)"
        awk -v block="$(_fw_tcpflags_lines "$chain")" '
            /^COMMIT/ && !ins { print block; ins=1 }
            { print }
        ' "$f" > "$tmp" && mv -f "$tmp" "$f"
    done
}

# Вырезание блока TCP-flags (для полного удаления модуля).
_fw_tcpflags_remove(){
    local f tmp
    for f in "${FW_UFW_DIR}/before.rules" "${FW_UFW_DIR}/before6.rules"; do
        [[ -f "$f" ]] || continue
        grep -q "AntiScanner-TCP-Flags" "$f" || continue
        tmp="$(mktemp)"
        awk '/AntiScanner-TCP-Flags: начало/ { skip=1 }
             !skip { print }
             /AntiScanner-TCP-Flags: конец/ { skip=0 }' "$f" > "$tmp" \
            && mv -f "$tmp" "$f"
    done
}

# Рендер блока ipset для ufw before.rules: DROP источника из набора сканеров.
_fw_ipset_lines(){ # <chain> <set>
    cat <<EOF
# --- AntiScanner-IPSet: начало ---
-A $1 -m set --match-set $2 src -j DROP
# --- AntiScanner-IPSet: конец ---
EOF
}

# Вставка ipset-блока в before{,6}.rules ПЕРВЫМ правилом цепочки — сразу
# после «# End required lines» (до conntrack-ACCEPT и allow'ов ufw), в
# нестандартном файле — хотя бы перед COMMIT. Идемпотентно по маркеру:
# прошлый блок вырезается, свежий вставляется. ufw reload зовёт вызывающий.
_fw_ipset_install(){
    local f chain set tmp
    for f in "${FW_UFW_DIR}/before.rules" "${FW_UFW_DIR}/before6.rules"; do
        [[ -f "$f" ]] || continue
        chain="ufw-before-input"; set="$ANTISCANNER_SET4"
        [[ "$f" == *before6* ]] && { chain="ufw6-before-input"; set="$ANTISCANNER_SET6"; }
        tmp="$(mktemp)"
        sed '/# --- AntiScanner-IPSet: начало ---/,/# --- AntiScanner-IPSet: конец ---/d' "$f" > "$tmp"
        if grep -q '^# End required lines' "$tmp"; then
            awk -v block="$(_fw_ipset_lines "$chain" "$set")" '
                { print }
                /^# End required lines/ && !ins { print block; ins=1 }
            ' "$tmp" > "$f"
        else
            warn "В $f нет «# End required lines» — блок вставлен перед COMMIT (проверь порядок правил)."
            awk -v block="$(_fw_ipset_lines "$chain" "$set")" '
                /^COMMIT/ && !ins { print block; ins=1 }
                { print }
            ' "$tmp" > "$f"
        fi
        rm -f "$tmp"
    done
}

# Вырезание ipset-блока (для полного удаления модуля).
_fw_ipset_remove(){
    local f tmp
    for f in "${FW_UFW_DIR}/before.rules" "${FW_UFW_DIR}/before6.rules"; do
        [[ -f "$f" ]] || continue
        grep -q "AntiScanner-IPSet" "$f" || continue
        tmp="$(mktemp)"
        sed '/# --- AntiScanner-IPSet: начало ---/,/# --- AntiScanner-IPSet: конец ---/d' "$f" > "$tmp" \
            && mv -f "$tmp" "$f"
    done
}

# Чистка легаси-правил до-ipset версии (тысячи deny по подсети в user.rules).
# Обе формы: iptables-строки несут тег plaintext, а «### tuple ###» (источник
# истины — ufw перегенерирует файл из неё) хранит комментарий hex-кодированным.
_fw_as_legacy_cleanup(){
    local tag_hex f
    tag_hex="$(printf %s "$ANTISCANNER_TAG" | od -An -tx1 | tr -d ' \n')"
    for f in "${FW_UFW_DIR}/user.rules" "${FW_UFW_DIR}/user6.rules"; do
        [[ -f "$f" ]] && sed -i -e "/${ANTISCANNER_TAG}/d" -e "/${tag_hex}/d" "$f"
    done
}

# Запись standalone-апдейтера (systemd/ручной запуск без окружения m.sh).
# Подкоманды: (без аргументов) — собрать мерж из источников и обновить наборы;
# restore — наполнить наборы из кеша мержа БЕЗ сети (boot-путь до ufw: сеть
# ещё не поднята, а iptables-restore падает на отсутствующем наборе).
# ufw апдейтер НЕ трогает: before.rules ссылается на наборы по имени.
_fw_antiscanner_updater_write(){
    # Пишем во временный файл и подменяем атомарно (tmp + mv, как
    # ni_fw_sync_install): таймер/boot-oneshot могут зайти в апдейтер в момент
    # переустановки — «cat >» на месте обрезал бы файл, и параллельный bash
    # дочитал бы новый текст со старого смещения. mktemp — рядом с целью (одна
    # ФС для rename); 0755 ставим ДО mv: половинчатого файла с правами на
    # исполнение не бывает.
    local tmp
    tmp="$(mktemp "${ANTISCANNER_UPDATER}.XXXXXX")" || return 1
    cat > "$tmp" <<'EOF'
#!/bin/bash
# aperture-antiscanner — сборка и обновление ipset-наборов сканеров
# (ГРЧЦ/CyberOK СКИПА/Shodan/Censys/…).
# Ставится lib/firewall.sh (AntiScanner). Наборы aperture_as4/aperture_as6
# (hash:net) подменяются атомарным swap — между подменами нет окна, когда
# сканеры проходят; before.rules ссылается на наборы по имени, ufw после
# обновления списка не перезагружается.
#
# Умная сборка: ДВА независимых источника мержатся и дедупятся, у каждого
# свой кеш с sha256 — в логе видно «обновлён/не изменился/из кеша», даун
# одного источника не сужает мерж (работает его последний удачный вариант),
# а мерж без изменений (хэш совпал с прошлой сборкой) не трогает наборы.
#
# Защита от испорченного ответа и от «молча пустых» наборов:
#   • тело источника проверяется ДО записи в его кеш: меньше 10 валидных CIDR
#     или меньше 25% от прежнего кеша — ответ бракуется, работает старый кеш;
#   • мерж, схлопнувшийся меньше чем до 25% прошлой сборки, не применяется
#     (ANTISCANNER_ALLOW_SHRINK=1 снимает порог — если список реально почистили);
#   • хэш-пропуск сверяет ЖИВЫЕ наборы (число элементов против чисел сборки):
#     набор, опустевший после неудачного restore на старте, перезагружается;
#   • непустой список обязан дать непустой временный набор — иначе рабочий
#     набор не подменяется (пустышка не фиксируется хэш-пропуском);
#   • снапшот раздачи — вторая ступень за каждым первичным: тянется, когда
#     хоть один первичный не дал ни сети, ни кеша ИЛИ его кеш старше 14 дней
#     (источник, похоже, ушёл навсегда, а не «сеть лежит»). Пока у обоих
#     первичных есть свежий кеш — раздачу не дёргаем. Порог «сузился» действует
#     и на мерж со снапшотом: список втрое меньше прежнего — та же потеря
#     списка. Исключение одно — живой набор пуст (restore на старте не удался):
#     сузившийся валидный список лучше отсутствия блокировки;
#   • временные файлы — в своём каталоге, снимаются trap'ом на любом выходе
#     (systemd шлёт TERM по TimeoutStartSec — «повешенные» в /tmp тела
#     источников больше не остаются).
# cwd мог быть удалён (m.sh запускают из temp-каталога, которого к моменту
# вызова уже нет) — иначе shell-init падает getcwd-ошибкой; уходим в корень.
cd /
URL_MAIN="__URL_MAIN__"
URL_SKIPA="__URL_SKIPA__"
URL_FALLBACK="__URL_FALLBACK__"
CACHE="__CACHE__"              # итоговый мерж последней успешной сборки
SRC_DIR="__SRC_DIR__"          # кеши источников: <имя>.list + <имя>.sha256
SET4="__SET4__"
SET6="__SET6__"
MIN_V4=10   # защита от битого списка: меньше v4-подсетей — не применяем
MIN_SHARE=4 # ответ источника / мерж меньше 1/4 (25%) прежнего — похоже на обрыв
MAX_AGE_DAYS=14   # кеш источника старше — источник считается пропавшим (вторая ступень)

log(){ echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }
# то же в stderr: для вызовов внутри $( ) — там stdout захватывает вызывающий
# (systemd при StandardError=append: дописывает stderr в тот же лог)
logw(){ log "$*" >&2; }

# singleton: таймер + boot-oneshot + ручной запуск не должны мешать друг другу.
# Группа с 2>/dev/null: без неё строка ошибки утекала в лог при недоступном
# каталоге (9> обрабатывается раньше 2>/dev/null в той же команде).
LOCK_DIR="${XDG_RUNTIME_DIR:-/run}"
{ exec 9>"${LOCK_DIR}/aperture-antiscanner.lock"; } 2>/dev/null || exec 9>/dev/null
flock -w 120 9 || { log "[ERROR] блокировка занята другим экземпляром"; exit 1; }

# Все временные файлы апдейтера живут здесь и снимаются на ЛЮБОМ выходе —
# в т.ч. по TERM от systemd (TimeoutStartSec): прежде тело источника, скачанное
# перед убийством, оставалось в /tmp. TERM переводим в обычный выход, чтобы
# trap EXIT отработал наверняка. INT (Ctrl-C) — наоборот: апдейтер обязан
# ГИБНУТЬ от сигнала, а не «выйти с 130»: иначе родительская установка
# (antiscanner_setup) считает прогон обычным сбоем и идёт дальше — правила,
# перезагрузку ufw, юниты. Каталог снимаем сами и переводим сигнал в default.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/aperture-antiscanner.XXXXXX")" || { log "[ERROR] не создать рабочий каталог"; exit 1; }
trap 'rm -rf "$WORK"' EXIT
trap 'exit 143' TERM
trap 'rm -rf "$WORK"; trap - INT; kill -s INT $$' INT

create_sets(){
    ipset create -exist "$SET4" hash:net family inet  hashsize 4096 maxelem 262144
    ipset create -exist "$SET6" hash:net family inet6 hashsize 1024 maxelem 262144
}

# Число элементов живого набора («Number of entries» из ipset list -t).
# Пустая строка — набора нет либо ответ не разобрался (вызывающие не считают
# это нулём, а ведут себя как «сверка невозможна»).
set_count(){ # <set>
    LC_ALL=C ipset list -t "$1" 2>/dev/null | awk -F': ' '/Number of entries/{print $2}'
}

# Атомарная загрузка: наполняем временный набор и меняем местами с рабочим —
# между flush и fill нет окна, когда сканеры проходят.
load_set(){ # <set> <family> <hashsize> <file>
    local set="$1" fam="$2" hs="$3" file="$4" tmp="${1}_tmp" net want got
    ipset destroy "$tmp" 2>/dev/null
    ipset create "$tmp" hash:net family "$fam" hashsize "$hs" maxelem 262144 || return 1
    if [[ -s "$file" ]]; then
        if ! sed "s|^|add $tmp |" "$file" | ipset restore -exist 2>/dev/null; then
            log "[WARNING] пакетная загрузка $set не прошла — добавляю по одной"
            ipset flush "$tmp" 2>/dev/null
            while IFS= read -r net; do
                ipset add -exist "$tmp" "$net" 2>/dev/null || log "[WARNING] пропущена запись: $net"
            done < "$file"
        fi
        # пост-условие: непустой список обязан дать непустой набор. Без этого
        # swap молча подменил бы рабочий список пустым, а SUCCESS и хэш-пропуск
        # это зафиксировали бы («20 v4» в логе — из файла, а не из набора).
        want="$(wc -l < "$file")"; got="$(set_count "$tmp")"
        if [[ -n "$got" && "$got" -eq 0 && "$want" -gt 0 ]]; then
            log "[ERROR] во временный набор $tmp не попало ни одной записи из $want — рабочий набор $set не трогаю"
            ipset destroy "$tmp" 2>/dev/null
            return 1
        fi
        [[ -n "$got" ]] || log "[WARNING] не прочитать число элементов $tmp — подменяю без пост-проверки"
    fi
    ipset swap "$tmp" "$set" || { ipset destroy "$tmp" 2>/dev/null; return 1; }
    ipset destroy "$tmp" 2>/dev/null
}

# Валидация: только корректные CIDR. Слишком широкие сети (v4 шире /8, v6 шире
# /16) отбрасываем — испорченный список не должен закрыть пол-интернета
# вместе с панелью и SSH.
validate(){ # <raw> <out4> <out6>
    awk -v f4="$2" -v f6="$3" '
    {
        gsub(/\r/, ""); sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "")
        if ($0 == "" || $0 ~ /^#/) next
        s = $0; p = ""
        i = index(s, "/")
        if (i) {
            p = substr(s, i + 1); s = substr(s, 1, i - 1)
            if (p !~ /^[0-9]+$/) next
        }
        if (s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
            n = split(s, a, ".")
            for (k = 1; k <= n; k++) if (a[k] + 0 > 255) next
            if (p == "") p = 32
            if (p + 0 < 8 || p + 0 > 32) next
            print s "/" p >> f4
        } else if (s ~ /^[0-9a-fA-F:]+$/ && s ~ /:.*:/) {
            if (p == "") p = 128
            if (p + 0 < 16 || p + 0 > 128) next
            print s "/" p >> f6
        }
    }' "$1"
}

# Сколько валидных CIDR (v4+v6) в файле — той же validate, что готовит наборы.
count_valid(){ # <file>
    local d n
    d="$(mktemp -d)" || { echo 0; return; }
    : > "$d/v4"; : > "$d/v6"     # отдельные команды: «: > a b» файл b не создаёт
    validate "$1" "$d/v4" "$d/v6"
    n="$(( $(wc -l < "$d/v4") + $(wc -l < "$d/v6") ))"
    rm -rf "$d"
    echo "$n"
}

# Тянуть один источник в его личный кеш: <имя> <url>. Статус в stdout:
#   updated   — сеть отдала новый контент (sha256 изменился)
#   unchanged — сеть отдала то же самое (sha256 совпал — «получил/не получил»)
#   stale     — сеть молчит ИЛИ ответ забракован, в мерж уходит прошлый удачный
#               кеш источника (свежий — моложе MAX_AGE_DAYS)
#   old       — то же, но кеш старше MAX_AGE_DAYS: источник, похоже, ушёл
#               навсегда (404), а не «сеть лежит» — нужна вторая ступень
#   missing   — ни сети, ни кеша — источник в мерж не попадает
# Тело проверяется ДО записи в кеш: источник, ответивший HTTP 200 не-списком
# (испорченная/обрезанная публикация, заглушка провайдера), не должен затирать
# последний удачный кеш — иначе мерж молча сузился бы до второго источника.
# Предупреждения — в stderr: функция вызывается внутри $( ).
fetch_source(){ # <name> <url>
    local name="$1" url="$2" tmp h old fresh prev
    tmp="$WORK/${name}.body"; : > "$tmp"
    if curl -fsSL --max-time 30 "$url" -o "$tmp" 2>/dev/null && [[ -s "$tmp" ]]; then
        fresh="$(count_valid "$tmp")"
        if (( fresh < MIN_V4 )); then
            : > "$tmp"
            logw "[WARNING] источник ${name}: в ответе ${fresh} валидных CIDR (< ${MIN_V4}) — похоже на повреждённый список, кеш не трогаю"
            if [[ -s "${SRC_DIR}/${name}.list" ]]; then echo "stale"; else echo "missing"; fi
            return
        fi
        if [[ -s "${SRC_DIR}/${name}.list" ]]; then
            prev="$(count_valid "${SRC_DIR}/${name}.list")"
            if (( prev > 0 && fresh * MIN_SHARE < prev )); then
                : > "$tmp"
                logw "[WARNING] источник ${name}: в ответе ${fresh} подсетей против ${prev} в кеше (<25%) — похоже на обрезанный список, кеш не трогаю"
                echo "stale"
                return
            fi
        fi
        h="$(sha256sum "$tmp" | awk '{print $1}')"
        old="$(cat "${SRC_DIR}/${name}.sha256" 2>/dev/null)"
        mkdir -p "$SRC_DIR"
        # кеш и его хэш обязаны записаться: иначе статус «updated» врёт (в мерж
        # ушёл бы прежний кеш), а следующая сборка снова приняла бы его за новый
        if ! { mv -f "$tmp" "${SRC_DIR}/${name}.list" \
                && printf '%s\n' "$h" > "${SRC_DIR}/${name}.sha256"; }; then
            logw "[WARNING] источник ${name}: не удалось записать кеш в ${SRC_DIR} — работаю на прежнем"
            if [[ -s "${SRC_DIR}/${name}.list" ]]; then echo "stale"; else echo "missing"; fi
            return
        fi
        [[ "$h" == "$old" ]] && echo "unchanged" || echo "updated"
    elif [[ -s "${SRC_DIR}/${name}.list" ]]; then
        : > "$tmp"
        if [[ -n "$(find "${SRC_DIR}/${name}.list" -mtime +"$MAX_AGE_DAYS" 2>/dev/null)" ]]; then
            logw "[WARNING] источник ${name}: недоступен, кеш старше ${MAX_AGE_DAYS} дней"
            echo "old"
        else
            echo "stale"
        fi
    else
        : > "$tmp"; echo "missing"
    fi
}

# restore: boot-путь до ufw — только итоговый кеш мержа, сеть не трогаем
# (30-секундные curl-таймауты здесь задержали бы старт firewall).
if [[ "${1:-update}" == "restore" ]]; then
    create_sets
    TMPD="$WORK/restore"; mkdir -p "$TMPD"
    : > "$TMPD/v4"; : > "$TMPD/v6"
    if [[ -s "$CACHE" ]]; then
        validate "$CACHE" "$TMPD/v4" "$TMPD/v6"
    fi
    # без кеша наборы лишь созданы (ufw стартует, правило --match-set не валит
    # restore) — но сканеры НЕ блокируются: говорить об этом честно, а не «OK».
    # Пустой файл и рабочего набора не касается: ручной restore без кеша не
    # вычищает то, что уже стоит
    if [[ ! -s "$TMPD/v4" && ! -s "$TMPD/v6" ]]; then
        log "[WARNING] restore: кеш мержа пуст или отсутствует ($CACHE) — наборы не наполнены, сканеры не блокируются, пока не пройдёт обновление после сети (таймер/boot-oneshot)"
        exit 0
    fi
    # rc всегда 0: по Requires= от этого юнита зависит update-юнит — ненулевой
    # выход restore не дал бы ему стартовать. О неполном наполнении — WARNING
    r4=0; r6=0
    load_set "$SET4" inet 4096 "$TMPD/v4" || { log "[WARNING] restore: не удалось наполнить $SET4"; r4=1; }
    load_set "$SET6" inet6 1024 "$TMPD/v6" || { log "[WARNING] restore: не удалось наполнить $SET6"; r6=1; }
    if (( r4 == 0 && r6 == 0 )); then
        log "[OK] restore из кеша: наборы готовы до старта ufw (освежат таймер/boot-oneshot)"
    else
        log "[WARNING] restore: наборы наполнены НЕ полностью (см. выше) — обновление после сети (таймер/boot-oneshot) перезагрузит их"
    fi
    exit 0
fi

# update: наборы создаём ЗАРАНЕЕ — даже при полном отказе сети они существуют
# и before.rules с --match-set не валит ufw
create_sets
mkdir -p "$SRC_DIR"

ST_MAIN="$(fetch_source sngvy  "$URL_MAIN")"
ST_SKIPA="$(fetch_source skipa "$URL_SKIPA")"

RAW="$WORK/raw"; V4="$WORK/v4"; V6="$WORK/v6"
: > "$RAW"; : > "$V4"; : > "$V6"     # validate создаёт файл только на первой записи
[[ -s "${SRC_DIR}/sngvy.list" ]] && cat "${SRC_DIR}/sngvy.list" >> "$RAW"
[[ -s "${SRC_DIR}/skipa.list" ]] && cat "${SRC_DIR}/skipa.list" >> "$RAW"
used="sngvy:${ST_MAIN} skipa:${ST_SKIPA}"

# снапшот раздачи — вторая ступень за КАЖДЫМ первичным: тянем его, когда хоть
# один первичный не дал ни сети, ни кеша (missing) либо его кеш старше
# MAX_AGE_DAYS (old — источник, похоже, пропал). Прежде он брался лишь при
# двух пустых — и свежая нода с недоступным gist'ом получала «SUCCESS … 145 v4»
# (один СКИПА) вместо ~2000 сетей снапшота, а нода со старым кешем ежедневно
# падала в «мерж сузился» и жила на замороженном списке. Пока у обоих
# первичных есть свежий кеш — раздачу не дёргаем.
case "${ST_MAIN}/${ST_SKIPA}" in
    *missing*|*old*)
        ST_FB="$(fetch_source snapshot "$URL_FALLBACK")"
        used="${used} snapshot:${ST_FB}"
        [[ -s "${SRC_DIR}/snapshot.list" ]] && cat "${SRC_DIR}/snapshot.list" >> "$RAW"
        # и снапшот не дал — остаётся итоговый кеш прошлой успешной сборки
        if [[ ! -s "$RAW" && -s "$CACHE" ]]; then
            cp -f "$CACHE" "$RAW"; used="${used} merged-cache"
        fi ;;
esac

if [[ ! -s "$RAW" ]]; then
    log "[ERROR] все источники недоступны — наборы не трогаю"
    exit 1
fi

validate "$RAW" "$V4" "$V6"
# дедуп мержа: точные повторы источников убираем (вложенные подсети ipset ест).
# LC_ALL=C обязателен: порядок строк от локали зависит, а с ним и хэш мержа —
# иначе интерактивный прогон (ru_RU/en_US) и systemd (C) меняли бы его по очереди
LC_ALL=C sort -u -o "$V4" "$V4"; LC_ALL=C sort -u -o "$V6" "$V6"
n4="$(wc -l < "$V4")"; n6="$(wc -l < "$V6")"
if (( n4 < MIN_V4 )); then
    log "[ERROR] в мерже ${n4} v4-подсетей (< ${MIN_V4}) — похоже на повреждённый список, наборы не трогаю"
    exit 1
fi
# мерж не должен схлопываться: если прошлая успешная сборка была кратно больше
# (первичный источник испортился, а его кеша ещё нет — нода, обновлённая со
# старой версии), «мерж из одного второго источника» — потеря списка, а не успех.
# Мерж СО СНАПШОТОМ — не исключение: применить список втрое меньше прежнего
# значит разблокировать сотни сетей из-за одного недоступного источника.
# Наборы остаются на прежней (полной) сборке до его возвращения; осознанно
# принять сужение — ANTISCANNER_ALLOW_SHRINK=1. Единственное исключение —
# живой набор ПУСТ (restore на старте не удался): «не трогать наборы» означало
# бы жить без блокировки до полного мержа, сузившийся валидный список лучше
# пустого.
if [[ -s "$CACHE" && "${ANTISCANNER_ALLOW_SHRINK:-0}" != 1 ]]; then
    prev="$(count_valid "$CACHE")"
    if (( prev > 0 && (n4 + n6) * MIN_SHARE < prev )); then
        live4="$(set_count "$SET4")"
        if [[ "$live4" == 0 ]]; then
            log "[WARNING] мерж сузился до $(( n4 + n6 )) подсетей против ${prev} в прошлой сборке (<25%), но живой набор пуст (restore на старте не удался) — применяю сузившийся список: валидный список лучше пустого"
        else
            log "[ERROR] мерж сузился до $(( n4 + n6 )) подсетей против ${prev} в прошлой сборке (<25%) — похоже, первичный источник испорчен или недоступен; наборы не трогаю, живём на прежней сборке (порог снимается ANTISCANNER_ALLOW_SHRINK=1)"
            exit 1
        fi
    fi
fi

# хэш итогового мержа: не изменился с прошлой сборки — наборы не трогаем
# (таймер гоняет апдейтер ежедневно, бессмысленные swap не нужны). Но пропуск —
# только если ЖИВЫЕ наборы действительно содержат ту сборку: после неудачного
# restore на старте / flush набор пуст, и без сверки он оставался бы пустым,
# пока не изменится сам список. merged.count — сколько реально легло в наборы
# (медленный путь может отбросить отдельные записи), поэтому сравниваем с ним.
H="$(cat "$V4" "$V6" | sha256sum | awk '{print $1}')"
if [[ "$H" == "$(cat "${SRC_DIR}/merged.sha256" 2>/dev/null)" ]]; then
    read -r c4 c6 < "${SRC_DIR}/merged.count" 2>/dev/null || { c4="$n4"; c6="$n6"; }
    live4="$(set_count "$SET4")"; live6="$(set_count "$SET6")"
    if [[ -n "$live4" && -n "$live6" && "$live4" == "$c4" && "$live6" == "$c6" ]]; then
        log "[OK] источники: ${used}; мерж не изменился (хэш совпал) — наборы не трогаю"
        exit 0
    fi
    log "[WARNING] мерж не изменился, но живые наборы расходятся с ним (v4: ${live4:-?} против ${c4:-?}, v6: ${live6:-?} против ${c6:-?}) — загружаю наборы заново"
fi

if ! load_set "$SET4" inet 4096 "$V4" || ! load_set "$SET6" inet6 1024 "$V6"; then
    log "[ERROR] не удалось загрузить наборы ipset — проверь ipset (лог/версию)"
    exit 1
fi

# успешная сборка → зафиксировать кеш мержа, его хэш и числа, реально
# попавшие в наборы (переживут любой даун; с ними сверяется хэш-пропуск)
cat "$V4" "$V6" > "$CACHE"
printf '%s\n' "$H" > "${SRC_DIR}/merged.sha256"
printf '%s %s\n' "$(set_count "$SET4")" "$(set_count "$SET6")" > "${SRC_DIR}/merged.count"
log "[SUCCESS] источники: ${used}; ipset: ${n4} v4 + ${n6} v6 (правила before.rules не менялись)"
exit 0
EOF
    # подставляем реальные URL/пути (в heredoc они были плейсхолдерами) — тоже
    # во временном файле; живой апдейтер меняется одним mv
    if ! sed -i "s#__URL_MAIN__#${ANTISCANNER_URL}#; \
            s#__URL_SKIPA__#${ANTISCANNER_URL_SKIPA}#; \
            s#__URL_FALLBACK__#${ANTISCANNER_FALLBACK}#; \
            s#__CACHE__#${ANTISCANNER_LIST}#; \
            s#__SRC_DIR__#${ANTISCANNER_SRC_DIR}#; \
            s#__SET4__#${ANTISCANNER_SET4}#; \
            s#__SET6__#${ANTISCANNER_SET6}#" "$tmp"; then
        rm -f "$tmp"; return 1
    fi
    chmod 0755 "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$ANTISCANNER_UPDATER" || { rm -f "$tmp"; return 1; }
}

# Снять старую cron-запись апдейтера (освежение жило в cron до таймера).
# Прочие записи root (в т.ч. автосинк aperture-fw-sync) не трогаем; записи нет
# или crontab недоступен — ничего не создаём. Без grep -q: под pipefail ранний
# выход grep ронял бы crontab -l сигналом PIPE и «записи нет» вышло бы ложно.
_fw_antiscanner_cron_remove(){
    command -v crontab >/dev/null 2>&1 || return 0
    local cur
    cur="$(crontab -l 2>/dev/null)" || true
    [[ "$cur" == *"$ANTISCANNER_UPDATER"* ]] || return 0
    ( printf '%s\n' "$cur" | grep -v -F -- "$ANTISCANNER_UPDATER" ) | crontab - >/dev/null 2>&1 || true
}

# Systemd-часть AntiScanner: restore наборов ДО ufw на старте, обновление после
# сети, ежедневный таймер с джиттером; миграция со старых версий. Вынесено из
# antiscanner_setup, чтобы гонять на моках systemctl/crontab (стенд 04):
# юниты пишутся в FW_SYSTEMD_DIR.
_fw_antiscanner_units_install(){
    local udir="$FW_SYSTEMD_DIR"
    mkdir -p "$udir"
    cat > "${udir}/${ANTISCANNER_UNIT_IPSET}" <<EOF
[Unit]
Description=Aperture: AntiScanner ipsets restore before firewall
# наборы обязаны существовать до ufw: before.rules ссылается на них через
# --match-set, а iptables-restore падает целиком на отсутствующем наборе
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target ufw.service netfilter-persistent.service
Conflicts=shutdown.target
Before=shutdown.target

[Service]
Type=oneshot
ExecStart=${ANTISCANNER_UPDATER} restore
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    cat > "${udir}/${ANTISCANNER_UNIT}" <<EOF
[Unit]
Description=Aperture: AntiScanner blocklist refresh
After=network-online.target ${ANTISCANNER_UNIT_IPSET}
Wants=network-online.target
Requires=${ANTISCANNER_UNIT_IPSET}

[Service]
Type=oneshot
# БЕЗ RemainAfterExit: юнит стартует и на boot (WantedBy), и по таймеру;
# «залипнув» активным после первого запуска, он игнорировал бы триггеры таймера
ExecStart=${ANTISCANNER_UPDATER}
# до трёх источников по 30 с (curl --max-time) + загрузка наборов: дефолт
# oneshot-юнита (90 с) убивал бы апдейтер ровно на третьем «висящем» источнике
TimeoutStartSec=300
# cron-редирект в лог ушёл вместе с cron — вывод сервиса пишем в тот же файл
# (append: — systemd >=240; статус хвостит именно его)
StandardOutput=append:${ANTISCANNER_LOG}
StandardError=append:${ANTISCANNER_LOG}

[Install]
WantedBy=multi-user.target
EOF
    cat > "${udir}/${ANTISCANNER_TIMER}" <<EOF
[Unit]
Description=Aperture: AntiScanner daily refresh (03:20 + jitter)

[Timer]
OnCalendar=*-*-* 03:20:00
# джиттер: ноды не ломятся к источникам синхронной волной ровно в 03:20
RandomizedDelaySec=30m
# нода была выключена в момент срабатывания — пропущенный запуск догоняется
Persistent=true
Unit=${ANTISCANNER_UNIT}

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable "$ANTISCANNER_UNIT_IPSET" "$ANTISCANNER_UNIT" >/dev/null 2>&1 || true
    systemctl enable --now "$ANTISCANNER_TIMER" >/dev/null 2>&1 || true
    # Миграция с версии, где update-юнит был с RemainAfterExit=yes: после
    # загрузки ноды он висит active (exited). daemon-reload состояние не
    # сбрасывает, а START на активном юните для таймера — no-op: таймер молча
    # не срабатывал бы до ребута. Гасим залипший экземпляр — следующий тик
    # запустит юнит уже по новому определению (на свежей установке юнит
    # inactive, stop ничего не меняет).
    systemctl stop "$ANTISCANNER_UNIT" >/dev/null 2>&1 || true
    # Старую cron-запись снимаем ТОЛЬКО когда таймер реально включён И работает
    # (is-enabled проходит и без запущенного менеджера — symlink ставится
    # офлайн) — иначе нода осталась бы без всякого расписания (cron с таймером
    # = двойные прогоны).
    if systemctl is-enabled --quiet "$ANTISCANNER_TIMER" 2>/dev/null \
            && systemctl is-active --quiet "$ANTISCANNER_TIMER" 2>/dev/null; then
        _fw_antiscanner_cron_remove
    else
        warn "Таймер ${ANTISCANNER_TIMER} не включился — старую cron-запись обновления не трогаю (см. systemctl status ${ANTISCANNER_TIMER})."
    fi
}

# Установка/обновление AntiScanner (идемпотентно).
antiscanner_setup(){
    step "AntiScanner — блок сканеров (ГРЧЦ/СКИПА/Shodan/Censys/VK/Netlas)"
    deps_check base ufw ipset logrotate

    # iptables-persistent перезаписывает правила ufw при загрузке — конфликт
    if dpkg -l 2>/dev/null | grep -q "^ii  iptables-persistent"; then
        warn "Удаляю конфликтующий iptables-persistent…"
        apt-get purge -y -qq iptables-persistent >/dev/null 2>&1 || true
    fi

    # 1. Апдейтер + наборы. ПОРЯДОК КРИТИЧЕН: наборы наполняются ДО вставки
    #    -m set в before.rules — iptables-restore падает целиком на
    #    отсутствующем наборе, ufw перестал бы стартовать.
    mkdir -p "$(dirname "$ANTISCANNER_LIST")" "$ANTISCANNER_SRC_DIR"
    _fw_antiscanner_updater_write \
        || die "Не удалось записать апдейтер ${ANTISCANNER_UPDATER} — модуль не установлен."
    info "Тяну блок-листы (sngvy + СКИПА), мержу и наполняю наборы ipset…"
    # cwd живой сессии m.sh мог быть удалён (temp-каталог запуска) — тот же
    # getcwd-баг, что и внутри апдейтера; дёргаем из корня в subshell.
    ( cd / && bash "$ANTISCANNER_UPDATER" ) \
        || warn "Прогон апдейтера не удался — таймер повторит (наборы созданы пустыми)."

    # 2. Миграция с до-ipset версии: тысячные deny-правила из user.rules
    _fw_as_legacy_cleanup

    # 3. before.rules: ipset-блок первым правилом + TCP-flags. Кривой reload
    #    кладёт ufw целиком — правим с бэкапом и проверкой, при провале
    #    возвращаем ВСЕ тронутые файлы (включая user.rules из шага 2:
    #    иначе die-путь оставляет ноду без старой защиты и без новой).
    info "Защита от аномальных TCP-флагов + подключение наборов к UFW…"
    local bdir
    bdir="$(mktemp -d)"
    cp "${FW_UFW_DIR}/before.rules" "${FW_UFW_DIR}/before6.rules" \
       "${FW_UFW_DIR}/user.rules" "${FW_UFW_DIR}/user6.rules" "$bdir"/ 2>/dev/null || true
    _fw_ipset_install
    _fw_tcpflags_install
    systemctl enable ufw >/dev/null 2>&1 || true
    if ufw status 2>/dev/null | grep -q "Status: active"; then
        if ! ufw reload >/dev/null 2>&1; then
            cp -f "$bdir"/before.rules "$bdir"/before6.rules \
                  "$bdir"/user.rules "$bdir"/user6.rules "${FW_UFW_DIR}/" 2>/dev/null || true
            ufw reload >/dev/null 2>&1 || true
            rm -rf "$bdir"
            die "ufw reload упал с блоками AntiScanner — правила восстановлены, модуль не установлен."
        fi
    fi
    rm -rf "$bdir"

    # 4. Systemd: restore наборов ДО ufw (boot), обновление после сети,
    #    ежедневный таймер с джиттером + миграция со старых версий
    _fw_antiscanner_units_install

    # 5. Ротация лога обновлений (7 дней)
    cat > /etc/logrotate.d/aperture-antiscanner <<EOF
${ANTISCANNER_LOG} {
    daily
    rotate 7
    missingok
    notifempty
    compress
    delaycompress
}
EOF

    # 6. Контроль: набор v4 непустой — иначе апдейтер не смог применить список
    local n4
    n4="$(ipset list -t "$ANTISCANNER_SET4" 2>/dev/null | awk -F': ' '/Number of entries/{print $2}')"
    if (( ${n4:-0} > 0 )); then
        ok "AntiScanner активен: ipset — ${n4} v4 + v6 записей."
    else
        warn "Набор ${ANTISCANNER_SET4} пуст — апдейтер не смог (см. ${ANTISCANNER_LOG}); таймер повторит."
    fi
    ok "Освежение: таймер 03:20 (джиттер ±30м, Persistent) + oneshot'ы на старте (restore до ufw, обновление после сети)."
}

# Статус модуля (для меню/статуса ноды).
antiscanner_status(){
    step "AntiScanner — статус"
    command -v ufw >/dev/null 2>&1 || { warn "ufw не установлен."; return 1; }
    local n4="—" n6="—" ipset_bl="нет" flags="нет" legacy=0 cron="нет" timer="выкл" unit="выкл" unit_ipset="выкл" log="—" src
    if command -v ipset >/dev/null 2>&1; then
        n4="$(ipset list -t "$ANTISCANNER_SET4" 2>/dev/null | awk -F': ' '/Number of entries/{print $2}')"
        n6="$(ipset list -t "$ANTISCANNER_SET6" 2>/dev/null | awk -F': ' '/Number of entries/{print $2}')"
    fi
    grep -qs "AntiScanner-IPSet" "${FW_UFW_DIR}/before.rules" && ipset_bl="да"
    grep -qs "AntiScanner-TCP-Flags" "${FW_UFW_DIR}/before.rules" && flags="да"
    legacy="$(ufw status 2>/dev/null | grep -c "$ANTISCANNER_TAG")" || true
    # кеши источников: mtime .list = когда источник последний раз отвечал
    for src in sngvy skipa; do
        if [[ -s "${ANTISCANNER_SRC_DIR}/${src}.list" ]]; then
            info "Источник ${src}: кеш от $(stat -c '%y' "${ANTISCANNER_SRC_DIR}/${src}.list" 2>/dev/null | cut -d. -f1)"
        else
            info "Источник ${src}: кеша нет (обновится таймером)"
        fi
    done
    # без grep -q: под pipefail ранний выход grep ронял бы crontab -l (PIPE) и
    # строка «cron остался» не печаталась бы
    crontab -l 2>/dev/null | grep -F -- "$ANTISCANNER_UPDATER" >/dev/null && cron="остался (перезапусти установку — теперь таймер)"
    systemctl is-enabled "$ANTISCANNER_UNIT" >/dev/null 2>&1 && unit="вкл"
    systemctl is-enabled "$ANTISCANNER_UNIT_IPSET" >/dev/null 2>&1 && unit_ipset="вкл"
    systemctl is-enabled "$ANTISCANNER_TIMER" >/dev/null 2>&1 && timer="вкл"
    [[ -f "$ANTISCANNER_LOG" ]] && log="$(tail -n 1 "$ANTISCANNER_LOG")"

    info "Наборы ipset: ${n4} v4 + ${n6} v6 записей"
    info "Блок ipset в before.rules: ${ipset_bl} · TCP-flags: ${flags}"
    (( ${legacy:-0} > 0 )) && warn "Легаси-правил ufw: ${legacy} — переустанови (пункт 1), список переехал в ipset."
    info "Таймер 03:20: ${timer} · boot-oneshot: ${unit} · restore до ufw: ${unit_ipset} · cron: ${cron}"
    info "Последнее обновление: ${log}"
    return 0
}

# Полное удаление модуля (правила, TCP-flags, наборы, таймер, systemd, файлы).
antiscanner_remove(){
    ask_yn "Удалить AntiScanner ПОЛНОСТЬЮ (наборы ipset, блоки before.rules, таймер, systemd)?" N \
        || { info "Отменено."; return 0; }
    step "AntiScanner — удаление"
    # ПОРЯДОК: сначала вырезать -m set из before.rules и перезагрузить ufw,
    # только потом destroy наборов — reload на отсутствующем наборе падает.
    _fw_as_legacy_cleanup
    _fw_ipset_remove
    _fw_tcpflags_remove
    ufw reload >/dev/null 2>&1 || true
    local s
    for s in "${ANTISCANNER_SET4}_tmp" "$ANTISCANNER_SET4" "${ANTISCANNER_SET6}_tmp" "$ANTISCANNER_SET6"; do
        ipset destroy "$s" >/dev/null 2>&1 || true
    done
    _fw_antiscanner_cron_remove
    systemctl disable --now "$ANTISCANNER_TIMER" "$ANTISCANNER_UNIT" "$ANTISCANNER_UNIT_IPSET" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/${ANTISCANNER_TIMER}" \
          "/etc/systemd/system/${ANTISCANNER_UNIT}" \
          "/etc/systemd/system/${ANTISCANNER_UNIT_IPSET}" \
          "$ANTISCANNER_UPDATER" \
          "/etc/logrotate.d/aperture-antiscanner" \
          "$ANTISCANNER_LIST"
    rm -rf "$ANTISCANNER_SRC_DIR"
    systemctl daemon-reload >/dev/null 2>&1 || true
    ok "AntiScanner удалён."
}
