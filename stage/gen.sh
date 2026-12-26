#!/usr/bin/env bash
# stage/gen.sh — СЕРДЦЕ инструмента.
# Из deploy.env (уникальное ноды) + JSON-пресетов (CDN-параметры) генерит:
#   • node_profile.json   — для вставки в панель Remnawave (Xray inbounds, по одному на пресет)
#   • xhttp_extra.json     — для Host в панели (по одному на пресет; печатаются в пункте 5)
#   • haproxy.cfg          — вход :443, TLS, раскид по куке → нужный inbound, иначе Caddy
#   • Caddyfile            — заглушка StreamHub на loopback
#
# Каждый активный пресет = отдельный Xray-inbound на своём порту (XRAY_BASE_PORT+N),
# своя кука (<preset>_cookie), свой набор xHTTP-параметров из пресета.
# HAProxy различает CDN по КУКЕ (SNI не используется — accept any SNI, default cert).
#
# Зависит от: common.sh, envlib.sh. Требует jq.

gen_all(){
    deps_check jq
    env_load || die "Нет ${ENV_FILE} — сначала «Полная настройка CDN»."

    # ── диспетчер режимов: нода работает ЛИБО как CDN, ЛИБО как WAF ──
    local mode; mode="$(env_get NODE_MODE 2>/dev/null)"; mode="${mode:-cdn}"
    if [[ "$mode" == "waf" ]]; then
        declare -F waf_gen_all >/dev/null 2>&1 \
            || die "NODE_MODE=waf, но stage/waf.sh не загружен (запусти через m.sh)."
        waf_gen_all
        return $?
    fi

    local domain; domain="$(env_get DOMAIN)";        [[ -n "$domain" ]] || die "DOMAIN пуст."
    local xbase;  xbase="$(env_get XRAY_BASE_PORT)";  xbase="${xbase:-4443}"
    local cert_fc; cert_fc="$(env_get CERT_FC)"
    local cert_key; cert_key="$(env_get CERT_KEY)"
    local caddy_port; caddy_port="8080"

    mapfile -t presets < <(env_active_presets)
    [[ ${#presets[@]} -gt 0 ]] || die "ACTIVE_PRESETS пуст — нечего генерить."

    step "Генерация конфигов (${#presets[@]} CDN: ${presets[*]})"

    # ── собираем inbounds (по одному на пресет) и карту cookie→port ──
    local inbounds_json="[]"
    local -a haproxy_cookie_rules=()   # строки ACL для haproxy
    local -a haproxy_backends=()       # backend-блоки
    local port="$xbase"
    local idx=0
    # mts (МТС MWS) ходит на origin ТОЛЬКО по http://IP:80 — фронт на :80 HAProxy
    # держит всегда; при mts он роутит по куке, без mts — 301 на https (см. _gen_haproxy).
    local http80=0

    for p in "${presets[@]}"; do
        local pf="${PRESET_DIR}/${p}.json"
        [[ -f "$pf" ]] || die "Не найден локальный пресет: $pf (запусти «Обновить»)."
        local cookie; cookie="$(env_cookie_of "$p")"
        [[ -n "$cookie" ]] || { cookie="$(env_ensure_cookie "$p")"; }

        info "  [$p] порт ${port}, cookie ${cookie:0:8}…"

        # тип транспорта: xhttp (дефолт) или ws (WebSocket, напр. StormWall)
        local net; net="$(jq -r '.network // "xhttp"' "$pf")"
        [[ "$p" == "mts" ]] && http80=1

        # один inbound для этого пресета (Xray VLESS на 127.0.0.1:port)
        local inbound
        if [[ "$net" == "ws" ]]; then
            info "    транспорт: ws (WebSocket)"
            # ws: path + host в wsSettings; заголовки (Host) для маскировки
            inbound="$(jq -n \
                --arg tag "CDN_${p}" \
                --argjson port "$port" \
                --slurpfile preset "$pf" \
                '{
                    tag: $tag, port: $port, listen: "127.0.0.1", protocol: "vless",
                    settings: { clients: [], decryption: "none" },
                    streamSettings: {
                        network: "ws",
                        wsSettings: ( $preset[0].ws // {} )
                    }
                }')"
        else
            # xhttp (как раньше): xhttpSettings = xhttp + xmux
            inbound="$(jq -n \
                --arg tag "CDN_${p}" \
                --argjson port "$port" \
                --slurpfile preset "$pf" \
                '{
                    tag: $tag, port: $port, listen: "127.0.0.1", protocol: "vless",
                    settings: { clients: [], decryption: "none" },
                    streamSettings: {
                        network: "xhttp",
                        # BUG-7: без xmux в пресете ключ не попадает в конфиг вовсе
                        # (было явное "xmux": null — потенциально невалидно для Xray)
                        xhttpSettings: ( $preset[0].xhttp + (if $preset[0].xmux then { xmux: $preset[0].xmux } else {} end) )
                    }
                }')"
        fi
        inbounds_json="$(jq --argjson nb "$inbound" '. + [$nb]' <<<"$inbounds_json")"

        # Роутинг в backend этого пресета — по КУКЕ session_id (просто и надёжно).
        # Заглушка отдаётся на любой запрос без нашей куки.
        haproxy_cookie_rules+=("    acl is_${idx} req.cook(session_id) -m str ${cookie}")
        haproxy_cookie_rules+=("    use_backend xray_${idx} if is_${idx}")
        haproxy_backends+=("backend xray_${idx}")
        haproxy_backends+=("    mode http")
        # КРИТИЧНО — докидываем завершающий слеш к пути перед отправкой в Xray.
        # Xray xhttp packet-up на клиенте формирует путь СО слешем: /api/v3/data.ts/?auth=..
        # Но CDN (Beeline) режет путь со слешем, поэтому на CDN стоит Rewrite, срезающий слеш
        # (/api/v3/data.ts/ -> /api/v3/data.ts). В итоге до ноды долетает путь БЕЗ слеша,
        # а Xray-inbound ждёт СО слешем -> без него отвечает 404. set-path возвращает слеш
        # обратно (как делает Caddy у рабочих конфигов через 'rewrite * /path/').
        # unless { path_end / } — не добавляем второй слеш, если он уже есть (прямой коннект).
        # BUG-6: только xhttp — ws-хендшейку слеш не нужен (CDN-Rewrite в его
        # цепочке нет), а строгое сравнение пути ws-inbound его отвалит.
        if [[ "$net" != "ws" ]]; then
            haproxy_backends+=("    http-request set-path %[path]/ unless { path_end / }")
        fi
        # Чистим заголовки, мешающие packet-up (сжатие/Range ломают тело аплинка)
        haproxy_backends+=("    http-request del-header Accept-Encoding")
        # h2c к Xray-inbound (cleartext HTTP/2). HAProxy 3.3+ (образ 3.4-alpine).
        haproxy_backends+=("    server x${idx} 127.0.0.1:${port} proto h2")
        haproxy_backends+=("")

        port=$((port+1)); idx=$((idx+1))
    done

    # ── node_profile.json (полный Xray-конфиг ноды) ──
    mkdir -p "$APERTURE_ETC"
    jq -n --argjson inbounds "$inbounds_json" '{
        log: { loglevel: "warning" },
        inbounds: $inbounds,
        outbounds: [
            { tag: "direct", protocol: "freedom" },
            { tag: "block",  protocol: "blackhole" }
        ],
        routing: {
            domainStrategy: "AsIs",
            rules: [
                { type:"field", ip:["geoip:private"], outboundTag:"block" },
                { type:"field", protocol:["bittorrent"], outboundTag:"block" }
            ]
        }
    }' > "${APERTURE_ETC}/node_profile.json"
    ok "  node_profile.json (${#presets[@]} inbound)"

    # ── extra.json на каждый пресет (для Host в панели) ──
    # xhttp: xhttp + xmux + headers(подстановка). ws: path/host + headers(подстановка).
    # Плейсхолдеры: {{cookie}}→session_id=<кука>, {{domain_url}}→https://<domain>/, {{domain}}→<domain>
    for p in "${presets[@]}"; do
        local pf="${PRESET_DIR}/${p}.json"
        local cookie; cookie="$(env_cookie_of "$p")"
        local net; net="$(jq -r '.network // "xhttp"' "$pf")"
        if [[ "$net" == "ws" ]]; then
            jq -n \
                --slurpfile preset "$pf" \
                --arg cookie "session_id=${cookie}" \
                --arg domain_url "https://${domain}/" \
                --arg domain "$domain" \
                '( $preset[0].ws // {} )
                 + { headers: (
                       ( $preset[0].headers // { "Cookie": "{{cookie}}" } )
                       | map_values(
                           gsub("\\{\\{cookie\\}\\}"; $cookie)
                           | gsub("\\{\\{domain_url\\}\\}"; $domain_url)
                           | gsub("\\{\\{domain\\}\\}"; $domain)
                         )
                     ) }' > "${APERTURE_ETC}/xhttp_extra_${p}.json"
        else
            jq -n \
                --slurpfile preset "$pf" \
                --arg cookie "session_id=${cookie}" \
                --arg domain_url "https://${domain}/" \
                --arg domain "$domain" \
                '( $preset[0].xhttp + ($preset[0].client_xhttp // {}) + (if $preset[0].xmux then { xmux: $preset[0].xmux } else {} end) )
                 + { headers: (
                       ( $preset[0].headers // { "Cookie": "{{cookie}}", "Referer": "{{domain_url}}" } )
                       | map_values(
                           gsub("\\{\\{cookie\\}\\}"; $cookie)
                           | gsub("\\{\\{domain_url\\}\\}"; $domain_url)
                           | gsub("\\{\\{domain\\}\\}"; $domain)
                         )
                     ) }' > "${APERTURE_ETC}/xhttp_extra_${p}.json"
        fi
    done
    ok "  xhttp_extra_<preset>.json"

    # ── haproxy.cfg ──
    _gen_haproxy "$cert_fc" "$cert_key" "$caddy_port" "$http80"
    ok "  haproxy.cfg"

    # бан-файл обязан существовать ДО старта haproxy: ACL -f падает без файла,
    # а compose-байндинг на несуществующий путь создаёт КАТАЛОГ
    local ban_file="${BAN_FILE:-${HAPROXY_DIR}/banned_ips.lst}"
    mkdir -p "$HAPROXY_DIR"; touch "$ban_file"

    # ── Caddyfile (заглушка) ──
    _gen_caddy "$caddy_port"
    ok "  Caddyfile"

    ok "Генерация завершена."
}

_gen_haproxy(){
    local cert_fc="$1" cert_key="$2" caddy_port="$3" http80="${4:-0}"
    mkdir -p "$HAPROXY_DIR"
    # HAProxy грузит ОДИН combined-pem (fullchain+key) как default cert, accept any SNI.
    # Соберём combined в папке haproxy.
    local combined="${HAPROXY_DIR}/default.pem"
    if [[ -f "$cert_fc" && -f "$cert_key" ]]; then
        cat "$cert_fc" "$cert_key" > "$combined"; chmod 600 "$combined"
    else
        warn "Серты не найдены ($cert_fc) — haproxy.cfg сгенерится, но проверь пути."
    fi

    {
        cat <<'EOF'
global
    log stdout format raw local0
    maxconn 100000
    tune.ssl.default-dh-param 2048
    # h2-тюнинг под xhttp packet-up (крупные посты 3MB, много стримов).
    # Без больших окон h2-поток packet-up зажимается и рвётся.
    tune.h2.initial-window-size 536870912
    # Стримы/соединение: 50-100+ юзеров могут ехать на одном соединении эджа
    # CDN (долгоживущий даунлинк-стрим + всплески аплинк-запросов packet-up) —
    # 1024 = запас ×2-3 от пика такого соединения.
    tune.h2.max-concurrent-streams 1024
    # 64KB-буфер: header-uplink пресеты (yandex X-Data 16384+паддинг, vk 8-12KB)
    # не влезают в дефолтные 16KB → HAProxy резал бы их 400-й. Аналог
    # nginx large_client_header_buffers у конкурентов.
    tune.bufsize 65536
    # ── global-тюнинг 3.4 (блок синхронизирован: gen.sh / ddg.sh / waf.sh) ──
    # Резерв буфера под рерайты: дефолт = половина bufsize, и именно он
    # ограничивает блок заголовков запроса (сверх — HTTP 400). Наши рерайты
    # (301, Connection: close) укладываются в 1024 с запасом — заголовки
    # получают bufsize-1024 вместо половины буфера.
    tune.maxrewrite 1024
    # rq-load сознательно НЕ ставим: авто-умерение лимита при перегрузке
    # run-queue душило бы живые нагруженные соединения (50-100 юзеров с
    # одного эджа) именно в момент пика. Реальный ограничитель — maxconn,
    # стримы его не расходуют. Потоки НЕ задаём: дефолт 3.4 — авто (все CPU
    # ноды), явный nbthread отключил бы авто-привязку CPU.
    # H2-ошибки логируем только инвалидирующие соединение: сканерский мусор
    # уровня стримов зашумляет логи, пряча реальные протокольные аномалии.
    tune.h2.log-errors connection
    # Мягкий останов: закрытие длинных xhttp/h2-туннелей растягивается на 30s
    # при soft-stop (SIGUSR1 = stop_signal в docker-compose; дефолтный сигнал
    # docker SIGTERM = мгновенный hard-stop). hard-stop-after ОБЯЗАН быть
    # выше close-spread-time — иначе дрейн зависает до таймаута.
    close-spread-time 30s
    hard-stop-after 60s

defaults
    mode http
    log global
    option httplog
    timeout connect 30s
    timeout client  3600s
    timeout server  3600s
    timeout tunnel  3600s

frontend https_in
    # alpn h2,http/1.1: xhttp packet-up приходит по HTTP/2 (alpn h2 в конфиге клиента).
    # Без объявления alpn HAProxy согласует только http/1.1 и ломает h2-запросы (<BADREQ>).
    # ssl-min-ver TLSv1.2 — чек-лист РКН: заглушка отдаёт TLS 1.2/1.3 (1.3 и так включён).
    bind :443 ssl crt /etc/haproxy/default.pem alpn h2,http/1.1 ssl-min-ver TLSv1.2
    # ── бан-лист реальных IP (silent-drop; работает в любом режиме) ──
    # Файл общий с WAF-режимом, меняется из «Защита ноды», применяется рестартом.
    acl is_banned src -f /etc/haproxy/banned_ips.lst
    http-request silent-drop if is_banned
    # раскид по КУКЕ session_id (SNI не используется: accept any → default cert)
EOF
        printf '%s\n' "${haproxy_cookie_rules[@]}"
        cat <<EOF
    # нет нашей куки → заглушка StreamHub (Caddy)
    default_backend decoy

backend decoy
    mode http
    server caddy 127.0.0.1:${caddy_port}

EOF
        # ── :80 ВСЕГДА занимает HAProxy (РКН-чеклист: настоящий сайт отвечает и на 80) ──
        # mts: MWS ходит на origin по http://IP:80 → plain-HTTP роутинг по куке;
        # без mts: бан-лист + 301 на https (заглушка ведёт себя как настоящий сайт).
        if [[ "$http80" == "1" ]]; then
            cat <<'EOF'
frontend http_in_mws
    # МТС MWS тянет с origin по http://IP:80; роутинг тот же — по куке session_id
    bind :80
    acl is_banned src -f /etc/haproxy/banned_ips.lst
    http-request silent-drop if is_banned
EOF
            printf '%s\n' "${haproxy_cookie_rules[@]}"
            cat <<'EOF'
    default_backend decoy

EOF
        else
            cat <<'EOF'
frontend http_in
    # 301 с :80 обязателен по РКН-чеклисту (заглушка ведёт себя как настоящий сайт);
    # конфликт с certbot standalone решён в certs.sh (остановка haproxy на время HTTP-01).
    bind :80
    acl is_banned src -f /etc/haproxy/banned_ips.lst
    http-request silent-drop if is_banned
    http-request redirect scheme https code 301

EOF
        fi
        printf '%s\n' "${haproxy_backends[@]}"
    } > "${HAPROXY_DIR}/haproxy.cfg"
}

_gen_caddy(){
    local caddy_port="$1"
    mkdir -p "$CADDY_DIR"
    cat > "${CADDY_DIR}/Caddyfile" <<EOF
# Сайт StreamHub (онлайн-кинотеатр) — отдаётся на чужую/отсутствующую куку.
# TLS снимает HAProxy, Caddy слушает чистый HTTP на loopback (bind 127.0.0.1):
# с одним «:8080» сайт-заглушка торчал наружу на всех интерфейсах, если ufw
# выключен/сброшен. Адрес сайта остаётся «:порт» (без хоста): «127.0.0.1:8080»
# при auto_https off Caddy читает как хост-матчер + TLS-сервер и отвечает 400
# на plain-HTTP запрос HAProxy (поймано живой проверкой на caddy 2.11).
{
    admin off
    auto_https off
}
:${caddy_port} {
    # слушать только loopback; HAProxy ходит на 127.0.0.1:8080, Host — любой
    bind 127.0.0.1
    root * ${WEBROOT}
    # HLS-сегменты и статические ассеты сайта — реальные файлы.
    # *.m3u8/*.ts только из /stream/<slug>/: по любому другому .ts-пути
    # отдаём HTML, чтобы запрос по пути туннеля не выглядел как скачивание
    # бинарника (иначе палит маскировку).
    @stream path /stream/*
    handle @stream {
        file_server
        @m3u8 path *.m3u8
        header @m3u8 Content-Type application/vnd.apple.mpegurl
        @ts path *.ts
        header @ts Content-Type video/mp2t
    }
    @assets path /assets/*
    handle @assets {
        file_server
        header Cache-Control "public, max-age=604800"
    }
    @legal path /legal/*
    handle @legal {
        file_server
        header Cache-Control "public, max-age=86400"
    }
    # всё прочее (включая путь туннеля /api/…, если запрос долетел без куки)
    # → SPA-страница StreamHub как HTML
    handle {
        rewrite * /index.html
        file_server
        header Content-Type "text/html; charset=utf-8"
    }
    # Косметика "под CDN" + ЖЁСТКИЙ ЗАПРЕТ кеширования динамических ответов.
    # Критично: CDN (напр. Beeline на профиле "Статика") иначе кеширует ответ заглушки
    # по пути туннеля и раздаёт его всем из кеша — запросы Xray перестают доходить до ноды.
    #   • Surrogate-Control no-store — читается именно CDN/reverse-proxy (Varnish/Fastly)
    #   • '>' = ПРИНУДИТЕЛЬНО заменить заголовок; -ETag/-Last-Modified убирают валидаторы кеша
    #   • к кешированию /assets и /stream это не относится — там свои заголовки выше.
    #   • HSTS — по РКН-чеклисту: TLS снимает HAProxy, сам заголовок ставит заглушка.
    @dyn not path /assets/* /stream/* /legal/*
    header @dyn {
        >Cache-Control "no-store, no-cache, must-revalidate, proxy-revalidate, max-age=0"
        >Pragma "no-cache"
        >Expires "0"
        >Surrogate-Control "no-store"
        >X-Accel-Expires "0"
        >Strict-Transport-Security "max-age=31536000; includeSubDomains"
        -ETag
        -Last-Modified
        Via "1.1 varnish"
        X-Cache "MISS"
        X-Served-By "cache-fra-edge01"
    }
}
EOF
}
