#!/usr/bin/env bash
# stage/update.sh — пункт «Обновить + перегенерить» (общий).
# 1) сверяет версии локальных пресетов с раздачей (presets/VERSION)
# 2) тянет свежие .json если устарели (АВТОНОМНОСТЬ: только по этому действию, не в фоне)
# 3) регенерит конфиги (gen_all) и перезагружает контейнеры
# Зависит от: common.sh, envlib.sh, gen.sh. DIST_BASE задаётся активатором.

# Базовый URL раздачи (откуда качаем пресеты). Переопределяется в m.sh.
: "${DIST_BASE:=https://raw.githubusercontent.com/ffererro/DebNode-script/main}"

update_run(){
    step "Обновление пресетов и перегенерация"
    deps_check base jq
    env_load || die "Нет конфига — сначала «Полная настройка CDN»."

    # ── режим WAF: CDN-пресеты не участвуют — просто регенерим конфиги ──
    local mode; mode="$(env_get NODE_MODE 2>/dev/null)"; mode="${mode:-cdn}"
    if [[ "$mode" == "waf" ]]; then
        info "Нода в режиме WAF ($(env_get WAF_PROVIDER)) — синхронизация CDN-пресетов не нужна."
        gen_all
        _update_reload
        ok "Готово (WAF)."
        return 0
    fi

    mapfile -t presets < <(env_active_presets)
    [[ ${#presets[@]} -gt 0 ]] || die "Нет активных пресетов."

    # ── 1. Версии на раздаче ──
    # BUG-11: фиксированный /tmp/aperture_VERSION — предсказуемый путь root-записи
    # (symlink-гонка: локальный юзер подкладывает ссылку на системный файл,
    # curl -o пишет по ней). Уникальный файл через mktemp, снятие в конце и на
    # раннем выходе; протухший файл старых версий подчищаем.
    local remote_ver_file
    remote_ver_file="$(mktemp /tmp/aperture_VERSION.XXXXXX 2>/dev/null)" || remote_ver_file="/tmp/aperture_VERSION.$$"
    rm -f /tmp/aperture_VERSION 2>/dev/null || true
    if ! curl -fsSL --max-time 15 "${DIST_BASE}/presets/VERSION" -o "$remote_ver_file" 2>/dev/null; then
        rm -f "$remote_ver_file"
        warn "Не удалось получить VERSION с раздачи (${DIST_BASE}). Регенерю на текущих пресетах."
        gen_all; _update_reload; return 0
    fi

    # ── 2. Для каждого активного пресета: сравнить и при нужде скачать ──
    local updated=0
    for p in "${presets[@]}"; do
        local rver lver
        rver="$(awk -v n="$p" '$1==n{print $2}' "$remote_ver_file" 2>/dev/null)"
        lver="$(jq -r '.version // 0' "${PRESET_DIR}/${p}.json" 2>/dev/null || echo 0)"
        if [[ -z "$rver" ]]; then warn "  [$p] нет на раздаче — пропуск."; continue; fi
        if [[ "$rver" != "$lver" ]]; then
            info "  [$p] ${lver} → ${rver}, качаю свежий…"
            if curl -fsSL --max-time 15 "${DIST_BASE}/presets/${p}.json" -o "${PRESET_DIR}/${p}.json.tmp" 2>/dev/null \
               && jq empty "${PRESET_DIR}/${p}.json.tmp" 2>/dev/null; then
                mv "${PRESET_DIR}/${p}.json.tmp" "${PRESET_DIR}/${p}.json"
                ok "  [$p] обновлён до v${rver}"
                updated=1
            else
                rm -f "${PRESET_DIR}/${p}.json.tmp"
                warn "  [$p] скачивание/валидация не удались — оставляю старый."
            fi
        else
            ok "  [$p] актуален (v${lver})"
        fi
    done

    [[ $updated -eq 1 ]] && info "Пресеты обновлены." || info "Все пресеты были актуальны."
    rm -f "$remote_ver_file"   # BUG-11: временный файл не остаётся в /tmp

    # ── 3. Регенерация + перезагрузка ──
    gen_all
    _update_reload
    ok "Готово."
}

_update_reload(){
    local mode; mode="$(env_get NODE_MODE 2>/dev/null)"; mode="${mode:-cdn}"

    # ── бан-монтинг: перепишем compose актуальным генератором ──
    # (старые ноды установлены до фичи — compose не имеет байндинга;
    #  haproxy.cfg с ACL без файла → упадёт, поэтому пересоздаём).
    if [[ "$mode" == "waf" ]]; then
        declare -F _waf_haproxy_compose >/dev/null 2>&1 && _waf_haproxy_compose
        # caddy-compose тоже переписываем и ПЕРЕСОЗДАЁМ контейнер: сокет-раскладка
        # сменилась (network_mode=none, витрина /srv, персистентный каталог сокета
        # ${CADDY_DIR}/run) — хот-релоад монтировки/сети не сменит. Порядок важен:
        # caddy поднимается ДО haproxy (сокет в новом месте должен появиться).
        declare -F _waf_caddy_compose >/dev/null 2>&1 && _waf_caddy_compose
        if docker ps --format '{{.Names}}' | grep -q '^caddy$'; then
            ( cd "$CADDY_DIR" && docker compose up -d ) >/dev/null 2>&1 \
                && ok "Caddy пересоздан (сокет-раскладка)." || warn "Caddy up -d не сработал."
        fi
    else
        declare -F _install_haproxy_container >/dev/null 2>&1 && _install_haproxy_container
    fi

    if docker ps --format '{{.Names}}' | grep -q '^haproxy$'; then
        # up -d пересоздаёт контейнер ТОЛЬКО если compose изменился (примет новый байндинг)
        ( cd "$HAPROXY_DIR" && docker compose up -d ) >/dev/null 2>&1 \
            && ok "HAProxy up -d (${mode})." || warn "HAProxy up -d не сработал."
        # haproxy.cfg читается только при старте — рестарт применяет свежий конфиг.
        # Итог честный: оба способа не сработали → warn (иначе «перезапущен»
        # печаталось всегда, а фронт молча жил со старым конфигом).
        if ( cd "$HAPROXY_DIR" && docker compose restart ) >/dev/null 2>&1; then
            ok "HAProxy перезапущен со свежим конфигом."
        elif docker restart haproxy >/dev/null 2>&1; then
            ok "HAProxy перезапущен со свежим конфигом (docker restart)."
        else
            warn "HAProxy НЕ перезапущен — работает со СТАРЫМ конфигом. Смотри: ( cd $HAPROXY_DIR && docker compose logs )."
        fi
    fi
    # CDN-Caddy умеет горячий reload (WAF-caddy пересоздан выше — admin off)
    if [[ "$mode" != "waf" ]] && docker ps --format '{{.Names}}' | grep -q '^caddy$'; then
        if docker exec caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
            ok "Caddy перечитал конфиг."
        elif ( cd "$CADDY_DIR" && docker compose restart ) >/dev/null 2>&1; then
            ok "Caddy перезапущен (reload не сработал)."
        else
            warn "Caddy НЕ перечитал конфиг — работает со СТАРЫМ. Смотри: docker logs caddy."
        fi
    fi
    warn "node_profile.json изменён — не забудь обновить его в панели Remnawave."
}
