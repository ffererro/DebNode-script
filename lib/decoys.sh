#!/usr/bin/env bash
# lib/decoys.sh — каталог заглушек dist/decoys/ как единственный источник
# витрин для всех инсталлов (WAF/ddg.sh — витрина-магазин, node_install.sh —
# selfsteal-маскировка). Тема = каталог decoys/<name>/ с meta.conf (словари
# путей WAF, бренд-дефолт) и index.html-шаблоном (5 плейсхолдеров + маркер).
# Шаблоны лёгкие и самодостаточные — в отличие от тяжёлой витрины CDN-режима
# StreamHub (mask.sh, бандл ~490 МБ), которая живёт отдельно на раздаче.
# Зависит от common.sh (логгеры/ask) и DIST_BASE.

# DECOYS_LOCAL — локальный каталог тем вместо скачивания с раздачи
# (переопределяется тестами песочницы; на ноде пуст → curl с DIST_BASE).
DECOYS_LOCAL="${DECOYS_LOCAL:-}"
DECOYS_VER=""                 # последняя прочитанная строка "имя версия"
declare -a DECOYS_NAMES=()    # имена тем из VERSION (для меню/выбора)

# decoys_fetch_list — список тем из decoys/VERSION в DECOYS_NAMES.
# Формат VERSION: «# комментарий» либо «<имя> <версия>» по строке.
decoys_fetch_list(){
    DECOYS_NAMES=()
    local ver
    if [[ -n "$DECOYS_LOCAL" ]]; then
        [[ -f "${DECOYS_LOCAL}/VERSION" ]] || { err "Нет ${DECOYS_LOCAL}/VERSION."; return 1; }
        ver="$(cat "${DECOYS_LOCAL}/VERSION")"
    else
        ver="$(curl -fsSL --retry 2 --retry-all-errors --max-time 15 \
                    "${DIST_BASE}/decoys/VERSION" 2>/dev/null)" \
            || { err "Не удалось скачать каталог заглушек (${DIST_BASE}/decoys/VERSION)."; return 1; }
    fi
    local line name
    while IFS= read -r line; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        name="$(awk '{print $1}' <<<"$line")"
        # имя темы входит в путь — отсекаем всё кроме [a-z0-9_-]
        [[ "$name" =~ ^[a-z0-9_-]+$ ]] || continue
        DECOYS_NAMES+=( "$name" )
    done <<<"$ver"
    (( ${#DECOYS_NAMES[@]} > 0 )) || { err "Каталог заглушек пуст."; return 1; }
}

# decoy_fetch <имя> <вебрут> — скачать тему (meta.conf + шаблон) и загрузить
# мету в глобалы DECOY_TITLE/DECOY_DESC/DECOY_BRAND, DECOY_API_PATHS[],
# DECOY_WS_DICT[], DECOY_XH_DICT[]. Шаблон кладётся как <вебрут>/index.html.template.
decoy_fetch(){
    local name="$1" webroot="$2"
    [[ "$name" =~ ^[a-z0-9_-]+$ ]] || { err "Некорректное имя темы: ${name}."; return 1; }
    mkdir -p "$webroot"
    local base f
    # Приватный каталог mktemp -d (0700): прежний предсказуемый каталог с PID
    # в world-writable /tmp локальный юзер мог создать заранее и подменить
    # meta.conf между загрузкой и source (исполнение от root).
    local tmp; tmp="$(mktemp -d "${TMPDIR:-/tmp}/aperture-decoy.XXXXXX" 2>/dev/null)" || return 1
    if [[ -n "$DECOYS_LOCAL" ]]; then
        base="${DECOYS_LOCAL}/${name}"
        [[ -f "${base}/meta.conf" && -f "${base}/index.html" ]] \
            || { err "Тема «${name}» неполна в ${DECOYS_LOCAL}."; rm -rf "$tmp"; return 1; }
        cp "${base}/meta.conf" "${base}/index.html" "$tmp/"
    else
        base="${DIST_BASE}/decoys/${name}"
        for f in meta.conf index.html; do
            curl -fsSL --retry 2 --retry-all-errors --max-time 20 \
                 -o "${tmp}/${f}" "${base}/${f}" 2>/dev/null \
                || { err "Не удалось скачать ${f} темы «${name}»."; rm -rf "$tmp"; return 1; }
        done
    fi
    # мета — наш файл с раздачи, source безопасен ровно настолько же,
    # насколько и сами stage-скрипты (m.sh исполняет их с той же раздачи)
    # shellcheck disable=SC1090
    source "${tmp}/meta.conf"
    mv "${tmp}/index.html" "${webroot}/index.html.template"
    rm -rf "$tmp"
    # страховка: после source мета обязана содержать минимум
    [[ -n "${DECOY_TITLE:-}" && -f "${webroot}/index.html.template" ]] \
        || { err "Тема «${name}»: битая мета или шаблон."; return 1; }
}

# decoy_render <вебрут> <бренд> <домен> <контакт> <маркер> — подстановка
# плейсхолдеров в index.html.template → index.html (+robots.txt, права 644).
# Один проход подстановки: плейсхолдер-подобный ввод пользователя не
# подставится повторно. Маркер встаёт <meta name="deployment"> перед </head>
# (по нему e2e-проверка отличает ЭТУ витрину от кэша эджа).
decoy_render(){
    local webroot="$1" brand="$2" domain="$3" contact="${4:-}" marker="${5:-}"
    [[ -f "${webroot}/index.html.template" ]] || { err "Нет шаблона в ${webroot}."; return 1; }
    [[ -n "$marker" ]] || marker="decoy-$(openssl rand -hex 12)"
    python3 - "$webroot" "$brand" "$domain" "$contact" "$marker" <<'PY'
import html,pathlib,re,sys
root=pathlib.Path(sys.argv[1]);brand,domain,contact,marker=sys.argv[2:]
values={'__BRAND_HTML__':html.escape(brand),'__BRAND_ATTR__':html.escape(brand,quote=True),
        '__DOMAIN_HTML__':html.escape(domain),'__CONTACT_ATTR__':html.escape(contact,quote=True),
        '__CONTACT_HIDDEN__':'' if contact else 'hidden'}
source=(root/'index.html.template').read_text(encoding='utf-8')
# One pass prevents placeholder-looking user input from being substituted again.
source=re.sub('|'.join(map(re.escape,values)),lambda m:values[m[0]],source)
source=source.replace('</head>','<meta name="deployment" content="'+html.escape(marker,quote=True)+'"></head>')
(root/'index.html').write_text(source,encoding='utf-8')
(root/'index.html.template').unlink()
(root/'robots.txt').write_text('User-agent: *\nAllow: /\n',encoding='utf-8')
for f in ['index.html','robots.txt']: (root/f).chmod(0o644)
PY
}

# decoy_choose <промпт> <имя-var> [дефолт] — интерактивный выбор темы.
# Дефолт "random" (или пусто при единственной теме) — случайная из каталога.
# Свои локалы — с __ (кроме ans: это мостик в ask, у ask все локалы __ —
# см. контракт в common.sh). Пишем коллеру по имени (printf -v), поэтому
# «обычные» имена локалов здесь могли бы затенить переменную коллера.
decoy_choose(){
    local __prompt="$1" __var="$2" __def="${3:-random}"
    (( ${#DECOYS_NAMES[@]} > 0 )) || decoys_fetch_list || return 1
    if (( ${#DECOYS_NAMES[@]} == 1 )); then
        printf -v "$__var" '%s' "${DECOYS_NAMES[0]}"
        info "Единственная тема заглушки: ${DECOYS_NAMES[0]}."
        return 0
    fi
    echo -e "  ${C_C}Темы заглушек:${C_0}"
    local __i
    for __i in "${!DECOYS_NAMES[@]}"; do
        echo -e "   $((__i+1))) ${DECOYS_NAMES[$__i]}"
    done
    local ans
    if [[ "$__def" == "random" ]]; then
        ask "${__prompt} (1-${#DECOYS_NAMES[@]}, Enter — случайная)" ans ""
        if [[ -z "$ans" ]]; then
            printf -v "$__var" '%s' "${DECOYS_NAMES[$((RANDOM % ${#DECOYS_NAMES[@]}))]}"
            ok "Тема: ${!__var}"
            return 0
        fi
    else
        ask "${__prompt} (1-${#DECOYS_NAMES[@]})" ans "$__def"
    fi
    if [[ "$ans" =~ ^[0-9]+$ ]] && (( ans >= 1 && ans <= ${#DECOYS_NAMES[@]} )); then
        printf -v "$__var" '%s' "${DECOYS_NAMES[$((ans-1))]}"
    elif [[ " ${DECOYS_NAMES[*]} " == *" ${ans} "* ]]; then
        printf -v "$__var" '%s' "$ans"
    else
        warn "Нет такой темы — оставляю случайную."
        printf -v "$__var" '%s' "${DECOYS_NAMES[$((RANDOM % ${#DECOYS_NAMES[@]}))]}"
    fi
}
