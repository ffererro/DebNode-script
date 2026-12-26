#!/usr/bin/env bash
# ╔════════════════════════════════════════════════════════════╗
# ║  APERTURE NODE — активатор                                   ║
# ║  Запуск:  bash <(curl -Ls https://raw.githubusercontent.com/ffererro/DebNode-script/main/m.sh)║
# ╚════════════════════════════════════════════════════════════╝
# Качает модули (lib/ + stage/) с раздачи в приватный рабочий каталог
# (mktemp -d в /tmp, 0700, снимается на выходе), исполняет как файлы
# (чистый stdin для интерактива стейджей), рисует меню, диспетчит.
#
# Меню двухуровневое:
#   • главное  — 6 смысловых разделов (состояние / обслуживание / CDN / WAF /
#                инструменты / диагностика) + «0) Выход»;
#   • раздел   — подменю с явным «0) Назад».
# Безопасный выход: в подменю `q`/`Q` и конец ввода (Ctrl-D) равнозначны
# «Назад»; на верхнем уровне `q`/`Q`/Ctrl-D — выход из инструмента, никаких
# действий при этом не выполняется.

set -uo pipefail

# ── Откуда качаем модули и пресеты ──
DIST_BASE="${DIST_BASE:-https://raw.githubusercontent.com/ffererro/DebNode-script/main}"
LIBS=(common envlib certs firewall decoys)
STAGES=(prep install mask gen update automation cascade node_install waf psiphon)

# ── Мини-загрузка (до подключения common.sh) ──
_boot_say(){ echo -e "\033[0;34m[*]\033[0m $*"; }
_boot_die(){ echo -e "\033[0;31m[ERR]\033[0m $*" >&2; exit 1; }

# Рабочий каталог модулей — только mktemp -d (0700, владелец запустившего
# root). Прежний фиксированный /tmp/aperture — предсказуемый путь в
# world-writable /tmp: локальный юзер мог подложить symlink (curl -o пишет по
# ней в чужой файл) либо подменить модуль между записью и source (KB-13).
WORK="$(mktemp -d /tmp/aperture.XXXXXX 2>/dev/null)" || _boot_die "Не удалось создать рабочий каталог в /tmp (mktemp -d)."
trap 'rm -rf -- "$WORK"' EXIT

[[ $EUID -eq 0 ]] || _boot_die "Запускать от root."
command -v curl >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq curl; }

mkdir -p "$WORK/lib" "$WORK/stage"

fetch(){  # fetch <relpath>
    local rel="$1" dst="$WORK/$1"
    # Модули с раздачи исполняются от root: только HTTPS (в т.ч. по
    # редиректам — понижение до http не следуется бы молча); пустой ответ
    # отсекается проверкой размера (bash -n пустой файл пропускает), обрыв/
    # битый ответ — bash -n ДО source.
    local proto=()
    [[ "$DIST_BASE" == https://* ]] && proto=(--proto '=https' --proto-redir '=https')
    curl -fsSL ${proto[@]+"${proto[@]}"} --max-time 20 "${DIST_BASE}/${rel}" -o "$dst" 2>/dev/null \
        || _boot_die "Не удалось скачать ${rel} с ${DIST_BASE}"
    [[ -s "$dst" ]] || _boot_die "Модуль ${rel} пришёл пустым — повтори запуск."
    bash -n "$dst" 2>/dev/null || _boot_die "Модуль ${rel} пришёл битым (не разбирается синтаксисом) — повтори запуск."
}

_boot_say "Загрузка модулей с ${DIST_BASE}…"
for l in "${LIBS[@]}";   do fetch "lib/${l}.sh";   done
for s in "${STAGES[@]}"; do fetch "stage/${s}.sh"; done

# ── Подключаем всё ──
# shellcheck disable=SC1090
source "$WORK/lib/common.sh"    # первым: логгеры/цвета нужны остальным либам
# остальные либы — из ТОГО ЖЕ списка LIBS, что и fetch (инцидент 17.11:
# decoys добавили в LIBS, но не сюда — selfsteal падал «command not found»)
for l in "${LIBS[@]:1}"; do source "$WORK/lib/${l}.sh"; done
for s in "${STAGES[@]}";        do source "$WORK/stage/${s}.sh"; done

# экспортируем DIST_BASE для update.sh
export DIST_BASE

need_root
detect_os

# ── Меню: главное (разделы) ──
menu(){
cat <<EOF

$(echo -e "${C_C}")╔═══════════════════════════════════════╗
║  APERTURE NODE                        ║
║  управление нодой и режимами          ║
╠═══════════════════════════════════════╣
║  1) Состояние ноды                    ║
║  2) Установка и обслуживание          ║
║  3) CDN                               ║
║  4) WAF и Anti-DDoS                   ║
║  5) Дополнительные инструменты        ║
║  6) Диагностика                       ║
╠═══════════════════════════════════════╣
║  0) Выход                             ║
╚═══════════════════════════════════════╝$(echo -e "${C_0}")
EOF
}

# ── Меню разделов (у каждого — явный «0) Назад») ──
menu_state(){
cat <<EOF

$(echo -e "${C_C}")╔═══════════════════════════════════════╗
║  Состояние ноды                       ║
╠═══════════════════════════════════════╣
║  1) Статус ноды (режим, порты, сеть)  ║
║  2) Конфиг ноды (deploy.env)          ║
╠═══════════════════════════════════════╣
║  0) Назад                             ║
╚═══════════════════════════════════════╝$(echo -e "${C_0}")
EOF
}

menu_maint(){
cat <<EOF

$(echo -e "${C_C}")╔═══════════════════════════════════════╗
║  Установка и обслуживание             ║
╠═══════════════════════════════════════╣
║  1) Установка ноды VPN                ║
╠═══════════════════════════════════════╣
║  ── Обслуживание ──                   ║
║  2) Обновить + перегенерить конфиг    ║
║  3) Оптимизация ноды под VPN          ║
║  4) Каскадная настройка RU-ноды       ║
╠═══════════════════════════════════════╣
║  ── Защита (любой режим) ──           ║
║  5) Защита ноды (бан, сканеры, UFW)   ║
╠═══════════════════════════════════════╣
║  0) Назад                             ║
╚═══════════════════════════════════════╝$(echo -e "${C_0}")
EOF
}

menu_cdn(){
cat <<EOF

$(echo -e "${C_C}")╔═══════════════════════════════════════╗
║  CDN                                  ║
╠═══════════════════════════════════════╣
║  1) Настройка CDN-ноды                ║
║  2) Автоматизации CDN                 ║
║  3) Пресеты для панели                ║
╠═══════════════════════════════════════╣
║  0) Назад                             ║
╚═══════════════════════════════════════╝$(echo -e "${C_0}")
EOF
}

menu_tools(){
cat <<EOF

$(echo -e "${C_C}")╔═══════════════════════════════════════╗
║  Дополнительные инструменты           ║
╠═══════════════════════════════════════╣
║  1) multitest — тест подключения      ║
║  2) reshala   — анализатор трафика    ║
║  3) WARP native (distillium)          ║
║  4) Psiphon Gemini Fix                ║
╠═══════════════════════════════════════╣
║  0) Назад                             ║
╚═══════════════════════════════════════╝$(echo -e "${C_0}")
EOF
}

menu_diag(){
cat <<EOF

$(echo -e "${C_C}")╔═══════════════════════════════════════╗
║  Диагностика                          ║
╠═══════════════════════════════════════╣
║  1) Smoke-тест ноды                   ║
║  2) Диагностика окружения             ║
║  3) TLS/SNI сканер (Reality)          ║
╠═══════════════════════════════════════╣
║  0) Назад                             ║
╚═══════════════════════════════════════╝$(echo -e "${C_0}")
EOF
}

# Быстрая установка стороннего опенсорс-тула (раздел «Дополнительные инструменты»).
# tool_install <заголовок> <репо-url> <инфо> <команда установки>
tool_install(){
    local title="$1" repo="$2" info="$3" cmd="$4"
    step "$title"
    echo -e "  ${C_GR}репозиторий:${C_0} ${repo}"
    echo -e "  ${C_GR}что это:${C_0}     ${info}\n"
    ask_yn "Установить?" Y || { info "Отменено."; return 0; }
    bash -c "$cmd"
}

# Раздел «CDN»: показать готовые JSON для вставки в панель + куки для CDN
show_panel_configs(){
    env_load || { warn "Конфиг не создан."; return 1; }
    local np="${APERTURE_ETC}/node_profile.json"
    [[ -f "$np" ]] || { warn "node_profile.json не сгенерён — выполни «Настройка CDN-ноды» или «Обновить»."; return 1; }

    # ── режим WAF: node_profile + два extra (ws/xh) + списки путей ──
    local mode; mode="$(env_get NODE_MODE 2>/dev/null)"; mode="${mode:-cdn}"
    if [[ "$mode" == "waf" ]]; then
        step "Node Profile (вставить в панель: Ноды → Конфигурация)"
        cat "$np"
        local xf
        for xf in ws xh; do
            step "xHTTP Extra для WAF ${xf} (вставить в Host)"
            cat "${APERTURE_ETC}/xhttp_extra_waf_${xf}.json"
        done
        echo -e "\n${C_Y}Пути для клиентов (любой из списка):${C_0}"
        echo -e "  ws: $(env_get WAF_WS_PATHS)"
        echo -e "  xh: $(env_get WAF_XH_PATHS)"
        echo -e "${C_GR}Куки НЕ нужны — роутинг по путям. Домен: $(env_get DOMAIN)${C_0}"
        return 0
    fi

    step "Node Profile (вставить в панель: Ноды → Конфигурация)"
    cat "$np"

    mapfile -t presets < <(env_active_presets)
    for p in "${presets[@]}"; do
        local xf="${APERTURE_ETC}/xhttp_extra_${p}.json"
        [[ -f "$xf" ]] || continue
        step "xHTTP Extra для [$p] (вставить в Host)"
        cat "$xf"
        local ck; ck="$(env_cookie_of "$p")"
        echo -e "\n${C_Y}Кука для клиента (CDN ${p}):${C_0} session_id=${ck}"
    done
}

# Раздел «Состояние ноды» → статус
show_status(){
    step "Статус APERTURE NODE"
    env_load 2>/dev/null || true
    local domain cdn
    domain="$(env_get DOMAIN 2>/dev/null)"
    cdn="$(env_get ACTIVE_PRESETS 2>/dev/null)"
    local node_mode; node_mode="$(env_get NODE_MODE 2>/dev/null)"; node_mode="${node_mode:-cdn}"

    # ── определить контейнеры ноды (не только по фикс-именам) ──
    local conts; conts="$(docker ps -a --format '{{.Names}}|{{.Status}}|{{.Image}}' 2>/dev/null)"
    local dockup=1; [[ -z "$conts" ]] && dockup=0

    # какие из ключевых живы
    _cstat(){ printf '%s\n' "$conts" | awk -F'|' -v n="$1" '$1==n{print $2; found=1} END{if(!found)print ""}'; }
    local hap cad rem
    hap="$(_cstat haproxy)"; cad="$(_cstat caddy)"; rem="$(_cstat remnanode)"

    # ── СВОДКА (для юзера) ──
    echo -e "${C_C}  СВОДКА${C_0}"
    if [[ "$node_mode" == "waf" ]]; then
        echo -e "  ● Режим:      ${C_G}WAF${C_0} ($(env_get WAF_PROVIDER 2>/dev/null))"
    else
        echo -e "  ● Режим:      ${C_G}CDN${C_0}"
    fi
    # нода = есть хоть один Up контейнер тракта
    if printf '%s' "$hap$cad$rem" | grep -q 'Up'; then
        echo -e "  ● Нода:       ${C_G}работает${C_0}"
    elif [[ "$dockup" -eq 0 ]]; then
        echo -e "  ● Нода:       ${C_Y}docker недоступен${C_0}"
    else
        echo -e "  ● Нода:       ${C_R}контейнеры не запущены${C_0}"
    fi
    [[ -n "$cdn" ]] && echo -e "  ● CDN:        ${cdn} — ${C_G}активен${C_0}" || echo -e "  ● CDN:        ${C_Y}не задан${C_0}"
    # ── Защита (режим-нейтрально: UFW + бан-лист + AntiScanner) ──
    local nb=0; [[ -f "${HAPROXY_DIR}/banned_ips.lst" ]] \
        && nb="$(grep -cve '^\s*$' "${HAPROXY_DIR}/banned_ips.lst" 2>/dev/null || echo 0)"
    echo -e "  ● Бан-лист:   ${nb} IP  («Установка и обслуживание» → «Защита ноды»)"
    firewall_status 2>/dev/null | sed 's/^/  /' || true
    # порт 443
    local p443; p443="$(ss -tlnp 2>/dev/null | grep ':443 ' | head -1)"
    if [[ -n "$p443" ]]; then echo -e "  ● Порт 443:   ${C_G}слушается${C_0}"; else echo -e "  ● Порт 443:   ${C_R}свободен${C_0}"; fi

    # ── КОНТЕЙНЕРЫ (отладка) ──
    echo -e "\n${C_C}  КОНТЕЙНЕРЫ${C_0}"
    if [[ "$dockup" -eq 0 ]]; then
        warn "  docker недоступен."
    else
        printf '%s\n' "$conts" | while IFS='|' read -r nm stt img; do
            [[ -z "$nm" ]] && continue
            # фильтр: только относящиеся к ноде (haproxy/caddy/remnanode/xray/nginx/marzban)
            printf '%s' "$nm" | grep -qiE 'haproxy|caddy|remnanode|remnawave|xray|nginx|marzban|node' || continue
            if printf '%s' "$stt" | grep -q 'Up'; then
                echo -e "  ${C_G}✓${C_0} $(printf '%-14s' "$nm") ${stt}"
            else
                echo -e "  ${C_R}✗${C_0} $(printf '%-14s' "$nm") ${C_R}${stt}${C_0}"
            fi
        done
    fi

    # ── ПОРТЫ тракта (отладка) ── кто реально держит 443/4443/8080
    echo -e "\n${C_C}  ПОРТЫ ТРАКТА${C_0}"
    local pr
    for pr in 443 4443 8080; do
        local ln; ln="$(ss -tlnp 2>/dev/null | grep ":${pr} " | head -1)"
        if [[ -n "$ln" ]]; then
            # вытащить процесс из users:(("name",pid=N,...))
            local who; who="$(printf '%s' "$ln" | grep -oE 'users:\(\("[^"]+",pid=[0-9]+' | sed -E 's/.*"([^"]+)",pid=([0-9]+)/\1 (pid \2)/')"
            [[ -z "$who" ]] && who="$(printf '%s' "$ln" | awk '{print $NF}')"
            echo -e "  :${pr}  ${C_G}занят${C_0}  ← ${who}"
        else
            # 4443/8080 могут быть на loopback внутри host — это ок
            if [[ "$pr" == "443" ]]; then
                echo -e "  :${pr}  ${C_R}свободен${C_0} (фронт не запущен?)"
            else
                echo -e "  :${pr}  ${C_GR}не слушается снаружи${C_0}"
            fi
        fi
    done

    # ── СЕТЬ (отладка) ──
    echo -e "\n${C_C}  СЕТЬ${C_0}"
    echo -e "  Домен:      ${domain:-—}"
    local panel_ip; panel_ip="$(env_get PANEL_IP 2>/dev/null)"
    [[ -n "$panel_ip" ]] && echo -e "  Panel IP:   ${panel_ip}"
    # серт: срок из файла, если есть
    local fc; fc="$(env_get CERT_FC 2>/dev/null)"
    if [[ -n "$fc" && -f "$fc" ]] && command -v openssl >/dev/null 2>&1; then
        local enddate days
        enddate="$(openssl x509 -in "$fc" -noout -enddate 2>/dev/null | cut -d= -f2)"
        if [[ -n "$enddate" ]]; then
            local end_ts now_ts; end_ts="$(date -d "$enddate" +%s 2>/dev/null)"; now_ts="$(date +%s)"
            if [[ -n "$end_ts" ]]; then
                days=$(( (end_ts - now_ts) / 86400 ))
                if (( days < 14 )); then
                    echo -e "  Сертификат: ${C_R}истекает через ${days} дн${C_0} (${enddate})"
                else
                    echo -e "  Сертификат: ${C_G}${days} дн${C_0} до ${enddate}"
                fi
            fi
        fi
    fi

    # ── XRAY / КОНФИГ (отладка) ──
    echo -e "\n${C_C}  XRAY / КОНФИГ${C_0}"
    if [[ "$dockup" -eq 1 && -n "$rem" ]]; then
        local xv; xv="$(docker exec remnanode xray version 2>/dev/null | head -1 || docker exec remnanode sh -lc '/usr/local/bin/xray version 2>/dev/null | head -1' 2>/dev/null)"
        [[ -n "$xv" ]] && echo -e "  Ядро:       ${xv}"
    fi
    echo -e "  Активные:   ${cdn:-—}"
    # inbound из node_profile, если есть
    # BUG-15: пути через константы common.sh (как генерация), не хардкод —
    # иначе при смене констант статус врал бы при работающей генерации
    local np="${APERTURE_ETC}/node_profile.json"
    if [[ -f "$np" ]] && command -v jq >/dev/null 2>&1; then
        jq -r '.inbounds[]? | "  Inbound:    \(.listen // "0.0.0.0"):\(.port) \(.streamSettings.network) \(.streamSettings.xhttpSettings.path // "")"' "$np" 2>/dev/null | head -3
    fi

    # ── ВЕРСИИ пресетов: локально vs раздача (отладка) ──
    echo -e "\n${C_C}  ВЕРСИИ ПРЕСЕТОВ${C_0}"
    local vlocal="${PRESET_DIR}/VERSION"
    if [[ -f "$vlocal" ]]; then
        # показать активные + пометить (сверка с раздачей — если update_run умеет, тут просто локальные)
        grep -vE '^#' "$vlocal" 2>/dev/null | while read -r nm ver; do
            [[ -z "$nm" ]] && continue
            # подсветить активный
            if [[ " $cdn " == *" $nm "* ]]; then
                echo -e "  ${C_G}●${C_0} ${nm} v${ver} ${C_GR}(активный)${C_0}"
            fi
        done
        echo -e "  ${C_GR}Полная сверка с раздачей — раздел «Установка и обслуживание» → «Обновить + перегенерить».${C_0}"
    else
        echo -e "  ${C_GR}Файл версий не найден (${vlocal}).${C_0}"
    fi

    echo -e "\n${C_C}  Firewall:${C_0}"; firewall_status 2>/dev/null || true
}

# ── Диспетчеры разделов: каждый цикл — подменю с явным «Назад» ──
# 0 / q / Q / конец ввода (Ctrl-D) = возврат в главное меню.
state_run(){
    local c
    while true; do
        menu_state
        ask "Выбор" c ""
        case "$c" in
            1) show_status ;;
            2) env_show ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
        echo; read -rp "$(echo -e "${C_GR}[Enter — в раздел]${C_0}")" _ || return 0
    done
}

maint_run(){
    local c
    while true; do
        menu_maint
        ask "Выбор" c ""
        case "$c" in
            1) node_install_run ;;
            2) update_run ;;
            3) detect_os; prep_run ;;
            4) cascade_run ;;
            5) protect_run ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
        echo; read -rp "$(echo -e "${C_GR}[Enter — в раздел]${C_0}")" _ || return 0
    done
}

cdn_run(){
    local c
    while true; do
        menu_cdn
        ask "Выбор" c ""
        case "$c" in
            1) install_run ;;
            2) automation_run ;;
            3) show_panel_configs ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
        echo; read -rp "$(echo -e "${C_GR}[Enter — в раздел]${C_0}")" _ || return 0
    done
}

tools_run(){
    local c
    while true; do
        menu_tools
        ask "Выбор" c ""
        case "$c" in
            1) tool_install "multitest — тест подключения" \
                 "github.com/saveksme/multitest" \
                 "Проверка сетевой связности/доступности (ping, маршруты, доступ к ресурсам)." \
                 'curl -sL https://raw.githubusercontent.com/saveksme/multitest/master/multitest.sh -o /usr/local/bin/multitest && chmod +x /usr/local/bin/multitest && echo "Установлено! Запуск: multitest"' ;;
            2) tool_install "reshala — анализатор трафика" \
                 "github.com/DonMatteoVPN/Reshala-Remnawave-Bedolaga" \
                 "Умный анализатор трафика для Remnawave." \
                 'wget -O install.sh https://raw.githubusercontent.com/DonMatteoVPN/Reshala-Remnawave-Bedolaga/main/install.sh && bash install.sh && reshala' ;;
            3) tool_install "WARP native (distillium)" \
                 "github.com/distillium/warp-native" \
                 "Cloudflare WARP в нативном режиме через WireGuard-интерфейс (без warp-cli). Debian/Ubuntu." \
                 'bash <(curl -fsSL https://raw.githubusercontent.com/distillium/warp-native/main/install.sh)' ;;
            4) psiphon_run ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
        echo; read -rp "$(echo -e "${C_GR}[Enter — в раздел]${C_0}")" _ || return 0
    done
}

menu_protect(){
cat <<EOF

$(echo -e "${C_C}")╔═══════════════════════════════════════╗
║  Защита ноды (режим CDN или WAF)      ║
╠═══════════════════════════════════════╣
║  1) Firewall UFW: статус/правила      ║
║  2) Firewall UFW: пере-применить      ║
║  3) Бан-лист IP (silent-drop)         ║
║  4) AntiScanner: сканеры и TCP-flags  ║
╠═══════════════════════════════════════╣
║  0) Назад                             ║
╚════════════════════════════════════════╝$(echo -e "${C_0}")
EOF
}

protect_run(){
    while true; do
        menu_protect
        ask "Выбор" c ""
        case "$c" in
            1) firewall_status ;;
            2) _protect_fw_apply ;;
            3) waf_ban_menu ;;
            4) antiscanner_menu ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
        echo; read -rp "$(echo -e "${C_GR}[Enter — в раздел]${C_0}")" _ || return 0
    done
}

# Пере-применить базовые правила UFW (22+443 наружу, порт ноды — только панели).
# Идемпотентно; панель и порт берутся из deploy.env. Полезно после ручного
# сброса правил или переезда панели на другой IP.
_protect_fw_apply(){
    env_load || die "Нет конфига — сначала установка ноды."
    local pip np
    pip="$(env_get PANEL_IP 2>/dev/null)"
    np="$(env_get NODE_PORT 2>/dev/null)"; np="${np:-2222}"
    is_ipv4 "$pip" || die "PANEL_IP не задан/битый в конфиге (${pip:-пусто}) — перегенерируй конфиг."
    firewall_setup "$pip" "$np"
}

# Раздел «Диагностика»: только проверки, без управления (управление защитой —
# в «Установка и обслуживание» → «Защита ноды»).
diag_run(){
    local c
    while true; do
        menu_diag
        ask "Выбор" c ""
        case "$c" in
            1) ni_smoke ;;
            2) ni_diag ;;
            3) ni_tls_scan ;;
            0|q|Q|"") return 0 ;;
            *) warn "Нет такого пункта." ;;
        esac
        echo; read -rp "$(echo -e "${C_GR}[Enter — в раздел]${C_0}")" _ || return 0
    done
}

# ── Цикл ──
while true; do
    menu
    ask "Выбор" choice ""
    case "$choice" in
        1) state_run ;;
        2) maint_run ;;
        3) cdn_run ;;
        4) waf_run ;;
        5) tools_run ;;
        6) diag_run ;;
        0|q|Q|"") info "Выход."; exit 0 ;;
        *) warn "Нет такого пункта." ;;
    esac
    echo; read -rp "$(echo -e "${C_GR}[Enter — в меню]${C_0}")" _ || exit 0
done
