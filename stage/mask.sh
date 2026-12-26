#!/usr/bin/env bash
# stage/mask.sh — сайт StreamHub (онлайн-кинотеатр) для Caddy.
# Каталог и плеер — статический бандл; HLS-сегменты отдаются из /stream/<slug>/.
# Бандл тянется с раздачи (DIST_BASE) одним tar.xz и распаковывается в WEBROOT.
# Идемпотентно: FORCE_REDEPLOY=1 чтобы перекачать. Зависит от common.sh.

MASK_BUNDLE="streamhub-site.tar.xz"
MASK_BUNDLE_URL="${MASK_BUNDLE_URL:-https://github.com/ffererro/DebNode-script/releases/latest/download/${MASK_BUNDLE}}"

# streamhub_mask_ensure_xz — xz обязателен для распаковки .tar.xz.
# На чистой ноде xz отсутствует (минимальный образ Debian/Ubuntu), из-за чего
# tar -xJf умирал «xz: Cannot exec» ПОСЛЕ скачивания 400+ МБ бандла.
# Ставим тихо сами; deps_check(base) страхует заранее (профиль base).
streamhub_mask_ensure_xz(){
    command -v xz >/dev/null 2>&1 && return 0
    info "xz не найден — ставлю xz-utils (распаковка бандла)…"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq xz-utils >/dev/null 2>&1 \
      || die "Нет xz и установить не вышло — выполни: apt-get install xz-utils"
    command -v xz >/dev/null 2>&1 || die "xz-utils установлен, но бинарь xz не найден."
    ok "xz — установлен"
}

mask_run(){
    step "Сайт StreamHub (онлайн-кинотеатр)"
    mkdir -p "$WEBROOT"

    local need=0
    [[ "${FORCE_REDEPLOY:-0}" == "1" ]] && need=1
    [[ ! -f "${WEBROOT}/index.html" ]] && need=1
    # обновление, если на раздаче свежее (сверка по ETag-кешу)
    local ver_url="${DIST_BASE}/mask/VERSION"
    local remote_ver local_ver="none"
    # --retry без --retry-all-errors не ретраит HTTP-коды (404/403 не «транзиентные»
    # для curl) — при мигании раздачи запуск падал, а ручной повтор помогал.
    # Ретраим все ошибки внутри одного запуска; VERSION — дважды, чтобы сбой
    # версии не заставил свежую ноду перекачать 490 МБ при следующем запуске.
    remote_ver=$(curl -fsSL --retry 2 --retry-all-errors --max-time 10 "$ver_url" 2>/dev/null | head -1) || remote_ver=""
    [[ -f "${WEBROOT}/.site-version" ]] && local_ver=$(cat "${WEBROOT}/.site-version" 2>/dev/null)
    [[ -n "$remote_ver" && "$remote_ver" != "$local_ver" ]] && need=1

    if (( need )); then
        info "Загрузка бандла сайта (v${remote_ver:-?})…"
        local tmp; tmp=$(mktemp -d)
        if ! curl -fsSL --retry 3 --retry-all-errors --retry-delay 2 --max-time 300 \
              -o "${tmp}/${MASK_BUNDLE}" "${MASK_BUNDLE_URL}"; then
            rm -rf "$tmp"
            if [[ -f "${WEBROOT}/index.html" ]]; then
                warn "Раздача недоступна, оставляем текущий сайт."
            else
                die "Не удалось скачать бандл сайта с ${DIST_BASE}/mask/."
            fi
        else
            streamhub_mask_ensure_xz
            # распаковка в чистый каталог: .old на время замены
            rm -rf "${tmp}/site"
            mkdir -p "${tmp}/site"
            tar -xJf "${tmp}/${MASK_BUNDLE}" -C "${tmp}/site" \
              || { rm -rf "$tmp"; die "Бандл не распаковывается (проверь xz: apt-get install xz-utils)."; }
            [[ -f "${tmp}/site/index.html" ]] \
              || { rm -rf "$tmp"; die "В бандле нет index.html."; }
            rm -rf "${WEBROOT}.new"
            mv "${tmp}/site" "${WEBROOT}.new"
            [[ -d "$WEBROOT" ]] && mv "$WEBROOT" "${WEBROOT}.old.$$"
            mv "${WEBROOT}.new" "$WEBROOT"
            rm -rf "${WEBROOT}.old.$$"
            [[ -n "$remote_ver" ]] && echo "$remote_ver" > "${WEBROOT}/.site-version"
            rm -rf "$tmp"
            ok "Сайт развёрнут (v${remote_ver:-?})."
        fi
    else
        info "Сайт уже на месте (v${local_ver}), FORCE_REDEPLOY=1 чтобы перекачать."
    fi

    # sitemap.xml и robots.txt с реальным доменом ноды — в бандле они с плейсхолдером.
    local domain; domain="$(env_get DOMAIN 2>/dev/null)"
    if [[ -n "$domain" && -f "${WEBROOT}/sitemap.xml" ]]; then
        sed -i "s|__SH_DOMAIN__|${domain}|g" "${WEBROOT}/sitemap.xml" "${WEBROOT}/robots.txt" 2>/dev/null || true
    fi

    ok "StreamHub готов."
}
