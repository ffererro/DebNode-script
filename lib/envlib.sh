#!/usr/bin/env bash
# lib/envlib.sh — управление deploy.env ноды.
# Зависит от common.sh (ENV_FILE, APERTURE_ETC, цвета).
#
# Модель данных deploy.env (УНИКАЛЬНОЕ для ноды):
#   DOMAIN          — основной домен (на него серт)
#   PANEL_IP        — IP сервера панели (для firewall)
#   CERT_FC/CERT_KEY— пути к сертам внутри nginx/haproxy-контейнера
#   NODE_PORT       — сервисный порт ноды (default 2222)
#   XRAY_BASE_PORT  — с какого порта начинаются inbound'ы (default 4443)
#   ACTIVE_PRESETS  — список активных пресетов через пробел ("yandex" или "yandex mts-query")
#   <preset>_cookie — кука на каждый пресет (имя файла-пресета = имя переменной)
#                     напр.: yandex_cookie="...", mts-query_cookie="..."
#                     ВНИМАНИЕ: имена с дефисом → доступ через ${!ref}, не напрямую.

env_init_dirs(){
    mkdir -p "$APERTURE_ETC" "$PRESET_DIR"
    chmod 700 "$APERTURE_ETC"
}

# Значение из строки 'KEY=…' файла: общий раскавычиватель для env_get и env_load.
# env_set пишет KEY="…" с экранированием \ → \\ и " → \"; раскрываем в ОБРАТНОМ
# порядке — сначала \", потом \\ (иначе последовательность \\\" развернётся в
# два шага неверно). Раньше env_get только срезал внешние кавычки: roundtrip
# значений с " или \ был битым (BUG-2). Строка без обрамляющих кавычек
# (файл правили руками) — как есть.
_env_val_of(){   # <строка KEY=…> → значение
    local v="${1#*=}" re='^"(([^"\\]|\\.)*)"([[:space:]]*(#.*)?)?$'
    # Тело — до ЗАКРЫВАЮЩЕЙ кавычки (экранированные \" и \\ её не закрывают);
    # после неё допустимы только пробелы и комментарий — формат «KEY="v"   # c»
    # (как в примерах docs/LIB_ENV.md) HEAD понимал через source, а парсер
    # без этого брал значение вместе с кавычками и комментарием (ревизия 30.11).
    if [[ "$v" =~ $re ]]; then
        v="${BASH_REMATCH[1]}"
    elif [[ "$v" == \"*\" ]]; then
        v="${v:1:${#v}-2}"
    else
        printf '%s' "$v"; return 0
    fi
    v="${v//\\\"/\"}"; v="${v//\\\\/\\}"
    printf '%s' "$v"
}

# Строка KEY=… в файле — литеральным префиксом, а не grep -E: метасимволы
# regex в имени ключа (точка в «foo.bar_cookie») матчили чужие строки (BUG-9).
_env_find_line(){   # <файл> <ключ> → последняя строка «ключ=…» (пусто = нет)
    local f="$1" key="$2" l line=""
    [[ -f "$f" ]] || return 1
    while IFS= read -r l || [[ -n "$l" ]]; do    # последняя строка без \n тоже читается
        [[ "$l" == "${key}="* ]] && line="$l"
    done < "$f"
    [[ -n "$line" ]] || return 1
    printf '%s\n' "$line"
}

# Загрузить .env в окружение БЕЗ source: файл читается построчно, значения
# проходят через тот же раскавычиватель, что env_get. Прежний `. "$ENV_FILE"`
# исполнял $(…)/бэктики/`${…}` из значений (BUG-8: правка deploy.env руками
# или компромисс файла = произвольная команда от root) и ругался «command not
# found» на ключи с дефисом (<preset>_cookie) — такие ключи читаются только
# через env_get, в окружение не попадают (bash не экспортирует такие имена).
# Как и source, терпим отступ в начале строки и префикс «export » (ручно
# правленный файл не должен стать строже, чем был).
env_load(){
    [[ -f "$ENV_FILE" ]] || return 1
    local line key
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
        key="${BASH_REMATCH[2]}"
        export "$key=$(_env_val_of "x=${BASH_REMATCH[3]}")"
    done < "$ENV_FILE"
    return 0
}

# Записать одну переменную KEY=VALUE в .env (создаёт/заменяет строку).
# Имя переменной может содержать дефис (для <preset>_cookie) — пишем как есть,
# читаем потом через env_get (grep), а не через source для таких ключей.
# Формат файла построчный: значение с переводом строки записать нельзя —
# отказ (иначе «хвост» значения становится чужими строками файла).
env_set(){
    local key="$1" val="$2"
    if [[ "$val" == *$'\n'* || "$val" == *$'\r'* ]]; then
        warn "env_set ${key}: значение с переводом строки не поддерживается — не записано."
        return 1
    fi
    env_init_dirs
    touch "$ENV_FILE"; chmod 600 "$ENV_FILE"
    # экранируем для безопасной записи в кавычках
    local esc="${val//\\/\\\\}"; esc="${esc//\"/\\\"}"
    # Без sed: удаляем старую строку (если есть) и дописываем новую.
    # Так значения со слэшами (пути сертов) не ломают замену. Старая строка
    # ищется литеральным префиксом «ключ=» (BUG-9: grep -E по ключу с точкой
    # сносил и чужие строки — «foo.bar_cookie» удалял «fooxbar_cookie»).
    local tmp="${ENV_FILE}.tmp.$$" l
    : > "$tmp"
    while IFS= read -r l || [[ -n "$l" ]]; do
        [[ "$l" == "${key}="* ]] || printf '%s\n' "$l" >> "$tmp"
    done < "$ENV_FILE"
    echo "${key}=\"${esc}\"" >> "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
}

# Прочитать переменную из .env (надёжно, без source — работает с дефисами в имени)
env_get(){
    local key="$1" line
    line="$(_env_find_line "$ENV_FILE" "$key")" || return 1
    _env_val_of "$line"
}

# Кука по имени пресета (имя файла = имя переменной + _cookie)
env_cookie_of(){ env_get "${1}_cookie"; }

# Сгенерировать и сохранить куку для пресета, если её ещё нет. Печатает куку.
env_ensure_cookie(){
    local preset="$1" existing
    existing="$(env_cookie_of "$preset" 2>/dev/null || true)"
    if [[ -n "$existing" ]]; then printf '%s' "$existing"; return 0; fi
    local c; c="$(openssl rand -hex 16)"
    env_set "${preset}_cookie" "$c"
    printf '%s' "$c"
}

# Список активных пресетов (массив через stdout, по строке)
env_active_presets(){
    local ap; ap="$(env_get ACTIVE_PRESETS 2>/dev/null || true)"
    [[ -n "$ap" ]] && tr ' ' '\n' <<<"$ap" | sed '/^$/d'
}

# Добавить пресет в ACTIVE_PRESETS (без дублей)
env_add_active_preset(){
    local p="$1" cur; cur="$(env_get ACTIVE_PRESETS 2>/dev/null || true)"
    for x in $cur; do [[ "$x" == "$p" ]] && return 0; done
    local nw; nw="$(echo "$cur $p" | xargs)"   # trim
    env_set ACTIVE_PRESETS "$nw"
}

# Показать конфиг человеку (пункт меню 3). Просто cat .env с пояснением сверху.
env_show(){
    if [[ ! -f "$ENV_FILE" ]]; then warn "Конфиг ещё не создан (запусти «Полная настройка CDN»)."; return 1; fi
    step "Текущий конфиг ноды (${ENV_FILE})"
    echo -e "${C_GR}# Это конфиг ЭТОЙ ноды. Уникальные данные: домен, IP, куки, серты.${C_0}"
    echo -e "${C_GR}# CDN-параметры (буферы/паддинг) лежат в пресетах: ${PRESET_DIR}/${C_0}\n"
    # подсветим ключевые строки
    sed -E "s/^(DOMAIN|PANEL_IP|ACTIVE_PRESETS)=/$(printf '%b' "${C_C}")\1=$(printf '%b' "${C_0}")/" "$ENV_FILE"
}
