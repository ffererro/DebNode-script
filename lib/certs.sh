#!/usr/bin/env bash
# lib/certs.sh — получение SSL-сертификата для ноды.
# ТРИ метода как у eGamesAPI:
#   1) Cloudflare API   — DNS-01, wildcard (*.base + base), нужен CF токен (или email+ключ)
#   2) ACME HTTP-01     — standalone на :80, один домен, без wildcard
#   3) Gcore DNS API    — DNS-01, wildcard, нужен плагин certbot-dns-gcore + Gcore токен
# Все ставят deploy-hook + автопродление (certbot renewal + reload HAProxy).
# Зависит от common.sh.
#
# Экспортирует: CERT_LIVE_DIR, CERT_FC_HOST, CERT_KEY_HOST (пути на хосте).

CERT_MOUNT_ROOT="/opt/certs"

# Скопировать выданный серт в стабильную папку для контейнеров (монтируется в HAProxy).
_certs_stage_for_container(){
    local domain="$1" live="$2"
    local dst="${CERT_MOUNT_ROOT}/${domain}"
    mkdir -p "$dst"
    cp -L "${live}/fullchain.pem" "${dst}/fullchain.pem"
    cp -L "${live}/privkey.pem"   "${dst}/privkey.pem"
    chmod 600 "${dst}/privkey.pem"
    CERT_FC_HOST="${dst}/fullchain.pem"
    CERT_KEY_HOST="${dst}/privkey.pem"
}

# Установить deploy-hook (копирование свежего серта в папку контейнера + reload HAProxy).
# Универсальный для всех методов. $1=domain, $2=live-каталог (live/<base> или live/<domain>).
_certs_install_hook(){
    local domain="$1" live="$2"
    local hook="${CERT_MOUNT_ROOT}/renew-hook-${domain}.sh"
    cat > "$hook" <<EOF
#!/usr/bin/env bash
cp -L "${live}/fullchain.pem" "${CERT_MOUNT_ROOT}/${domain}/fullchain.pem"
cp -L "${live}/privkey.pem"   "${CERT_MOUNT_ROOT}/${domain}/privkey.pem"
chmod 600 "${CERT_MOUNT_ROOT}/${domain}/privkey.pem"
docker kill -s HUP haproxy 2>/dev/null || true
EOF
    chmod +x "$hook"
    # имя renewal-conf = имя того, что в live/. для wildcard это base, для http-01 это domain
    local confname; confname="$(basename "$live")"
    local rconf="/etc/letsencrypt/renewal/${confname}.conf"
    [[ -f "$rconf" ]] && ! grep -q "renew_hook" "$rconf" \
        && echo "renew_hook = ${hook}" >> "$rconf"
}

# Запустить haproxy обратно после HTTP-01. Нода не должна остаться без :443,
# поэтому зовётся на ЛЮБОМ выходе из standalone-метода (успех/провал/отказ).
# $1=флаг «останавливали» (0/1): 0 — контейнер не трогали, поднимать не надо.
_certs_haproxy_restore(){
    (( "$1" )) || return 0
    docker start haproxy >/dev/null 2>&1 \
        || warn "haproxy не поднялся обратно — нода без :443, проверь контейнер."
}

# Renewal-hooks для standalone HTTP-01: certbot при каждом продлении (certbot.timer)
# исполняет их для ВСЕХ сертификатов, поэтому хуки работают и для уже существующих
# renewal-conf без их правки. Перезапись одинаковым содержимым = идемпотентность.
# :80 в ufw открыт ПОСТОЯННО (firewall_setup, РКН-чеклист) — хуки трогают ТОЛЬКО
# haproxy: любые ufw-манипуляции здесь сносили бы постоянное правило :80.
_certs_install_renewal_hooks(){
    local pre="/etc/letsencrypt/renewal-hooks/pre/aperture-free80.sh"
    local post="/etc/letsencrypt/renewal-hooks/post/aperture-restore80.sh"
    mkdir -p "$(dirname "$pre")" "$(dirname "$post")"
    cat > "$pre" <<'EOF'
#!/bin/bash
# APERTURE: перед продлением освобождаем :80 — haproxy держит его постоянно
# (РКН-чеклист: 301-редирект), а certbot --standalone должен сам слушать :80.
# Порт 80 в firewall открыт постоянно — здесь только остановка контейнера.
docker stop haproxy 2>/dev/null || true
EOF
    cat > "$post" <<'EOF'
#!/bin/bash
# APERTURE: после попытки продления возвращаем haproxy — post-hook выполняется
# и при НЕУДАЧНОМ renewal, так что haproxy не зависает остановленным
# (нода без него без :443). Порт 80 не закрываем: открыт постоянно.
docker start haproxy 2>/dev/null || true
EOF
    chmod +x "$pre" "$post"

    # Миграция старых нод: прошлые версии дописывали в renewal-conf pre_hook/
    # post_hook с ufw-правилами для :80 — эти хуки при каждом продлении сносили
    # бы ПОСТОЯННОЕ правило (firewall_setup), поэтому вычищаем их отовсюду.
    sed -i '/^pre_hook *=.*ufw.*80/d; /^post_hook *=.*ufw.*80/d' \
        /etc/letsencrypt/renewal/*.conf 2>/dev/null || true
}

# ── Метод 1: Cloudflare API (wildcard) ──────────────────────────────
certs_cloudflare(){
    local domain="$1" email="$2" cf_token="$3" cf_email="$4"
    local base; base="$(extract_base_domain "$domain")"
    local cfg="/root/.cloudflare-${base}.ini"

    info "Cloudflare API, wildcard для *.${base}…"
    umask 077
    if [[ -n "$cf_email" ]]; then
        # режим Global API Key (email + ключ)
        cat > "$cfg" <<EOF
dns_cloudflare_email = ${cf_email}
dns_cloudflare_api_key = ${cf_token}
EOF
    else
        # режим API Token (рекомендуемый)
        cat > "$cfg" <<EOF
dns_cloudflare_api_token = ${cf_token}
EOF
    fi
    chmod 600 "$cfg"

    certbot certonly --non-interactive --agree-tos --email "$email" \
        --dns-cloudflare --dns-cloudflare-credentials "$cfg" \
        --dns-cloudflare-propagation-seconds 30 \
        -d "$base" -d "*.${base}" \
        || { rm -f "$cfg"; die "Не удалось сгенерировать сертификаты. Проверьте введенные данные и настройки DNS."; }

    CERT_LIVE_DIR="/etc/letsencrypt/live/${base}"
    _certs_stage_for_container "$domain" "$CERT_LIVE_DIR"
    _certs_install_hook "$domain" "$CERT_LIVE_DIR"
    ok "Сертификаты найдены в /etc/letsencrypt/live/ (wildcard *.${base})."
}

# ── Метод 2: ACME HTTP-01 (один домен, без wildcard) ────────────────
certs_acme_standalone(){
    local domain="$1" email="$2"
    info "Используем ACME (Let's Encrypt) с HTTP-01 вызовом (без поддержки wildcard)…"
    # HAProxy занимает :80 постоянно (РКН-чеклист: 301-редирект), а standalone
    # certbot обязан сам слушать :80. Останавливаем контейнер на время выпуска;
    # любой выход из метода (успех/провал/отказ) возвращает его обратно.
    local haproxy_stopped=0
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx haproxy; then
        haproxy_stopped=1
        docker stop haproxy >/dev/null 2>&1
        warn ":80 освобождён для HTTP-01 (haproxy остановлен)"
    fi
    # :80 в ufw открыт постоянно (firewall_setup) — firewall тут не трогаем.
    # haproxy уже остановлен: если порт всё ещё занят — его держит ДРУГОЙ процесс
    if port_busy 80; then
        warn ":80 занят другим процессом (haproxy остановлен) — освободи порт 80."
        ask_yn "Продолжить попытку?" Y \
            || { _certs_haproxy_restore "$haproxy_stopped"; die "Установка прервана пользователем."; }
    fi

    certbot certonly --non-interactive --agree-tos --email "$email" \
        --standalone --preferred-challenges http \
        -d "$domain" \
        || { _certs_haproxy_restore "$haproxy_stopped"
                 die "Не удалось сгенерировать сертификаты. Проверьте введенные данные и настройки DNS."; }

    _certs_haproxy_restore "$haproxy_stopped"

    CERT_LIVE_DIR="/etc/letsencrypt/live/${domain}"
    _certs_stage_for_container "$domain" "$CERT_LIVE_DIR"
    _certs_install_hook "$domain" "$CERT_LIVE_DIR"
    # продления: pre/post renewal-hooks освобождают/возвращают :80 (только docker
    # stop/start) и заодно вычищают ufw-хуки старых версий из renewal-conf.
    _certs_install_renewal_hooks
    ok "Сертификаты найдены в /etc/letsencrypt/live/ (${domain})."
}

# ── Метод 3: Gcore DNS API (wildcard) ───────────────────────────────
certs_gcore(){
    local domain="$1" email="$2" gcore_token="$3"
    local base; base="$(extract_base_domain "$domain")"
    local cfg="/root/.gcore-${base}.ini"

    # плагин ставится отдельно (не идёт с certbot по умолчанию)
    if ! python3 -c 'import certbot_dns_gcore' >/dev/null 2>&1; then
        info "Установка плагина certbot-dns-gcore…"
        pip install certbot-dns-gcore --break-system-packages >/dev/null 2>&1 \
            || pip3 install certbot-dns-gcore --break-system-packages >/dev/null 2>&1 \
            || die "Не удалось установить плагин certbot-dns-gcore"
    fi

    info "Gcore DNS API, wildcard для *.${base}…"
    umask 077
    cat > "$cfg" <<EOF
dns_gcore_apitoken = ${gcore_token}
EOF
    chmod 600 "$cfg"

    certbot certonly --non-interactive --agree-tos --email "$email" \
        --authenticator dns-gcore --dns-gcore-credentials "$cfg" \
        --dns-gcore-propagation-seconds 30 \
        -d "$base" -d "*.${base}" \
        || { rm -f "$cfg"; die "Не удалось сгенерировать сертификаты. Проверьте введенные данные и настройки DNS."; }

    CERT_LIVE_DIR="/etc/letsencrypt/live/${base}"
    _certs_stage_for_container "$domain" "$CERT_LIVE_DIR"
    _certs_install_hook "$domain" "$CERT_LIVE_DIR"
    ok "Сертификаты найдены в /etc/letsencrypt/live/ (wildcard *.${base})."
}

# ── Точка входа: интерактивный выбор метода (как у eGamesAPI) ────────
# certs_acquire <domain> → выставит CERT_FC_HOST / CERT_KEY_HOST
certs_acquire(){
    local domain="$1"
    step "Генерируем сертификаты для ${domain}"

    # certbot + плагин Cloudflare (gcore-плагин ставится в своём методе)
    deps_check certs

    # уже есть валидный серт? предложим переиспользовать
    local base; base="$(extract_base_domain "$domain")"
    for cand in "/etc/letsencrypt/live/${domain}" "/etc/letsencrypt/live/${base}"; do
        if [[ -f "${cand}/fullchain.pem" ]]; then
            if ask_yn "Сертификаты найдены в ${cand}. Переиспользовать?" Y; then
                CERT_LIVE_DIR="$cand"; _certs_stage_for_container "$domain" "$cand"
                ok "Использую существующий серт."; return 0
            fi
        fi
    done

    # 1) СНАЧАЛА выбор метода
    echo -e "  ${C_Y}1)${C_0} Cloudflare API (поддерживает wildcard)"
    echo -e "  ${C_Y}2)${C_0} ACME HTTP-01 (один домен, без wildcard)"
    echo -e "  ${C_Y}3)${C_0} Gcore DNS API (поддерживает wildcard)"
    local m; ask "Выберите метод генерации сертификатов" m "1"
    [[ "$m" =~ ^[123]$ ]] || die "Неверный метод получения сертификата"

    # 2) email для Let's Encrypt (нужен всем методам)
    local email
    ask "Введите ваш email для регистрации в Let's Encrypt" email "admin@${base}"

    # 3) данные под выбранный метод + вызов
    case "$m" in
        1) local tok; ask "Введите Cloudflare API токен или глобальный ключ" tok ""
           [[ -n "$tok" ]] || die "Установка прервана пользователем."
           local cfmail; ask "Введите зарегистрированную почту Cloudflare (пусто = используется API-токен)" cfmail ""
           certs_cloudflare "$domain" "$email" "$tok" "$cfmail" ;;
        2) certs_acme_standalone "$domain" "$email" ;;
        3) local gtok; ask "Введите API‑токен Gcore" gtok ""
           [[ -n "$gtok" ]] || die "Установка прервана пользователем."
           certs_gcore "$domain" "$email" "$gtok" ;;
    esac
}
