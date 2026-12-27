#!/bin/bash

# ======================================================================
# ОДНА ВЕБ-ПАНЕЛЬ НА СЕРВЕР
#
# У VSM их две на выбор, и обе делают одно: telemt_panel (ставит сам VSM) и
# MTProxyL-Panel (ставит чужой скрипт автора MTProxyL). Раньше они спокойно
# уживались рядом, и это было не решением, а недосмотром.
#
# ЧЕМ ПЛОХИ ДВЕ. Не ресурсами — вместе они едят мегабайт. Плохо то, что каждая
# панель это веб-админка с формой входа: две вместо одной означают вдвое больше
# того, что можно взломать, вдвое больше того, что надо обновлять, и два
# секретных префикса, потеря любого из которых открывает вход. За MTProxyL-Panel
# следят четыре позиции реестра решений; заводить такой же присмотр за второй
# ради того же самого — работа без выигрыша.
#
# ПОЧЕМУ ПОРТЫ РАЗНЫЕ, А НЕ ОДИН. Обе слушают только петлю, снаружи их портов
# не видно, и «унифицировать» тут нечего. А одинаковый порт сделал бы замену
# невозможной: при переходе хочется поднять новую и убедиться, что она
# работает, ДО удаления старой. Вдобавок конфликт вылез бы как «address already
# in use» из глубины чужого установщика — ровно тот невнятный отказ, которого
# мы избегаем везде. Исключительность должна быть явным правилом, а не побочным
# эффектом совпадения портов: сменит автор порт — и защита исчезнет молча.
# ======================================================================

TELEMT_PANEL_UNIT="${TELEMT_PANEL_UNIT:-/etc/systemd/system/telemt-panel.service}"
# Пути переопределяются только ради тестов на временном каталоге.
TELEMT_PANEL_BIN="${TELEMT_PANEL_BIN:-/usr/local/bin/telemt-panel}"
MTPL_PANEL_UNIT="${MTPL_PANEL_UNIT:-/etc/systemd/system/mtproxyl-panel.service}"
# Установщик MTProxyL-Panel 1.5.3+ кладёт сюда url_base, логин и пароль (0600).
MTPL_PANEL_ADMIN_FILE="${MTPL_PANEL_ADMIN_FILE:-/root/.mtproxyl-panel-admin.json}"

# Права root, выданные панелям их установщиками. Снимаются вместе с панелью:
# учётная запись остаётся в системе и после удаления, а права при ней — это
# работающая возможность без всякой панели.
TELEMT_PANEL_SUDOERS="${TELEMT_PANEL_SUDOERS:-/etc/sudoers.d/telemt-panel}"
# С 1.0.0-rc.3 права панели — не cp/mv от root, а один помощник автора со
# своей политикой (`install.sh repair-privileges`, 11.10.2026). sudoers
# разрешает только его; сам он без sudoers ничего не может, но снимать его
# надо вместе с панелью — иначе после удаления остаётся root-бинарь и политика
# с путями к уже несуществующим файлам.
TELEMT_PANEL_HELPER="${TELEMT_PANEL_HELPER:-/usr/local/libexec/telemt-panel-privileged}"
TELEMT_PANEL_POLICY_DIR="${TELEMT_PANEL_POLICY_DIR:-/etc/telemt-panel-privileged}"
# Все файлы прав, которые разные версии панели клали за собой. Третий,
# mtproxyl-panel-engine, её обновлятор добавил позже (замечен 09.09.2026), а в
# этот список он не попал — и пережил снятие панели на стенде 23.09.2026: шесть
# правил NOPASSWD у живого пользователя mtproxyl-panel, который к тому же
# состоит в группе telemt, то есть читает конфиг с секретами прокси.
MTPL_PANEL_SUDOERS_FILES=(/etc/sudoers.d/mtproxyl-panel
                          /etc/sudoers.d/mtproxyl-panel-mtproxyl
                          /etc/sudoers.d/mtproxyl-panel-engine)

# ЧТО ОСТАЛОСЬ ОТ ПОДДЕРЖКИ MTProxyL-Panel — И ПОЧЕМУ ИМЕННО ЭТО.
#
# VSM её больше не ставит и не настраивает: решение владельца 23.09.2026,
# разбор в docs/DECISIONS.md. Ушла вся библиотека lib/nginx_mtpl_proxy.sh,
# выбор панели в меню, смена её префикса и шесть позиций реестра.
#
# Осталось РОВНО столько, чтобы с неё можно было уйти: признаки «она здесь» и
# снятие. Установки, где она стоит, существуют — на них нельзя просто перестать
# смотреть: панель продолжала бы слушать, держать права root и отвечать по
# своему адресу, а VSM делал бы вид, что её нет. Маркеры блока nginx нужны по
# той же причине — без них снятие оставило бы в чужом vhost проксирование на
# мёртвый порт, то есть ошибку шлюза по секретному адресу.
MTPL_PROXY_BEGIN="# >>> VSM MTProxyL-Panel proxy — не редактируй вручную"
MTPL_PROXY_END="# <<< VSM MTProxyL-Panel proxy"

# Снятие блока, без парной вставки: вставлять больше нечего.
# panel_proxy_remove приходит из lib/nginx_panel_proxy.sh.
mtpl_proxy_remove() {
    command -v panel_proxy_remove >/dev/null 2>&1 || return 0
    panel_proxy_remove "$1" "$MTPL_PROXY_BEGIN" "$MTPL_PROXY_END"
}

# ДВА РАЗНЫХ ВОПРОСА, КОТОРЫЕ РАНЬШЕ БЫЛИ ОДНИМ.
#
# Здесь стоял единственный признак «юнит ИЛИ бинарь» с пояснением, что цель
# вопроса — «есть ли тут вторая панель», и половина панели тоже считается. Для
# правила исключительности это верно. Но тот же признак спрашивали экраны меню
# и реестр, а им нужен другой ответ: работает ли служба.
#
# Разошлось это на приёмке 27.08.2026. Установщик MTProxyL-Panel на Ubuntu
# 26.04 положил бинарь и конфиг и упал на генерации sudoers — sudo-rs не
# принимает wildcard в аргументах команд. Юнита нет, служба не запущена, а VSM
# называл панель в меню по имени, печатал её логин и требовал от неё настроек в
# реестре. Полуустановленная панель была неотличима от рабочей.
#
# Теперь вопросов два, и каждый зовут по имени:
#   _present   — файлы панели есть. Для исключительности и уборки.
#   _installed — есть юнит, то есть служба. Для экранов, статуса и реестра.
# Бинарь без юнита — не служба, а файл.
panel_telemt_present() {
    [ -f "$TELEMT_PANEL_UNIT" ] || [ -x "$TELEMT_PANEL_BIN" ]
}
panel_mtproxyl_present() {
    [ -f "$MTPL_PANEL_UNIT" ] || [ -x /usr/local/bin/mtproxyl-panel ]
}
panel_telemt_installed() {
    [ -f "$TELEMT_PANEL_UNIT" ]
}
panel_mtproxyl_installed() {
    [ -f "$MTPL_PANEL_UNIT" ]
}

# Следы панели без юнита: недоустановка или недоудаление.
#
# Не служба, но и не пустое место: файлы лежат, конфиг с хэшем пароля лежит, а
# сказать о них было некому. Меню предлагает их убрать, страж исключительности
# убирает сам — новой панели они всё равно мешают.
panel_telemt_leftovers() {
    panel_telemt_installed && return 1
    [ -e /usr/local/bin/telemt-panel ] || [ -e /etc/telemt-panel ]
}
panel_mtproxyl_leftovers() {
    panel_mtproxyl_installed && return 1
    [ -e /usr/local/bin/mtproxyl-panel ] || [ -e /etc/mtproxyl-panel ]
}

# vhost домена панели — в него вписаны блоки обеих панелей.
#
# Пустая строка, если домен не известен или nginx не настроен: тогда снимать
# нечего, и это не ошибка.
_panel_vhost() {
    local conf="${VSM_TELEMT_CONF:-/etc/vsm/telemt.conf}" domain
    [ -r "$conf" ] || return 0
    domain="$(grep -m1 -oP '^DOMAIN_PANEL=\K.*' "$conf" 2>/dev/null | tr -d "\"'")"
    [ -n "$domain" ] || return 0
    command -v nginx_mask_panel_vhost >/dev/null 2>&1 || return 0
    nginx_mask_panel_vhost "$domain" 2>/dev/null
}

# Снимает блок nginx и ПРОВЕРЯЕТ, что он действительно исчез.
#
# Первая версия звала panel_proxy_remove вообще без аргументов. А та принимает
# путь к vhost первым параметром, на пустом делает `[ -f "" ]`, не проходит и
# возвращает НОЛЬ. То есть блок оставался на месте, а удаление рапортовало об
# успехе — и 443 продолжал проксировать на мёртвый порт, отдавая по секретному
# адресу ошибку шлюза, то есть подтверждая, что там что-то было.
#
# Аргументы: имя функции снятия, маркер начала блока для проверки.
_panel_strip_nginx() {
    local remover="$1" marker="$2" vhost
    vhost="$(_panel_vhost)"
    [ -n "$vhost" ] && [ -f "$vhost" ] || return 0
    command -v "$remover" >/dev/null 2>&1 || return 0
    "$remover" "$vhost" >/dev/null 2>&1
    if grep -qF "$marker" "$vhost" 2>/dev/null; then
        echo "  ! блок nginx снять не удалось — уберите вручную из $vhost" >&2
        return 1
    fi
    return 0
}

panel_human_name() {
    case "$1" in
        telemt)   printf 'telemt_panel' ;;
        mtproxyl) printf 'MTProxyL-Panel' ;;
    esac
}

# Имя ТОЙ панели, что стоит на сервере.
#
# Определение живёт здесь, а не в меню, потому что экранов, называющих панель,
# стало два: шапка стека telemt и «Доступы и домены» в главном меню. Пока
# определение было одно на одно меню, второй экран просто не знал про
# MTProxyL-Panel и объявлял её отсутствующей. Разъехавшись, два таких
# определения начинают называть одну и ту же установку по-разному — а имя
# панели не украшение: команды управления, файл с паролем и способ вернуть
# доступ у двух панелей разные.
#
# Печатаем ту, что установлена, а не обе: вторая на сервере запрещена решением
# проекта, и строка про её отсутствие не сообщала бы ничего.
panel_installed_name() {
    if panel_telemt_installed; then
        panel_human_name telemt
    elif panel_mtproxyl_installed; then
        panel_human_name mtproxyl
    else
        printf 'Веб-панель'
    fi
}

# ----------------------------------------------------------------------
# Учётные данные MTProxyL-Panel (1.5.3+)
#
# Установщик 1.5.3 сохраняет готовый адрес, логин и пароль в
# /root/.mtproxyl-panel-admin.json (права 600). Раньше VSM знал о панели только
# по её unit-файлу и отправлял читать чужой config.toml; теперь источник —
# этот файл, но читаем по одному полю: печатать JSON целиком нельзя, в нём
# пароль. Ошибки разбора молчат: экран сам покажет подсказку.
# ----------------------------------------------------------------------
mtpl_panel_cred() {
    local key="$1" file="${MTPL_PANEL_ADMIN_FILE:-/root/.mtproxyl-panel-admin.json}"
    case "$key" in
        url_base|username|password) ;;
        *) return 1 ;;
    esac
    [ -r "$file" ] || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    python3 - "$file" "$key" 2>/dev/null <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as f:
        value = json.load(f).get(sys.argv[2])
except Exception:
    raise SystemExit(1)
if not isinstance(value, str) or not value:
    raise SystemExit(1)
sys.stdout.write(value)
PY
}

# Общий вывод для экранов «Доступы и домены» и «Учётные данные стека».
# Пароль скрыт, пока reveal не равен 1; при отсутствии данных возвращает 1,
# чтобы вызывающий экран оставил прежнюю подсказку.
mtpl_panel_show_credentials() {
    local reveal="${1:-0}" width="${2:-17}" m_url m_user m_pass
    m_url=$(mtpl_panel_cred url_base) || return 1
    m_user=$(mtpl_panel_cred username) || return 1
    m_pass=$(mtpl_panel_cred password) || return 1
    if [ -z "$m_url" ] || [ -z "$m_user" ] || [ -z "$m_pass" ]; then
        return 1
    fi
    ui_kv '🌐  Адрес' "$(_addr_clean "$m_url")" "$width"
    printf "   %b%s%b%b%s%b\n" "$C_NAME" "$(ui_pad '👤  Логин' "$width")" "$NC" \
        "$C_SECRET" "$(_secret_clean "$m_user")" "$NC"
    if [ "$reveal" -eq 1 ]; then
        printf "   %b%s%b%b%s%b\n" "$C_NAME" "$(ui_pad '🔑  Пароль' "$width")" "$NC" \
            "$C_SECRET" "$(_secret_clean "$m_pass")" "$NC"
    else
        ui_kv '🔑  Пароль' 'скрыт, показать — P' "$width"
    fi
    return 0
}

# ----------------------------------------------------------------------
# Удаление telemt_panel — нашей собственной.
# ----------------------------------------------------------------------
panel_remove_telemt() {
    systemctl disable --now telemt-panel >/dev/null 2>&1
    rm -f "$TELEMT_PANEL_UNIT"
    systemctl daemon-reload >/dev/null 2>&1
    rm -f "$TELEMT_PANEL_BIN"
    rm -rf /etc/telemt-panel
    # Рабочий каталог панели. Оставался лежать после удаления: внутри staging,
    # куда панель клала копии своего бинаря и бинаря telemt перед обновлением.
    # Конфиг с учётными данными мы удаляем строкой выше, так что беречь здесь
    # нечего — а каталог с правами чужого пользователя переживал панель.
    rm -rf /var/lib/telemt-panel
    # Блок nginx снимаем обязательно: без него 443 продолжал бы проксировать на
    # мёртвый порт, и по секретному адресу открывалась бы ошибка шлюза —
    # то есть подтверждение, что там что-то было.
    _panel_strip_nginx panel_proxy_remove "${PANEL_PROXY_BEGIN:-# >>> VSM telemt_panel}"
    # Права снимаем обязательно и последними.
    #
    # Прогон удаления на стенде оставил их лежать: панели нет, её бинаря нет,
    # а пользователь telemt-panel есть, и 19 строк NOPASSWD при нём работают.
    # Среди них `tee /etc/telemt/telemt.toml` — запись в конфиг прокси от root
    # — и подмена самого /bin/telemt через cp с mv. Пользователя не трогаем:
    # его завёл чужой установщик, и удаление учётной записи — не наше дело.
    # А вот права без панели не нужны никому.
    rm -f "$TELEMT_PANEL_SUDOERS"
    # Помощник и политика 1.0.0-rc.3 — после sudoers: без правила sudo они
    # уже ничего не дают, и порядок не оставляет окна с правом на пустоту.
    rm -f "$TELEMT_PANEL_HELPER"
    rm -rf "${TELEMT_PANEL_POLICY_DIR:?}"
    return 0
}

# ----------------------------------------------------------------------
# Удаление MTProxyL-Panel — ЧУЖОЙ.
#
# Зовём деинсталлятор автора, а не сносим файлы сами: он знает про свои
# каталоги, службы и правила больше, чем мы, и его удаление останется верным
# после его же обновлений. Ручной путь оставлен только на случай, когда
# библиотеки автора на месте нет.
# ----------------------------------------------------------------------
panel_remove_mtproxyl() {
    local lib=/opt/mtproxyl/lib/panel.sh
    if [ -r "$lib" ]; then
        # В подоболочке: библиотека автора вправе объявлять что угодно, и
        # затащить это в наше окружение мы не хотим.
        ( # shellcheck source=/dev/null
          . "$lib" >/dev/null 2>&1
          command -v panel_uninstall >/dev/null 2>&1 && panel_uninstall --no-confirm
        ) >/dev/null 2>&1
    fi
    # Проверяем фактом: деинсталлятор автора мог смениться или не отработать.
    # Спрашиваем про ФАЙЛЫ, а не про службу: снести надо и то, что осталось от
    # неудачной установки, — иначе следующая панель споткнётся о них.
    if panel_mtproxyl_present; then
        systemctl disable --now mtproxyl-panel >/dev/null 2>&1
        rm -f "$MTPL_PANEL_UNIT"
        systemctl daemon-reload >/dev/null 2>&1
        rm -f /usr/local/bin/mtproxyl-panel
        rm -rf /etc/mtproxyl-panel
    fi
    _panel_strip_nginx mtpl_proxy_remove "${MTPL_PROXY_BEGIN:-# >>> VSM MTProxyL-Panel}"
    rm -f "${MTPL_PANEL_SUDOERS_FILES[@]}"
    return 0
}

# ----------------------------------------------------------------------
# Страж: вызывается ПЕРЕД установкой панели.
#
# Аргумент — что собираемся ставить: telemt или mtproxyl.
# Возвращает 0, если можно продолжать, и 1, если владелец отказался или
# удаление не удалось. Вызывающий ОБЯЗАН прервать установку на единице:
# поставить вторую панель поверх первой — как раз то, чего мы избегаем.
# ----------------------------------------------------------------------
panel_ensure_exclusive() {
    local target="$1" other other_name
    case "$target" in
        telemt)   other=mtproxyl ;;
        mtproxyl) other=telemt ;;
        *)        return 0 ;;
    esac

    # Спрашиваем про ФАЙЛЫ, а не про службу: половина панели тоже мешает.
    #
    # Следы неудачной установки — бинарь и конфиг без юнита — убираем молча и
    # без вопроса. Спрашивать не о чем: службы нет, адреса нет, работать этим
    # нельзя, а новой панели её файлы помешают. Вопрос ниже — про ЖИВУЮ панель,
    # у которой есть что терять.
    if ! "panel_${other}_installed" && "panel_${other}_leftovers"; then
        echo -e "${C_DESC:-}  Убираю следы неудачной установки $(panel_human_name "$other")…${NC}"
        "panel_remove_${other}"
    fi

    "panel_${other}_present" || return 0    # второй нет — ставим спокойно

    other_name="$(panel_human_name "$other")"
    echo
    echo -e "${C_WARN:-$YELLOW}На сервере уже стоит другая веб-панель: ${other_name}.${NC}"
    echo -e "${C_DESC:-}  VSM держит только одну: две админки — это вдвое больше того, что можно"
    echo -e "  взломать и надо обновлять, ради одной и той же задачи.${NC}"
    echo
    echo -e "${C_WARN:-$YELLOW}Продолжив, вы УДАЛИТЕ ${other_name}. Вместе с ней уйдут:${NC}"
    echo -e "  • её учётные данные — задать их заново придётся вручную"
    echo -e "  • её секретный префикс в nginx, то есть прежний адрес перестанет работать"
    echo -e "  • её настройки"
    echo
    echo -e "${C_DESC:-}Резервная копия секретов будет снята перед удалением.${NC}"
    echo

    local answer
    read -r -p "Введите БОЛЬШИМИ буквами ДА, чтобы удалить ${other_name}: " answer
    if [ "$answer" != "ДА" ]; then
        echo -e "${C_DESC:-}Отменено. Установка не начиналась, ${other_name} на месте.${NC}"
        return 1
    fi

    # Копия ДО удаления, а не после: в ней остаются учётки удаляемой панели, и
    # это единственный способ вернуть их, если решение окажется поспешным.
    local backup="${VSM_ROOT:-/root/VSM}/tools/vsm-backup.sh"
    [ -x "$backup" ] && bash "$backup" >/dev/null 2>&1 \
        && echo -e "${GREEN:-}  ✓ резервная копия снята${NC}"

    echo -e "${YELLOW:-}  Удаляю ${other_name}…${NC}"
    "panel_remove_${other}"

    # Проверка фактом. Продолжать установку поверх недоудалённой панели нельзя:
    # получится ровно то состояние, которое мы и разбираем, только запутаннее.
    if "panel_${other}_present"; then
        echo -e "${RED:-}  ✗ ${other_name} удалить не удалось — установка отменена.${NC}"
        echo -e "${C_DESC:-}  Уберите её вручную и повторите.${NC}"
        return 1
    fi
    echo -e "${GREEN:-}  ✓ ${other_name} удалена.${NC}"
    return 0
}
