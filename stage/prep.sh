#!/usr/bin/env bash
# stage/prep.sh — подготовка и оптимизация системы под VPN-ноду.
# Полный цикл: ранжир apt-зеркал → фулл-обновление системы → весь софт для
# дальнейших стейджей (ufw/jq/ffmpeg/certbot/docker) → BBR + sysctl + ulimit.
# Идемпотентно. Зависит от common.sh.

prep_run(){
    step "Оптимизация ноды под VPN"
    deps_check base

    # ── 1. apt-зеркала: ранжир по пингу + замена ──
    _prep_mirror

    # ── 2. Фулл-обновление системы ──
    _prep_upgrade

    # ── 3. Весь софт, нужный дальнейшим стейджам ──
    _prep_software

    # ── 3b. fail2ban (минимальный конфиг: sshd) ──
    _prep_fail2ban

    # ── 4. BBR + сетевой стек ──
    info "Настройка BBR и сетевого sysctl…"
    cat > /etc/sysctl.d/99-aperture.conf <<'EOF'
# BBR + fq — лучший throughput для туннелей
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
# буферы под высокую пропускную способность
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_fastopen = 3
# больше соединений
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.ip_local_port_range = 1024 65535
# форвардинг (нужен ноде)
net.ipv4.ip_forward = 1
EOF
    sysctl --system >/dev/null 2>&1 || warn "sysctl применился с замечаниями."
    # проверка BBR
    if sysctl net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr; then
        ok "BBR активен."
    else
        warn "BBR не активировался (возможно, нужна перезагрузка/модуль tcp_bbr)."
    fi

    # ── 5. ulimit (файловые дескрипторы) ──
    info "Поднятие лимитов файловых дескрипторов…"
    cat > /etc/security/limits.d/99-aperture.conf <<'EOF'
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOF
    ok "ulimit nofile = 1048576 (вступит при следующем входе)."

    ok "Оптимизация завершена."
}

# ════════════════ ЗЕРКАЛА ════════════════════════════════════════════
# Кандидаты по дистрибутивам (RU-ориентированные + офиц.). Ранжируем по
# времени TCP-коннекта (2 попытки, лучшая), победителя прописываем в sources.

_prep_mirror_candidates(){
    case "$OS_FAMILY" in
        ubuntu) echo "archive.ubuntu.com mirror.yandex.ru ru.archive.ubuntu.com mirror.timeweb.ru" ;;
        debian) echo "deb.debian.org mirror.yandex.ru ftp.ru.debian.org mirror.timeweb.ru" ;;
        *)      echo "" ;;
    esac
}

# _prep_mirror_probe <host> → лучшее время коннекта в секундах (или пусто).
_prep_mirror_probe(){
    local host="$1" best="" t _
    for _ in 1 2; do
        t="$(curl -o /dev/null -sS -m 4 \
             -w '%{time_connect}' "http://${host}/" 2>/dev/null)" || continue
        [[ -z "$best" || "$(awk -v a="$t" -v b="$best" 'BEGIN{print (a<b)?1:0}')" == "1" ]] && best="$t"
    done
    echo "$best"
}

# Обязательные URL-суиты для зеркала этого дистрибутива (гейт покрытия).
# Пусто = семейство/коднейм неизвестны → гейт не блокирует.
_prep_mirror_urls(){ # <host> → по одному URL в stdout
    local host="$1" codename="${MIRROR_CODENAME:-${VERSION_CODENAME:-}}"
    [[ -z "$codename" ]] && return 0
    case "$OS_FAMILY" in
        ubuntu)
            echo "http://${host}/ubuntu/dists/${codename}/Release"
            echo "http://${host}/ubuntu/dists/${codename}-security/Release" ;;
        debian)
            echo "http://${host}/debian/dists/${codename}/Release"
            echo "http://${host}/debian-security/dists/${codename}-security/Release" ;;
    esac
    return 0
}

# Гейт покрытия: зеркало обязано отдавать ВСЕ обязательные суиты, иначе apt
# update сломается (реальный случай: mirror.timeweb.ru не зеркалирует
# debian-security → 404 на bookworm-security/trixie-security).
# curl -f: HTTP 404/5xx = провал, а не rc=0.
_prep_mirror_suites_ok(){ # <host>
    local u urls
    urls="$(_prep_mirror_urls "$1")"
    [[ -z "$urls" ]] && return 0
    while IFS= read -r u; do
        curl -f -o /dev/null -sS -m 6 "$u" 2>/dev/null || return 1
    done <<< "$urls"
    return 0
}

# _prep_mirror_pick → быстрейший ДОПУСТИМЫЙ хост (или пусто).
# Сначала ранжируем всех по TCP-коннекту, затем берём первого прошедшего
# гейт покрытия: быстрое, но неполное зеркало хуже полного.
# ВАЖНО: функция вызывается через $( ) — в stdout ТОЛЬКО победитель,
# все логи — в stderr.
_prep_mirror_pick(){
    local c t ranked
    ranked="$(
        for c in $(_prep_mirror_candidates); do
            t="$(_prep_mirror_probe "$c")"
            [[ -z "$t" ]] && { info "  ${c}: недоступен — мимо" >&2; continue; }
            info "  ${c}: ${t}s" >&2
            printf '%s %s\n' "$t" "$c"
        done | LC_ALL=C sort -g
    )"
    [[ -z "$ranked" ]] && return 0
    while read -r t c; do
        if _prep_mirror_suites_ok "$c"; then
            echo "$c"; return 0
        else
            warn "  ${c}: неполные суиты (${OS_FAMILY}) — пропущен" >&2
        fi
    done <<< "$ranked"
    return 0
}

# Хосты, которые нам разрешено подменять (только офиц. архивы — кастомные
# репы и PPA не трогаем).
_prep_known_hosts(){
    case "$OS_FAMILY" in
        ubuntu) echo "archive.ubuntu.com security.ubuntu.com ru.archive.ubuntu.com" ;;
        debian) echo "deb.debian.org security.debian.org ftp.ru.debian.org" ;;
        *)      echo "" ;;
    esac
}

# _prep_mirror_rewrite <file> <new_host> — подмена хостов в одном файле sources.
# Понимает классический формат (deb http://host/…) и deb822 (URIs: http://host/…).
# Возвращает 0, если подмена что-то изменила; 1 — если файла нет/менять нечего.
_prep_mirror_rewrite(){
    local file="$1" new_host="$2"
    [[ -f "$file" ]] || return 1
    local changed=0 h esc
    for h in $(_prep_known_hosts); do
        [[ "$h" == "$new_host" ]] && continue
        esc="${h//./\\.}"   # точки — литералы
        # классика: deb [opts] http://host/… ; deb822: URIs: http://host/…
        if grep -qE "(^|[[:space:]])(deb |deb-src |URIs: )https?://${esc}(/| |$)" "$file"; then
            sed -i -E "s#(https?://)${esc}(/| |$)#\1${new_host}\2#g" "$file" && changed=1
        fi
    done
    return $(( 1 - changed ))
}

_prep_mirror(){
    info "Ранжирование apt-зеркал…"
    # бэкап каждого файла — один раз (cp -n не перезаписывает)
    local f
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; do
        [[ -f "$f" ]] && cp -n "$f" "${f}.aperture.bak" 2>/dev/null || true
    done

    local best
    best="$(_prep_mirror_pick)"
    if [[ -z "$best" ]]; then
        warn "Ни одно зеркало не прошло отбор (даун или неполные суиты) — оставляю текущие sources."
        apt_refresh
        return 0
    fi
    if [[ "$best" == "$(_prep_current_host)" ]]; then
        ok "Уже используется самое быстрое зеркало: ${best}."
        apt_refresh
        return 0
    fi

    info "Перевожу sources на ${best}…"
    local any=0
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; do
        [[ -f "$f" ]] || continue
        # *.list в sources.list.d — часто сторонние репо: подменяем только
        # строки со знакомыми офиц. хостами (см. _prep_known_hosts)
        if _prep_mirror_rewrite "$f" "$best"; then any=1; fi
    done
    (( any )) && ok "Зеркала переведены на ${best} (бэкапы *.aperture.bak)." \
                 || ok "Офиц. зеркал в sources не найдено — подменять нечего."
    apt_refresh
}

# Какой офиц. хост сейчас стоит в sources (первый найденный).
_prep_current_host(){
    local f h
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; do
        [[ -f "$f" ]] || continue
        for h in $(_prep_known_hosts); do
            esc="${h//./\\.}"
            if grep -qE "(^|[[:space:]])(deb |deb-src |URIs: )https?://${esc}(/| |$)" "$f"; then
                echo "$h"; return 0
            fi
        done
    done
    return 0
}

# ════════════════ ФУЛЛ-ОБНОВЛЕНИЕ СИСТЕМЫ ════════════════════════════
_prep_upgrade(){
    info "Полное обновление системы (full-upgrade)…"
    export DEBIAN_FRONTEND=noninteractive
    # needrestart в auto-режиме, иначе интерактивный диалог на Ubuntu 22+
    export NEEDRESTART_MODE=a
    # Диагностика (только список, без вмешательства): сколько пакетов доступно
    # к обновлению — по жалобе сразу видно, что вообще должно было обновиться.
    local n_upg
    n_upg="$(apt-get -s full-upgrade 2>/dev/null | grep -c '^Inst ' || true)"
    info "Доступно к обновлению пакетов: ${n_upg}"
    # APT_TOPTS (из common.sh): ждать dpkg-lock + ретраи скачиваний; вывод —
    # в лог, при провале показываем хвост (раньше >/dev/null прятал причину).
    local log="/var/log/aperture-full-upgrade.log"
    if apt-get -y -qq "${APT_TOPTS[@]}" -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
         full-upgrade >"$log" 2>&1; then
        apt-get -y -qq "${APT_TOPTS[@]}" autoremove >>"$log" 2>&1 || true
        ok "Система обновлена (full-upgrade + autoremove)."
    else
        warn "full-upgrade завершился с ошибкой — хвост причины:"
        tail -n 10 "$log" >&2 || true
        warn "Продолжаю. Полный лог: ${log} (смотри apt вручную)."
    fi
}

# ════════════════ СОФТ ДЛЯ ДАЛЬНЕЙШИХ СТЕЙДЖЕЙ ═══════════════════════
# Ставим ВСЁ, что понадобится install.sh / mask.sh / certs.sh / waf.sh,
# чтобы рабочие стейджи не занимались установкой.
# ПОРЯДОК ВАЖЕН: критичное (base/jq/ufw/logrotate) — первым и с die на провале.
# Раньше ufw шёл ПОСЛЕ ffmpeg/certbot: их ensure_pkg die ронял prep на
# полпути (dpkg-lock от unattended-upgrades, кривое зеркало, нет места) —
# нода оставалась БЕЗ фаервола. Тяжёлое/опциональное теперь в subshell:
# не устанавливается — warn и дальше (свой стейдж поставит/ругнётся внятно).
_prep_software(){
    info "Установка софта для дальнейших стейджей…"
    deps_check base jq ufw logrotate
    # Тяжёлые профили — в subshell с перенаправлением ТОЛЬКО stderr в лог:
    # прогресс установки (stdout) виден юзеру — иначе на медленной сети после
    # «Установка софта…» наступает минута тишины и установка прерывают
    # Ctrl-C. При провале показываем хвост лога с реальной причиной.
    local slog="${TMPDIR:-/tmp}/aperture-prep-software.$$.log"
    ( deps_check certs ) 2>"$slog" \
        || { err "certs-профиль не докатился, причина (хвост):"; tail -n 10 "$slog" >&2 || true
             warn "серты поставит certs.sh при установке."; }
    ( deps_check media ) 2>"$slog" \
        || { err "media-профиль не докатился, причина (хвост):"; tail -n 10 "$slog" >&2 || true
             warn "ffmpeg поставит mask.sh, иначе ругнётся при установке сайта."; }
    ( deps_check docker ) 2>"$slog" \
        || { err "docker-профиль не докатился, причина (хвост):"; tail -n 10 "$slog" >&2 || true
             warn "docker поставит install.sh через get.docker.com."; }
    rm -f "$slog"
    ok "Софт готов: base + jq + ufw + logrotate (критичное); certs/media/docker — по возможности."
}

# ════════════════ FAIL2BAN (минимальный конфиг) ══════════════════════
# Только sshd-jail: бан переборщиков пароля SSH через UFW (единый фронт
# с правилами AntiScanner и ноды). blocktype=deny — молчаливый drop, как и
# весь остальной стек (бан-лист WAF, AntiScanner). Панель (PANEL_IP, если
# уже известен из deploy.env) — в ignoreip навсегда.
_prep_fail2ban(){
    info "fail2ban — минимальный конфиг (sshd)…"
    deps_check fail2ban

    # ignoreip: localhost + панель, если конфиг ноды уже существует
    local panel_ip=""
    if env_load 2>/dev/null; then panel_ip="$(env_get PANEL_IP 2>/dev/null)"; fi
    local ignore="127.0.0.1/8 ::1"
    is_ipv4 "$panel_ip" && ignore="${ignore} ${panel_ip}"

    cat > /etc/fail2ban/jail.d/aperture.local <<EOF
# APERTURE NODE — минимальный fail2ban (ставится stage/prep.sh).
# Только SSH: перебор паролей = бан через UFW (как и AntiScanner).
[DEFAULT]
banaction = ufw[blocktype=deny]
ignoreip = ${ignore}

[sshd]
enabled = true
port = ssh
maxretry = 5
findtime = 10m
bantime = 1h
backend = systemd
EOF

    systemctl enable fail2ban >/dev/null 2>&1 || true
    systemctl restart fail2ban >/dev/null 2>&1 \
        && ok "fail2ban активен (sshd: 5 попыток / 10 мин → бан 1 ч)." \
        || warn "fail2ban не поднялся — проверь: systemctl status fail2ban."
}
