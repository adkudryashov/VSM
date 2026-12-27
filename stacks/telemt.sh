#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# УСТАНОВЩИК СТЕКА: 3x-ui-pro + telemt + telemt_panel
#
# Встроен в VSM (пункт "telemt / MTProto"), запускается локально.
#
# Два режима работы (--mode):
#   full  — ставит 3x-ui-pro с нуля, затем telemt и telemt_panel.
#           ВНИМАНИЕ: установщик панели стирает существующую /etc/x-ui
#           (БД, инбаунды, пользователей).
#   addon — ставит только telemt и telemt_panel поверх УЖЕ установленной
#           3x-ui-pro, ничего в панели не трогая. Режим по умолчанию.
#
# ОБЯЗАТЕЛЬНЫЕ ПЕРЕМЕННЫЕ:
#   DOMAIN_PANEL    — домен панели 3x-ui-pro, он же self-SNI цель для telemt
#   DOMAIN_REALITY  — домен REALITY SNI-роутинга, он же домен telemt_panel
#                     (обязан отличаться от DOMAIN_PANEL)
#
# ОПЦИОНАЛЬНЫЕ:
#   TELEMT_PORT=8444        публичный порт telemt
#   TELEMT_MASK_PORT=7444   локальный порт self-SNI vhost
#   PANEL_PORT=9444         публичный порт telemt_panel
#   TELEMT_SECRET=<hex32>   MTProto-секрет (по умолчанию генерируется;
#                           при повторном запуске переиспользуется старый)
#   INSTALL_PANEL=1         ставить ли telemt_panel (0 — пропустить этапы 4 и 5)
#   INSTALL_WEB=1           включать ли WEB Proxy (0 — пропустить этап 6)
#   PANEL_ADMIN_USER=admin
#   PANEL_ADMIN_PASS=<...>  (по умолчанию генерируется)
#   XUI_VERSION=<3.7.0>     поставить ИМЕННО эту версию 3x-ui вместо последней
#   XRAY_PIN_VERSION=26.12.22 ядро Xray в панели (пусто — оставить ядро панели;
#                           только режим full, разбор — lib/xray_pin.sh)
#   XUI_RESTORE_ARCHIVE=<архив>  вернуть 3x-ui из суточной копии VSM (только
#                           режим full, те же домены); исключает шаблон
#   XUI_PROFILE_APPLY=1     наложить шаблон /etc/vsm/xui-profile.json на свежую
#   XUI_PROFILE_NAME=<имя>  панель (только режим full); имя сервера для подписок
# ============================================================================
#
# ПРО XUI_VERSION. Пусто по умолчанию, и это не забывчивость: проект решил
# версии не фиксировать, потому что пиннинг отрезает и исправления
# безопасности (docs/DECISIONS.md). Ставим то же, что получит любой человек по
# README, — иначе проверяем не то, чем пользуются.
#
# Но откат нужен наготове. 3x-ui 3.7.0 вышел 24.08.2026 и требует миграции
# схемы базы при первом старте, а установщик mozaroc пишет в эту базу напрямую
# (INSERT INTO inbounds/hosts с явными списками колонок) и последний раз
# правился 06.08.2026 — за 18 дней до релиза. Одну схемную правку он обходит
# грамотно, щупая базу через PRAGMA table_info, но это защита от известного
# изменения, а не от новых.
#
# Если панель не встанет — XUI_VERSION=3.7.0 возвращает последнюю версию, на
# которой стек проходил приёмку целиком (стенд живёт на ней с 27.08.2026).
# Это флаг на такой случай, а не новое умолчание. Для версий до 3.8.0
# установщик 3x-ui-pro берётся с прежнего коммита — почему, см. этап 1.
#
# С 16.09.2026 без флага приезжает 3.8.x, и на ней стек целиком НЕ проверялся.
# Что в ней задевает нас, разобрано в docs/DECISIONS.md.

STACK_CONF_DIR="/etc/vsm"
STACK_CONF="$STACK_CONF_DIR/telemt.conf"
STACK_CREDS="$STACK_CONF_DIR/telemt-credentials.txt"

MODE="addon"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --mode) MODE="${2:-addon}"; shift 2 ;;
        *)      shift ;;
    esac
done
case "$MODE" in full|addon) ;; *) MODE="addon" ;; esac

log()  { echo -e "\e[1;32m[этап]\e[0m $*"; }
warn() { echo -e "\e[1;33m[!]\e[0m    $*"; }
die()  { echo -e "\e[1;31m[СБОЙ]\e[0m $*" >&2; exit 1; }
verify_or_die() { "$@" || die "проверка не прошла: $*"; }

# Отпечаток стороннего установщика: запомнить и громко сказать, если изменился.
#
# Двойник upstream_fingerprint из lib/deps.sh: этот скрипт самодостаточен и
# утилиты меню не подключает — как и с wait_for_apt, поведение копий обязано
# совпадать. Но копия здесь ОДНА на оба установщика, а не по копии на каждый:
# раньше эти тридцать строк стояли в теле этапа 1, и добавление второго
# установщика означало бы третью реализацию одного и того же.
#
# Нужно потому, что оба файла берутся с ветки main без пиннинга и выполняются
# от root. Автор 3x-ui-pro уже удалял разбор аргумента, который мы передавали,
# а его ветка `*) shift 1` проглатывает неизвестный флаг молча — узнали не от
# кода.
#
# ЭТО ПРЕДУПРЕЖДЕНИЕ, А НЕ ЗАПРЕТ: установка продолжается в любом случае.
# Фиксация версий отрезала бы и исправления безопасности, а решать, доверять ли
# новому файлу, всё равно человеку.
UPSTREAM_FP_FILE=/etc/vsm/upstream.sha256
fingerprint_upstream() {
    local url="$1" file="$2" sha old="" tmp now
    now="$(date '+%F')"
    sha="$(sha256sum "$file" 2>/dev/null | awk '{print $1}')" || sha=""
    [[ -n "$sha" ]] || { warn "Не удалось посчитать отпечаток $url — сверка пропущена."; return 0; }

    mkdir -p /etc/vsm
    if [[ -f "$UPSTREAM_FP_FILE" ]]; then
        # Построчно и сравнением поля целиком, а не грепом: в адресе есть точки
        # и слэши, а для регулярки точка — любой символ, и похожий адрес
        # соседнего проекта совпал бы заодно.
        local u h
        while read -r u h _; do
            [[ "$u" == "$url" ]] && old="$h"
        done < "$UPSTREAM_FP_FILE"
    fi

    if [[ -z "$old" ]]; then
        ( umask 077; printf '%s %s %s\n' "$url" "$sha" "$now" >> "$UPSTREAM_FP_FILE" )
        return 0
    fi
    [[ "$old" == "$sha" ]] && return 0

    warn "Сторонний установщик изменился с прошлого запуска:"
    warn "  $url"
    warn "  было  ${old}"
    warn "  стало ${sha}"
    warn "  Он выполняется от root, и аргументы могли смениться."
    # Запоминаем новый сразу: иначе предупреждение повторялось бы при каждом
    # запуске и очень быстро перестало бы читаться.
    tmp="$(mktemp "${UPSTREAM_FP_FILE}.XXXXXX")" || return 0
    awk -v u="$url" '$1 != u' "$UPSTREAM_FP_FILE" > "$tmp" 2>/dev/null || true
    printf '%s %s %s\n' "$url" "$sha" "$now" >> "$tmp"
    chmod 600 "$tmp"; mv "$tmp" "$UPSTREAM_FP_FILE"
    return 0
}

# Повторяет команду раз в секунду, пока та не вернёт 0. Нужна там, где systemd
# уже отдал "active", а сама служба ещё дозапускается: фиксированный sleep либо
# тормозит установку, либо не дожидается — и то и другое мы поймали в бою.
wait_until() {
    local tries="$1"; shift
    local i
    for ((i = 1; i <= tries; i++)); do
        if "$@"; then return 0; fi
        sleep 1
    done
    return 1
}

# Ожидание освобождения блокировки dpkg — теперь ждёт САМ apt.
#
# Здесь был цикл на fuser, двойник такого же в lib/deps.sh, и оба не работали
# на системах без psmisc: команда падает с «command not found», условие цикла
# сразу ложно, тело не выполняется ни разу. Ожидания нет, а выглядит так, будто
# оно есть. Поймано на чистой Ubuntu 26.04 (26.08.2026) — там fuser не ставится
# по умолчанию.
#
# Ключ DPkg::Lock::Timeout понимает сам apt начиная с 1.9.11 (2019). Он передан
# каждому вызову apt-get в этом файле, поэтому функция оставлена пустой: её
# зовут по месту прежней логики, и убирать вызовы значит трогать этапы, к
# которым правка отношения не имеет.
wait_for_apt() {
    return 0
}

[[ "$(id -u)" -eq 0 ]] || die "Запускай под root."

# Генератор self-SNI vhost общий с menus/telemt.sh: раньше он был двумя копиями
# одного heredoc, и одинаковый дефект пришлось бы чинить дважды.
#
# Пути считаем от своего расположения, а не жёстко. readlink -f обязателен:
# файл могут запустить по ссылке. Два dirname — потому что скрипт лежит в
# stacks/, а библиотеки в lib/: первый снимает имя файла, второй — каталог
# stacks. Свой lib/common.sh здесь не сорсится намеренно: установщик работает
# под set -euo pipefail со своими log/warn/die, а меню — без set -e, и общий
# файл пришлось бы писать под оба режима сразу.
VSM_ROOT="$(cd "$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")" && pwd)"
VSM_LIB="$VSM_ROOT/lib"
[[ -f "$VSM_LIB/nginx_mask.sh" ]] || \
    die "Не найден $VSM_LIB/nginx_mask.sh — обнови VSM (install.sh) и повтори."
# shellcheck disable=SC1091
. "$VSM_LIB/nginx_mask.sh"

[[ -f "$VSM_LIB/nginx_panel_proxy.sh" ]] || \
    die "Не найден $VSM_LIB/nginx_panel_proxy.sh — обнови VSM (install.sh) и повтори."
# shellcheck disable=SC1091
. "$VSM_LIB/nginx_panel_proxy.sh"

[[ -f "$VSM_LIB/nginx_web.sh" ]] || \
    die "Не найден $VSM_LIB/nginx_web.sh — обнови VSM (install.sh) и повтори."
# Строго ПОСЛЕ nginx_panel_proxy.sh: берёт оттуда strip/insert/apply_block.
. "$VSM_LIB/nginx_web.sh"
. "$VSM_LIB/panel_install.sh"

# Автопродление сертификата. Не обязательна по той же причине, что и страж
# панелей: на не до конца обновлённой установке её может не быть, и ронять
# из-за этого развёртывание стека незачем.
if [[ -f "$VSM_LIB/cert_renew.sh" ]]; then
    # shellcheck disable=SC1091
    . "$VSM_LIB/cert_renew.sh"
fi

# Страж «одна панель на сервер». Не обязателен: на установке, обновлённой не
# до конца, его может не быть, и разворачивать стек из-за этого мы не станем —
# отсутствие стража означает лишь, что вопрос про вторую панель не задан.
if [[ -f "$VSM_LIB/panels.sh" ]]; then
    # shellcheck disable=SC1091
    . "$VSM_LIB/panels.sh"
fi

# Шаблон настроек 3x-ui. Не обязателен по той же причине.
if [[ -f "$VSM_LIB/xui_profile.sh" ]]; then
    # shellcheck disable=SC1091
    . "$VSM_LIB/xui_profile.sh"
fi

# Подписка mihomo для роутера с XKeen. Не обязательна по той же причине.
if [[ -f "$VSM_LIB/xui_mihomo.sh" ]]; then
    # shellcheck disable=SC1091
    . "$VSM_LIB/xui_mihomo.sh"
fi

: "${DOMAIN_PANEL:?Не задан DOMAIN_PANEL}"
: "${DOMAIN_REALITY:?Не задан DOMAIN_REALITY}"

[[ "$DOMAIN_PANEL" != "$DOMAIN_REALITY" ]] || \
    die "DOMAIN_PANEL и DOMAIN_REALITY должны быть РАЗНЫМИ поддоменами: nginx stream map строит ключи по SNI, одинаковые значения дают conflicting parameter."

TELEMT_PORT="${TELEMT_PORT:-8444}"
TELEMT_MASK_PORT="${TELEMT_MASK_PORT:-7444}"
PANEL_PORT="${PANEL_PORT:-9444}"
PANEL_ADMIN_USER="${PANEL_ADMIN_USER:-admin}"

mkdir -p "$STACK_CONF_DIR"
chmod 700 "$STACK_CONF_DIR"

# Секрет и пароль переиспользуются между запусками: перегенерация ломает
# все уже выданные клиентам ссылки.
if [[ -z "${TELEMT_SECRET:-}" ]]; then
    if [[ -f "$STACK_CONF" ]] && grep -q '^TELEMT_SECRET=' "$STACK_CONF"; then
        # shellcheck disable=SC1090
        TELEMT_SECRET="$(. "$STACK_CONF"; echo "${TELEMT_SECRET:-}")"
    fi
    TELEMT_SECRET="${TELEMT_SECRET:-$(openssl rand -hex 16)}"
fi
if [[ -z "${PANEL_ADMIN_PASS:-}" ]]; then
    if [[ -f "$STACK_CONF" ]] && grep -q '^PANEL_ADMIN_PASS=' "$STACK_CONF"; then
        # shellcheck disable=SC1090
        PANEL_ADMIN_PASS="$(. "$STACK_CONF"; echo "${PANEL_ADMIN_PASS:-}")"
    fi
    PANEL_ADMIN_PASS="${PANEL_ADMIN_PASS:-$(openssl rand -base64 20)}"
fi

# Префикс пути, по которому telemt_panel доступна на 443 домена панели.
# Переиспользуется между запусками по той же причине, что секрет и пароль:
# смена префикса ломает сохранённую владельцем ссылку.
if [[ -z "${PANEL_PREFIX:-}" ]]; then
    if [[ -f "$STACK_CONF" ]] && grep -q '^PANEL_PREFIX=' "$STACK_CONF"; then
        # shellcheck disable=SC1090
        PANEL_PREFIX="$(. "$STACK_CONF"; echo "${PANEL_PREFIX:-}")"
    fi
    PANEL_PREFIX="${PANEL_PREFIX:-$(panel_proxy_gen_prefix)}"
fi

# ---------------------------------------------------------------------------
# Утилита: запись ключа в конкретную секцию TOML.
# Наивная вставка "после строки tls_domain" кладёт ключ в ту секцию, где
# tls_domain фактически лежит — а это не обязательно [censorship].
# ---------------------------------------------------------------------------

# Подмена файла С СОХРАНЕНИЕМ владельца и прав.
#
# Связка `awk > "$file.tmp" && mv "$file.tmp" "$file"` их теряет: временный
# файл создаёт оболочка от root по своему umask, и после mv чужой конфиг
# становится root:root 600.
#
# Чем это кончается, замерено 23.09.2026 на установке с нуля: установщик
# telemt кладёт /etc/telemt/telemt.toml как root:telemt 640, а служба работает
# от пользователя telemt. После нашей правки она свой конфиг уже не читает —
# «Config error: Permission denied (os error 13)» и петля перезапусков. Этап 3
# падает на verify_or_die при полностью исправном движке.
#
# Дефект был здесь всегда. Не кусался он лишь потому, что прежний установщик
# telemt оставлял конфиг доступным на чтение всем, — то есть нас прикрывала
# чужая небрежность, и увидели мы это ровно тогда, когда её исправили.
#
# Те же две строки стоят в lib/nginx_web.sh и в _atomic_replace из
# lib/expectations.sh. Третья копия появляется здесь не по недосмотру: этот
# скрипт самодостаточен и библиотек меню не подключает — как и wait_for_apt.
# Меняете здесь — проверьте там.
_toml_replace() {
    local tmp="$1" file="$2"
    # Ссылаемся на ОРИГИНАЛ, пока он ещё на месте: после mv ссылаться не на что.
    chown --reference="$file" "$tmp" 2>/dev/null
    chmod --reference="$file" "$tmp" 2>/dev/null
    mv -f "$tmp" "$file"
}

toml_set_in_section() {
    local file="$1" section="$2" key="$3" value="$4"

    if ! grep -q "^\[${section}\]" "$file"; then
        printf '\n[%s]\n%s = %s\n' "$section" "$key" "$value" >> "$file"
        return
    fi

    if awk -v s="[$section]" -v k="$key" '
        $0==s {ins=1; next}
        /^\[/ {ins=0}
        ins && $0 ~ "^[[:space:]]*"k"[[:space:]]*=" {found=1}
        END {exit !found}
    ' "$file"; then
        awk -v s="[$section]" -v k="$key" -v v="$value" '
            $0==s {print; ins=1; next}
            /^\[/ {ins=0}
            ins && $0 ~ "^[[:space:]]*"k"[[:space:]]*=" {print k" = "v; next}
            {print}
        ' "$file" > "${file}.tmp" && _toml_replace "${file}.tmp" "$file"
    else
        awk -v s="[$section]" -v k="$key" -v v="$value" '
            $0==s {print; print k" = "v; next}
            {print}
        ' "$file" > "${file}.tmp" && _toml_replace "${file}.tmp" "$file"
    fi
}

# ---------------------------------------------------------------------------
# ЭТАП 0 — предварительные проверки
# ---------------------------------------------------------------------------
log "Этап 0: предварительные проверки (режим: $MODE)"

if ! command -v dig >/dev/null 2>&1; then
    log "  ставлю dnsutils (нужен dig для проверки DNS)..."
    wait_for_apt
    apt-get -o DPkg::Lock::Timeout=300 update -qq
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -qq dnsutils >/dev/null 2>&1 || \
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -qq bind9-dnsutils >/dev/null 2>&1 || \
        die "Не удалось установить dig (пакет dnsutils/bind9-dnsutils)."
fi
command -v openssl >/dev/null 2>&1 || die "Нужен openssl."

# Домен обязан вести ИМЕННО СЮДА, а не просто резолвиться.
#
# Прежде проверялось только «резолвится ли». Домен, оставшийся от прежнего
# сервера, эту проверку проходил: он резолвится прекрасно — в чужой адрес.
# Установка спокойно шла дальше и умирала минут через десять на выпуске
# сертификата, чужой ошибкой certbot, из которой причина не видна.
#
# Поймано при переезде на новый VPS 26.08.2026: оба домена ещё смотрели на
# старый сервер, который к тому моменту был мёртв.
#
# Свой адрес спрашиваем у внешнего сервиса, а не у ip route: за NAT маршрут
# показывает внутренний адрес, и проверка ругалась бы на исправный DNS. Не
# ответил никто — не отказываем: остаться без установки из-за недоступного
# ifconfig.me хуже, чем пропустить проверку, поэтому только предупреждаем.
MY_IP="$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null \
      || curl -fsS --max-time 8 https://ifconfig.me 2>/dev/null || true)"
for d in "$DOMAIN_PANEL" "$DOMAIN_REALITY"; do
    ip="$(dig +short "$d" | tail -1)"
    [[ -n "$ip" ]] || die "Домен $d не резолвится. Настрой DNS (A-запись на IP этого сервера) и повтори."
    if [[ -n "$MY_IP" && "$ip" != "$MY_IP" ]]; then
        die "Домен $d ведёт на ${ip}, а этот сервер — ${MY_IP}.
       Сертификат на него выпустить не выйдет, и установка сломалась бы позже,
       на certbot, без внятной причины.
       Поправь A-запись на ${MY_IP}, дождись обновления DNS и повтори."
    fi
    log "  $d -> $ip"
done
[[ -n "$MY_IP" ]] || warn "Не удалось узнать внешний адрес — сверка доменов пропущена."

busy="$(ss -tulnp 2>/dev/null | grep -E ":(${TELEMT_PORT}|${PANEL_PORT}|${TELEMT_MASK_PORT}) " || true)"
if [[ -n "$busy" ]]; then
    warn "Порты стека уже кем-то заняты:"
    echo "$busy"
    warn "Продолжаю, но при конфликте сверь вручную."
fi

if [[ "$MODE" == "addon" ]]; then
    [[ -d /etc/x-ui ]] || die "3x-ui-pro не установлена (/etc/x-ui не найден). Поставь панель через пункт меню 'Управление X-UI', затем повтори."
    systemctl is-active --quiet nginx || die "nginx не запущен — self-SNI маскировке нужен рабочий backend."
fi

apt-get -o DPkg::Lock::Timeout=300 update -qq

# ---------------------------------------------------------------------------
# ЭТАП 1 — 3x-ui-pro (только в режиме full)
# ---------------------------------------------------------------------------
if [[ "$MODE" == "full" ]]; then
    log "Этап 1: установка 3x-ui-pro"
    cd /root
    XUI_URL="https://raw.githubusercontent.com/mozaroc/3x-ui-pro/main/x-ui-latest.sh"
    # Старая 3x-ui требует и старого установщика. С 28030b3 (16.09.2026) автор
    # пишет пути подписок через UPDATE, а не INSERT: строки subPath и
    # subJsonPath заводит сама панель, но только с 3.8.0
    # (seedRandomSubscriptionPaths). На 3.7.0 и раньше их нет, UPDATE не
    # находит ни одной строки и молча ничего не меняет — панель раздаёт
    # подписки по умолчательному пути, а nginx ждёт их по случайному. Ошибки
    # не будет нигде, просто перестанут обновляться подписки у клиентов.
    # c8c1287 — последний коммит до этой правки.
    if [[ -n "${XUI_VERSION:-}" ]] \
       && [[ "$(printf '%s\n' "${XUI_VERSION#v}" 3.8.0 | sort -V | head -1)" != "3.8.0" ]]; then
        XUI_URL="https://raw.githubusercontent.com/mozaroc/3x-ui-pro/c8c1287/x-ui-latest.sh"
        log "  3x-ui ${XUI_VERSION} старше 3.8.0 — установщик 3x-ui-pro берём с c8c1287"
    fi
    wget -qO x-ui-latest.sh "$XUI_URL"
    [[ -s x-ui-latest.sh ]] || die "Установщик 3x-ui-pro скачался пустым."
    chmod +x x-ui-latest.sh

    fingerprint_upstream "$XUI_URL" x-ui-latest.sh

    # Снятие проверки CPU. Раньше её снимал только пункт меню «Установить
    # панель», а этот путь запускал тот же файл сырым — и установка всего стека
    # на хостере с эмулированным QEMU-процессором обрывалась здесь, на этапе 1,
    # чужой английской ошибкой. Проверяем фактом: молчаливый пропуск правки
    # означал бы падение через несколько минут работы.
    sed -i 's/^[[:space:]]*check_cpu[[:space:]]*$/: # проверка CPU снята VSM/' x-ui-latest.sh
    XUI_LEFT="$(grep -cE '^[[:space:]]*check_cpu([[:space:]]|$)' x-ui-latest.sh)" || XUI_LEFT=0
    if [[ "${XUI_LEFT:-0}" -ne 0 ]]; then
        warn "Проверка CPU снята не полностью (осталось ${XUI_LEFT}) — на QEMU-хостере установка оборвётся."
    fi

    # -auto_domain больше не передаём: автор снял его разбор в 18a2e01, а домены
    # мы и так задаём явно двумя строками ниже.
    # Массив, а не строка: пустая переменная в строке дала бы установщику
    # аргумент "" вместо ничего. Тот же класс ошибки, что уже ловили на
    # доменах сертификата.
    XUI_VER_ARG=()
    if [[ -n "${XUI_VERSION:-}" ]]; then
        XUI_VER_ARG=(-version "$XUI_VERSION")
        log "  версия 3x-ui задана явно: ${XUI_VERSION}"
    fi
    # ЛОВИМ УЧЁТНЫЕ ДАННЫЕ ПАНЕЛИ.
    #
    # Установщик 3x-ui-pro генерирует случайные логин и пароль и печатает их
    # ОДИН РАЗ, двумя строками в середине многоминутного вывода. Панель хранит
    # bcrypt-хэш, прочитать пароль обратно нельзя ничем. Дальше VSM показывал
    # адрес панели и молчал про вход — а владелец обнаруживал это через
    # несколько часов, когда панель понадобилась, и в прокрутке терминала уже
    # ничего не было.
    #
    # Классическая для этого проекта поломка: чужой софт сообщает важное один
    # раз и вскользь, а мы этого не подхватываем. Ровно то же было с секретным
    # путём панели MTProxyL.
    #
    # Пишем в файл с umask 077: пароль не должен полежать в /tmp доступным всем
    # даже секунду. Файл удаляем сразу после разбора.
    XUI_LOG="$(umask 077; mktemp /tmp/vsm-xui-install.XXXXXX.log)"
    bash x-ui-latest.sh \
        -install y \
        "${XUI_VER_ARG[@]}" \
        -subdomain "$DOMAIN_PANEL" \
        -reality_domain "$DOMAIN_REALITY" 2>&1 | tee "$XUI_LOG"

    # "|| ..." обязателен: при set -e неудачный grep уронил бы установку уже
    # после того, как панель встала. Отсутствие строк — не повод падать,
    # повод сказать об этом.
    XUI_ADMIN_USER="$(grep -m1 -E '^Username:' "$XUI_LOG" | awk '{print $2}')" || XUI_ADMIN_USER=""
    XUI_ADMIN_PASS="$(grep -m1 -E '^Password:' "$XUI_LOG" | awk '{print $2}')" || XUI_ADMIN_PASS=""
    rm -f "$XUI_LOG"

    if [[ -n "$XUI_ADMIN_USER" && -n "$XUI_ADMIN_PASS" ]]; then
        # Формат тот же, что у lib/config.sh (xui_credentials_save): %q, чтобы
        # значение пережило source, и права 600. Копия намеренная — установщики
        # стеков библиотек меню не подключают. Меняете здесь — проверьте там.
        mkdir -p /etc/vsm && chmod 700 /etc/vsm
        XUI_TMP="$(umask 077; mktemp /etc/vsm/.xui.XXXXXX)"
        {
            printf '# Создано VSM, не редактируй вручную.\n'
            printf 'XUI_ADMIN_USER=%q\n' "$XUI_ADMIN_USER"
            printf 'XUI_ADMIN_PASS=%q\n' "$XUI_ADMIN_PASS"
        } > "$XUI_TMP"
        chmod 600 "$XUI_TMP"
        mv -f "$XUI_TMP" /etc/vsm/xui.conf
        log "  логин и пароль панели 3x-ui сохранены (пункт «Учётные данные»)"
    else
        warn "не удалось выхватить логин и пароль 3x-ui из вывода установщика."
        warn "Найдите строки Username и Password выше и запишите их:"
        warn "  меню «Панель X-UI» → «Учётные данные»."
        warn "Панель хранит хэш — прочитать пароль обратно нельзя."
    fi
else
    log "Этап 1: пропущен (режим addon, панель уже установлена)"
fi

verify_or_die nginx -t
verify_or_die systemctl is-active --quiet nginx
verify_or_die systemctl is-active --quiet x-ui

# Возврат 3x-ui из суточной копии — переустановка на тех же доменах: прежние
# клиенты, ключи и пути, ссылки пользователей продолжают работать. Сразу после
# установки панели и ДО этапов telemt: nginx возвращается из копии целиком, а
# этапы ниже заново впишут в него маскировку и доступ по текущему конфигу.
# Отказ не роняет стек: скрипт откатывается к свежей установке.
XUI_RESTORED=0
if [[ "$MODE" == "full" && -n "${XUI_RESTORE_ARCHIVE:-}" ]]; then
    log "Этап 1: возвращаю 3x-ui из копии $(basename "$XUI_RESTORE_ARCHIVE")"
    if bash "$VSM_ROOT/tools/xui-restore.sh" "$XUI_RESTORE_ARCHIVE" --yes; then
        XUI_RESTORED=1
    else
        warn "3x-ui из копии не возвращена — панель осталась свежей установкой."
        warn "  Повторить после установки: меню X-UI → «Бэкап» → «Вернуть из копии VSM»."
    fi
    verify_or_die systemctl is-active --quiet x-ui
fi

# Шаблон настроек 3x-ui — только на свежую панель (режим full): в режиме
# addon панель уже доведена владельцем, и накладывать на неё что-либо без
# спроса нельзя. Отказ не роняет стек: инструмент сам возвращает базу из копии.
if [[ "$MODE" == "full" && "$XUI_RESTORED" == "0" && "${XUI_PROFILE_APPLY:-0}" == "1" ]] \
   && declare -F xui_profile_apply >/dev/null 2>&1; then
    log "Этап 1: накладываю шаблон настроек 3x-ui"
    xui_profile_apply "$DOMAIN_PANEL" "$DOMAIN_REALITY" "${XUI_PROFILE_NAME:-}" \
        || warn "шаблон 3x-ui не наложен — панель осталась свежей установкой"
    verify_or_die systemctl is-active --quiet x-ui
fi

# Подписка mihomo и кнопка XKeen — тоже только на свежую панель: на
# доведённой владельцем это его решение, включается пунктом меню X-UI.
if [[ "$MODE" == "full" && "${XUI_MIHOMO:-1}" == "1" ]] \
   && declare -F xui_mihomo_enable >/dev/null 2>&1; then
    log "Этап 1: включаю подписку mihomo для роутеров с XKeen"
    xui_mihomo_enable \
        || warn "подписка mihomo не включена — меню X-UI → «Роутер (XKeen)»"
    verify_or_die systemctl is-active --quiet x-ui
fi

# Ядро Xray — закреплённой версии: с ядром 3x-ui 3.11.0 (Xray 26.10.21) REALITY
# для mihomo не проходил (28.10.2026). Только на свежую панель: на доведённой
# владельцем ядро — его выбор. Отказ не роняет стек — ядро остаётся панельным.
if [[ "$MODE" == "full" && -n "${XRAY_PIN_VERSION-26.12.22}" && -f "$VSM_LIB/xray_pin.sh" ]]; then
    # shellcheck disable=SC1091
    . "$VSM_LIB/xray_pin.sh"
    log "Этап 1: ядро Xray ${XRAY_PIN_VERSION} вместо $(xray_pin_state)"
    xray_pin_apply \
        || warn "ядро Xray осталось $(xray_pin_state) — проверьте REALITY (docs/DECISIONS.md, 28.10.2026)"
    verify_or_die systemctl is-active --quiet x-ui
fi

PANEL_WEBPATH="$(/usr/local/x-ui/x-ui setting -show true 2>&1 | grep -oP 'webBasePath:\s*\K\S+' || true)"

# Приводим к виду /путь/ ПРЯМО ЗДЕСЬ, а не в местах вывода. Панель отдаёт путь
# и без крайних слэшей, а ниже к нему дописывается panel/: из "/abc" вышло бы
# склеенное "/abcpanel/" — адрес выглядит достоверно и ведёт в 404. Ту же
# нормализацию делает xui_panel_url в lib/common.sh.
#
# Полная форма if/fi, а не "[[ ... ]] && присваивание": под set -e ложное
# условие в таком виде возвращает 1 и роняет установщик молча — ровно тот
# класс дефекта, что уже дважды ловили в этом файле.
if [[ -n "$PANEL_WEBPATH" ]]; then
    if [[ "${PANEL_WEBPATH#/}" == "$PANEL_WEBPATH" ]]; then
        PANEL_WEBPATH="/$PANEL_WEBPATH"
    fi
    if [[ "${PANEL_WEBPATH%/}" == "$PANEL_WEBPATH" ]]; then
        PANEL_WEBPATH="$PANEL_WEBPATH/"
    fi
fi

# ---------------------------------------------------------------------------
# ЭТАП 2 — self-SNI vhost для telemt (БЕЗ proxy_protocol)
# ---------------------------------------------------------------------------
log "Этап 2: nginx vhost для self-SNI маскировки (127.0.0.1:${TELEMT_MASK_PORT})"

# nginx.conf обязан подключать conf.d — иначе наш файл не прочитается.
if ! grep -qE '^\s*include\s+/etc/nginx/conf\.d/\*\.conf;' /etc/nginx/nginx.conf; then
    warn "nginx.conf не подключает conf.d — добавляю include."
    sed -i '0,/^http\s*{/s//http {\n    include \/etc\/nginx\/conf.d\/*.conf;/' /etc/nginx/nginx.conf
fi

# Сборка, проверка и откат при неудаче — в lib/nginx_mask.sh. Откат тут не
# роскошь: битый файл в conf.d не даёт nginx стартовать вообще, и упасть,
# оставив его на диске, значит уронить панель при ближайшем рестарте.
nginx_mask_apply "$DOMAIN_PANEL" "$TELEMT_MASK_PORT" || \
    die "Не удалось установить vhost self-SNI маскировки (см. сообщение выше)."

# Та же гонка, что у telemt и панели ниже: systemctl reload возвращается по
# факту доставки сигнала, а слушателя на маскировочном порту nginx поднимает
# чуть позже. Проверка без ожидания успевала раньше и получала «соединение
# отклонено» — на установке с нуля это обрывало весь стек на этапе 2.
#
# Второе: curl тут в подстановке команды, а в файле set -e. Ненулевой код
# curl ронял скрипт РАНЬШЕ строки с die, поэтому обрыв выглядел как молчание —
# ни причины, ни этапа. Отсюда "|| true", как уже сделано для панели.
mask_responds() {
    local code
    code="$(curl -sk --max-time 5 --resolve "${DOMAIN_PANEL}:${TELEMT_MASK_PORT}:127.0.0.1" \
        "https://${DOMAIN_PANEL}:${TELEMT_MASK_PORT}/" -o /dev/null -w '%{http_code}' 2>/dev/null)" || return 1
    [[ "$code" == "200" ]]
}
if ! wait_until 30 mask_responds; then
    MASK_CODE="$(curl -sk --max-time 5 --resolve "${DOMAIN_PANEL}:${TELEMT_MASK_PORT}:127.0.0.1" \
        "https://${DOMAIN_PANEL}:${TELEMT_MASK_PORT}/" -o /dev/null -w '%{http_code}' 2>/dev/null)" || MASK_CODE=000
    die "self-SNI vhost вернул $MASK_CODE вместо 200 (ждали 30 с)."
fi
log "self-SNI vhost отвечает 200."

# ---------------------------------------------------------------------------
# ЭТАП 3 — telemt
# ---------------------------------------------------------------------------
log "Этап 3: установка telemt (порт ${TELEMT_PORT})"

# Скачиваем отдельным шагом, а не конвейером в sh.
#
# Установщик telemt берётся с ветки main и выполняется от root — то же, за что
# 3x-ui-pro получил отпечаток на этапе 1, и то же, чего этот путь до сих пор не
# делал. Причём путей запуска этого файла на сервере не один: MTProxyL дёргает
# ТОТ ЖЕ адрес из своего lib/detect.sh, и её панель тоже. Чужие пути VSM не
# контролирует — за результатом там следит реестр решений (позиция telemt_mask
# в lib/expectations.sh), — но свой обязан закрыть.
#
# Отдельный файл нужен и технически: посчитать sha256 у потока, уходящего в sh,
# нельзя.
TELEMT_URL="https://raw.githubusercontent.com/telemt/telemt/main/install.sh"
TELEMT_INSTALLER=/root/telemt-install.sh
curl -fsSL --max-time 60 "$TELEMT_URL" -o "$TELEMT_INSTALLER" \
    || die "Не удалось скачать установщик telemt."
[[ -s "$TELEMT_INSTALLER" ]] || die "Установщик telemt скачался пустым."
fingerprint_upstream "$TELEMT_URL" "$TELEMT_INSTALLER"

# ПРО СЕКРЕТ В СПИСКЕ ПРОЦЕССОВ. -s кладёт секрет прокси в argv, а argv виден
# любому пользователю системы через ps на всё время установки. Убрать это
# нельзя: установщик читает секрет ТОЛЬКО аргументом, окружение он не смотрит
# (проверено чтением его разбора). Сгенерировать секрет ему самому мы тоже не
# можем — при переустановке он обязан совпасть с прежним, иначе у всех клиентов
# разом перестанет работать подключение. Размен принят осознанно.
sh "$TELEMT_INSTALLER" -d "$DOMAIN_PANEL" -p "$TELEMT_PORT" -s "$TELEMT_SECRET" -l en
rm -f "$TELEMT_INSTALLER"

mkdir -p /etc/systemd/system/telemt.service.d
cat > /etc/systemd/system/telemt.service.d/nginx-dependency.conf << 'EOF'
[Unit]
After=network-online.target nginx.service
Requires=nginx.service
EOF

TOML=/etc/telemt/telemt.toml
[[ -f "$TOML" ]] || die "telemt не создал $TOML."

# Чиним то, что только что сломал чужой установщик.
#
# Он обновляет порт правилом /^[ \t]*port[ \t]*=/ без оглядки на секцию, то
# есть переписывает КАЖДУЮ строку «port =». При включённом WEB их две — у
# слушателя mtproxy и у слушателя web, — и обе получают один номер. Движок
# умирает с «Address already in use» сразу после нашего же перезапуска.
#
# Повторный запуск установщика — не редкость: это и переустановка стека, и
# обновление, и MTProxyL с её панелью, которые дёргают тот же файл по тому
# же адресу. Разбор — в шапке web_listener_port_repair.
if declare -F web_listener_port_repair >/dev/null 2>&1; then
    if web_listener_port_repair "$TOML"; then :; else
        warn "не удалось выправить порт WEB-слушателя в $TOML — проверьте вручную"
    fi
fi

toml_set_in_section "$TOML" censorship mask true
toml_set_in_section "$TOML" censorship mask_host '"127.0.0.1"'
toml_set_in_section "$TOML" censorship mask_port "$TELEMT_MASK_PORT"
# Чужое имя — «unrecognized name», как у nginx на 443 и у маски без имени.
# Умолчание telemt (drop) закрывает соединение молча, и порт 8444 отличался
# от 443 того же адреса за одно рукопожатие (11.10.2026).
toml_set_in_section "$TOML" censorship unknown_sni_action '"reject_handshake"'

# Экспортёр Prometheus. Движок умеет его в любой сборке, но по умолчанию не
# поднимает, и слушает СВОЙ порт, а не порт API — из-за этого его однажды
# сочли отсутствующим вовсе (разбор в bots/telemt/handlers/metrics.py).
# Только петля и белый список: наружу счётчики не выносим. 9090 совпадает с
# умолчанием PROMETHEUS_METRICS_URL у бота, чтобы экран /metrics заработал
# сразу. Ключи не горячие — применяются перезапуском ниже.
toml_set_in_section "$TOML" server metrics_listen '"127.0.0.1:9090"'
toml_set_in_section "$TOML" server metrics_whitelist '["127.0.0.1/32"]'

# Лента событий и сводка соединений (/v1/runtime/events/recent,
# /v1/runtime/connections/summary). Без них раздел «События» telemt_panel
# пишет «функция недоступна на этом сервере». Стоит дёшево: кольцевой буфер
# на 256 событий и кэш сводки на секунду, всё за API на петле. Через API
# ключ не включить — секцию [server.api] движок себе править не даёт, и
# горячей перезагрузки у неё нет: применяется перезапуском ниже.
toml_set_in_section "$TOML" server.api runtime_edge_enabled true

# ПРАВО ЧИТАТЬ КОНФИГ ПРОВЕРЯЕМ ФАКТОМ, А НЕ ПО ВИДУ ПРАВ.
#
# Служба работает от непривилегированного пользователя (User=telemt) и читает
# свой конфиг по группе: чужой установщик кладёт его как root:telemt 640.
#
# Но так он делает ТОЛЬКО при создании. Ветка «Config already exists. Updating
# parameters...» переписывает содержимое и прав не трогает вовсе — проверено
# чтением его stage 7 23.09.2026. Значит однажды испорченный конфиг останется
# испорченным через любое число переустановок, а движок будет падать с
# «Config error: Permission denied» при полностью исправном всём остальном.
#
# Испортить его могли мы сами: до ee85f14 наша правка теряла владельца и права.
# Установки, прошедшие через ту версию, чинить некому — поэтому чиним здесь.
#
# Не гадаем, какими права ДОЛЖНЫ быть: спрашиваем у systemd, от кого служба, и
# проверяем чтением от этого пользователя. Восстанавливаем минимально — чтение
# по группе, как делает сам установщик.
telemt_conf_readable() {
    local file="$1" as="$2"
    runuser -u "$as" -- test -r "$file" 2>/dev/null
}

TELEMT_USER="$(systemctl show -p User --value telemt 2>/dev/null || true)"
if [[ -n "$TELEMT_USER" && "$TELEMT_USER" != "root" ]] && command -v runuser >/dev/null 2>&1; then
    if ! telemt_conf_readable "$TOML" "$TELEMT_USER"; then
        warn "служба telemt не может прочитать свой конфиг — восстанавливаю доступ"
        TELEMT_GROUP="$(systemctl show -p Group --value telemt 2>/dev/null || true)"
        TELEMT_GROUP="${TELEMT_GROUP:-$(id -gn "$TELEMT_USER" 2>/dev/null || echo "$TELEMT_USER")}"
        chown "root:${TELEMT_GROUP}" "$TOML" 2>/dev/null || true
        chmod 640 "$TOML" 2>/dev/null || true
        telemt_conf_readable "$TOML" "$TELEMT_USER" \
            || die "telemt всё ещё не читает ${TOML} от пользователя ${TELEMT_USER}. Проверь: ls -l ${TOML}"
        log "  доступ восстановлен: root:${TELEMT_GROUP} 640"
    fi
fi

systemctl daemon-reload
systemctl restart telemt

# НАЗЫВАЕМ ПРИЧИНУ, А НЕ ТОЛЬКО ФАКТ ОТКАЗА.
#
# Прежде здесь стоял verify_or_die, и он честно сообщал «проверка не прошла:
# systemctl is-active --quiet telemt». По этой строке нельзя отличить
# сломанный конфиг от занятого порта, недостающей библиотеки и отозванного
# секрета — а движок в журнале говорит причину прямым текстом. Дорога от
# «telemt не встал» до «Permission denied» заняла полчаса ровно потому, что
# установщик её не показал.
if ! systemctl is-active --quiet telemt; then
    warn "движок telemt не запустился. Вот что он сказал:"
    journalctl -u telemt -n 20 --no-pager 2>&1 | sed 's/^/      /' >&2
    die "telemt не поднялся (причина выше). Полный журнал: journalctl -u telemt -n 50"
fi

command -v ufw >/dev/null 2>&1 && ufw allow "${TELEMT_PORT}/tcp" >/dev/null 2>&1 || true

# Ждём готовности, а не спим фиксированно: systemd считает юнит активным сразу,
# а telemt после этого ещё поднимает пул middle-proxy — на живом сервере это
# заняло дольше двух секунд, и установка падала на Этапе 3 при полностью
# исправном сервисе, так и не добравшись до telemt_panel.
log "жду готовности telemt..."
if ! wait_until 30 curl -sf "http://127.0.0.1:9091/v1/users" -o /dev/null; then
    # Та же причина, что и у проверки выше: «API не отвечает» — это следствие.
    # Движок к этому моменту уже успел сказать, почему, и молчать об этом
    # значит отправлять человека искать то, что у нас под рукой.
    warn "API не поднялось. Вот что сказал движок:"
    journalctl -u telemt -n 20 --no-pager 2>&1 | sed 's/^/      /' >&2
    die "API telemt (127.0.0.1:9091) не отвечает 30 секунд (причина выше)."
fi

# Присваивание с "|| echo 000" внутри подстановки склеивало вывод curl с эхом и
# давало "000000" вместо кода ответа. Код перезаписываем целиком.
E2E="$(curl -sk --max-time 10 "https://127.0.0.1:${TELEMT_PORT}/" -o /dev/null -w '%{http_code}')" || E2E=000
if [[ "$E2E" == "200" ]]; then
    log "Сквозной self-SNI тест через telemt: 200."
else
    warn "Сквозной self-SNI тест вернул $E2E вместо 200 — маскировка может не работать."
    warn "Проверь вручную: curl -skv https://127.0.0.1:${TELEMT_PORT}/ и journalctl -u telemt -n 50"
fi

log "telemt установлен и проверен."

# ---------------------------------------------------------------------------
# ЭТАПЫ 4 и 5 — telemt_panel и доступ к ней через 443
# ---------------------------------------------------------------------------
log "Этап 4: установка telemt_panel (порт ${PANEL_PORT})"

# Владелец мог отказаться от панели ещё при вводе параметров. Ставить её тому,
# кто ею не пользуется, значит завести системного пользователя, пятнадцать
# строк NOPASSWD и секретный префикс в nginx — и всё это ради страницы, куда
# никто не зайдёт.
if [[ "${INSTALL_PANEL:-1}" -eq 0 ]]; then
    log "  панель не ставится по вашему выбору — telemt и маскировка от неё не зависят"
    SKIP_PANEL=1
fi

# Страж одной панели. Спрашиваем ДО скачивания установщика: развёртывание
# стека доходит сюда после установки 3x-ui-pro, telemt и настройки nginx, и
# упереться в вопрос на четвёртом этапе неприятно — но гораздо хуже молча
# поставить вторую админку рядом с уже работающей.
#
# Отказ здесь НЕ роняет стек: telemt и маскировка уже подняты и работают,
# без панели они полностью функциональны. Поэтому предупреждаем и идём дальше,
# а не die.
if [[ "${SKIP_PANEL:-0}" -eq 0 ]] && declare -F panel_ensure_exclusive >/dev/null 2>&1; then
    if ! panel_ensure_exclusive telemt; then
        warn "telemt_panel не устанавливается — оставлена прежняя панель."
        warn "Сам telemt и маскировка работают: панель им не нужна."
        SKIP_PANEL=1
    fi
fi

# Этапы 4 и 5 пропускаются целиком, если владелец отказался удалять уже стоящую
# панель. Пропускается и подключение к nginx: блок, ведущий на непоставленную
# панель, отдавал бы ошибку шлюза по секретному адресу — то есть подтверждал бы,
# что там что-то есть.
#
# Сама установка живёт в lib/panel_install.sh: те же семьдесят строк нужны меню,
# чтобы панель можно было поставить отдельно от стека. Держать здесь вторую
# копию нельзя — ровно так разошлись две копии wait_for_apt.
if [[ "${SKIP_PANEL:-0}" -eq 0 ]]; then
    panel_install_telemt \
        "$PANEL_ADMIN_USER" "$PANEL_ADMIN_PASS" "$PANEL_PORT" \
        "$DOMAIN_PANEL" "$DOMAIN_REALITY" "$PANEL_PREFIX" \
        || die "установка telemt_panel не удалась (причина выше)."
fi

# ---------------------------------------------------------------------------
# ЭТАП 6 — WEB Proxy
# ---------------------------------------------------------------------------
# MTProto внутри обычного HTTPS или WebSocket. Ставится ПОСЛЕ маски и панели:
# блок врезается в тот же vhost домена, что и доступ к панели, и порядок здесь
# тот же, что у остальных блоков.
#
# ПОРЯДОК ВНУТРИ ЭТАПА ВАЖЕН: сначала движок, потом nginx. Наоборот nginx
# начал бы проксировать на мёртвый порт, и корень домена отдавал бы СНАРУЖИ
# 502 — то есть маскировочный сайт перестал бы быть похож на сайт.
#
# НЕ ФАТАЛЬНО. Не получилось — стек остаётся рабочим без WEB, и об этом
# говорится вслух. Ронять из-за него уже поднятый прокси незачем: FakeTLS
# работает и без WEB, а вернуть WEB можно пунктом меню в любой момент.
if [[ "${INSTALL_WEB:-1}" -eq 1 ]]; then
    log "Этап 6: WEB Proxy на домене ${DOMAIN_PANEL}"
    if web_toml_enable "$DOMAIN_PANEL"; then
        if web_engine_restart_verified "$DOMAIN_PANEL" "$TELEMT_PORT"; then
            if web_nginx_apply "$DOMAIN_PANEL"; then
                log "WEB Proxy включён — ссылки tg://webproxy в меню стека"
            else
                warn "WEB Proxy: блок nginx не применился, стек работает без WEB"
            fi
        else
            # Называем причину. Эта ветка однажды уже соврала: проверка
            # сертификата сравнивала текст subject, формат которого зависит от
            # версии OpenSSL, и на Ubuntu 24.04 отказывала всегда. Сообщение
            # при этом обвиняло движок, который поднимался прекрасно, и искать
            # было негде. Хвост журнала стоит двух строк кода.
            warn "WEB Proxy: движок не поднялся с новым конфигом — откатываю"
            warn "  что сказал движок:"
            journalctl -u telemt -n 15 --no-pager 2>&1 | sed 's/^/      /' >&2
            mv -f "${WEB_TOML}.vsm-before-web" "$WEB_TOML" 2>/dev/null || true
            systemctl restart telemt >/dev/null 2>&1 || true
        fi
    else
        warn "WEB Proxy: не смог включить в конфиге движка, стек работает без WEB"
    fi
fi

# ---------------------------------------------------------------------------
# ЭТАП 7 — автопродление сертификата
# ---------------------------------------------------------------------------
# Сертификат к этому моменту уже выпущен (этап 1) и nginx настроен. Способ
# выпуска — standalone, он же запоминается для продления, а при продлении порт
# 80 занят работающим nginx, и попытка падает молча. Разбор — в шапке
# lib/cert_renew.sh.
#
# НЕ ФАТАЛЬНО: сертификат действует 90 дней, и стек без этой настройки
# работает. Но молчать нельзя — цена в том, что через два месяца разом
# отвалится всё, что стоит за nginx.
if declare -F cert_renew_apply >/dev/null 2>&1; then
    log "Этап 7: автопродление сертификата"
    if cert_renew_apply; then
        log "Продление переведено на webroot, nginx гасить больше не нужно"
    else
        warn "Автопродление настроить не удалось — проверьте: certbot renew --dry-run"
    fi
fi

# ---------------------------------------------------------------------------
# ЭТАП 8 — защита 3x-ui-pro от чужих глаз
# ---------------------------------------------------------------------------
# Последним: возврат снимка 3x-ui и блоки панелей уже легли в nginx. Пересылка
# по номеру порта — только своим соединениям, чужое имя на 443 не видит
# сертификата, панель на петле, HSTS. Разбор — lib/xui_harden.sh. В режиме addon
# тоже: 3x-ui-pro мог поставить кто угодно раньше, а дыры те же.
#
# НЕ ФАТАЛЬНО: стек работает и без этого, а сверка реестра попробует снова.
if [[ -f "$VSM_LIB/xui_harden.sh" ]]; then
    # shellcheck disable=SC1091
    . "$VSM_LIB/xui_harden.sh"
    if [[ -r "$XH_INCLUDES" || -r "$XH_STREAM" ]]; then
        log "Этап 8: защита 3x-ui-pro (пересылка по порту, чужой SNI, панель на петле, HSTS)"
        if xui_harden_apply; then
            log "Пересылка: $(xui_fwd_state); чужой SNI: $(xui_sni_state); $(xui_listen_state); HSTS: $(xui_hsts_state)"
        else
            warn "Защита 3x-ui-pro применилась не целиком — проверьте: bash $VSM_ROOT/checks/drift.sh"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# ЭТАП 9 — свой сайт-заглушка
# ---------------------------------------------------------------------------
# Шаблон 3x-ui-pro — один из десяти общих для всех установок. Сайт собирается
# из домена панели, который записан ниже в $STACK_CONF, — поэтому домен
# передаём явно. Прежняя страница уходит в копию. НЕ ФАТАЛЬНО: без него
# работает всё, просто страница общая.
if [[ -f "$VSM_LIB/stub_site.sh" ]]; then
    # shellcheck disable=SC1091
    . "$VSM_LIB/stub_site.sh"
    log "Этап 9: свой сайт-заглушка вместо шаблона 3x-ui-pro"
    STUB_DOMAIN="$DOMAIN_PANEL"
    if stub_site_apply; then
        log "Сайт: $(stub_site_name)"
    else
        warn "Сайт-заглушка не поставлен — его можно поставить пунктом X-UI «Сайт-заглушка»"
    fi
fi

# ---------------------------------------------------------------------------
# СОХРАНЕНИЕ СОСТОЯНИЯ
# ---------------------------------------------------------------------------
# printf %q — значения переживают повторный source без риска инъекции.
{
    echo "# Создано stacks/telemt.sh, не редактируй вручную."
    printf 'DOMAIN_PANEL=%q\n'     "$DOMAIN_PANEL"
    printf 'DOMAIN_REALITY=%q\n'   "$DOMAIN_REALITY"
    printf 'TELEMT_PORT=%q\n'      "$TELEMT_PORT"
    printf 'TELEMT_MASK_PORT=%q\n' "$TELEMT_MASK_PORT"
    # Порт и префикс панели — только если она действительно поставлена.
    #
    # Иначе шапка меню показывала бы адрес, которого нет: telemt_panel_url в
    # lib/config.sh собирает ссылку именно из этих двух значений и о том, что
    # панели нет, не знает. Строка выглядела бы достоверной и вела в никуда.
    if [[ "${SKIP_PANEL:-0}" -eq 0 ]]; then
        printf 'PANEL_PORT=%q\n'   "$PANEL_PORT"
        printf 'PANEL_PREFIX=%q\n' "$PANEL_PREFIX"
    fi
    printf 'TELEMT_SECRET=%q\n'    "$TELEMT_SECRET"
    printf 'PANEL_ADMIN_USER=%q\n' "$PANEL_ADMIN_USER"
    printf 'PANEL_ADMIN_PASS=%q\n' "$PANEL_ADMIN_PASS"
} > "$STACK_CONF"
chmod 600 "$STACK_CONF"

{
    echo "Стек telemt — учётные данные (создано $(date '+%Y-%m-%d %H:%M:%S'))"
    # Адрес в длинной форме, с panel/ на конце: это и есть форма входа, и ровно
    # так его собирает xui_panel_url для шапок меню. Короткая форма работала,
    # но расходилась с шапками, и было не понять, какая из двух правильная.
    echo "Панель 3x-ui-pro:   https://${DOMAIN_PANEL}${PANEL_WEBPATH:-/}panel/"
    # Учётки панели — сюда же. Раньше в этом файле был только её адрес, и
    # человек, открывший «учётные данные стека», получал ссылку без входа.
    if [[ -n "${XUI_ADMIN_USER:-}" && -n "${XUI_ADMIN_PASS:-}" ]]; then
        echo "3x-ui логин:        ${XUI_ADMIN_USER}"
        echo "3x-ui пароль:       ${XUI_ADMIN_PASS}"
    fi
    echo "telemt порт:        ${TELEMT_PORT}"
    echo "telemt secret:      ${TELEMT_SECRET}"
    # Панель могла не ставиться: владелец отказался при вводе параметров или
    # оставил чужую. Писать её адрес и пароль в файл учётных данных в таком
    # случае значит выдать рабочие на вид реквизиты от несуществующей службы —
    # тот же дефект, что чинили на экране доступов.
    if [[ "${SKIP_PANEL:-0}" -eq 0 ]]; then
        echo "telemt_panel:       https://${DOMAIN_PANEL}/${PANEL_PREFIX}/"
        echo "telemt_panel логин: ${PANEL_ADMIN_USER}"
        echo "telemt_panel пароль: ${PANEL_ADMIN_PASS}"
    fi
} > "$STACK_CREDS"
chmod 600 "$STACK_CREDS"

cat << SUMMARY

════════════════════════════════════════════════════════════════
УСТАНОВКА ЗАВЕРШЕНА (режим: ${MODE})

  Домен панели:        ${DOMAIN_PANEL}
  REALITY SNI-ключ:    ${DOMAIN_REALITY}
  telemt порт:         ${TELEMT_PORT}  (self-SNI цель: ${DOMAIN_PANEL})
  Веб-панель:          порт ${PANEL_PORT} только на 127.0.0.1, наружу не открыт

  АДРЕСА, ЛОГИНЫ, ПАРОЛИ И СЕКРЕТ ЗДЕСЬ НЕ ПЕЧАТАЮТСЯ.
  Они сохранены в ${STACK_CREDS} (права 600).
  Посмотреть: меню стека telemt, пункт "Учётные данные".

  Секретный путь к панели — такой же секрет, как пароль: кто его знает,
  тот видит форму входа. Вывод этой установки уходит в журнал сеанса,
  в скриншоты и в пересланный текст, поэтому пути здесь нет.

ДАЛЬШЕ:
  • SYN FIX (MEKO) — отдельный пункт меню.
  • Постквантовый TLS — пункт "Пересборка nginx с OpenSSL 3.5".
  • После любого патча/переустановки 3x-ui-pro прогони пункт
    "Статус и диагностика" — он проверит, жива ли маскировка.
════════════════════════════════════════════════════════════════
SUMMARY
