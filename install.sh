#!/bin/bash
# Прерываемся на первой же ошибке: без этого падение apt или git оставляло
# симлинки на несуществующие файлы, а установка «завершалась успешно».
set -e

# Цвета для вывода
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

trap 'echo -e "\n${RED}❌ Установка прервана на строке $LINENO. Ничего не доделано — исправьте причину и запустите install.sh заново.${NC}" >&2' ERR

echo -e "${YELLOW}>>> Начало установки VSM...${NC}"

# 1. Обновление системы и установка зависимостей
#
# Не через `apt update && apt install`: если в системе есть чужой битый
# репозиторий, `apt update` возвращает 100, `&&` обрывает цепочку и пакеты
# молча не ставятся. set -e это не ловит — первая команда AND-списка не
# последняя, её падение игнорируется. Установка при этом рапортовала об
# успехе, а, например, qrencode так и не появлялся.
#
# Здесь свои проверки, а не ensure_packages из lib/common.sh: этот
# скрипт запускают через curl до того, как репозиторий склонирован.
echo -e "${YELLOW}>>> Установка необходимых пакетов...${NC}"
# На только что созданном VPS первые минуты работает unattended-upgrades и
# держит блокировку dpkg. Без ожидания apt возвращает ошибку и пакеты молча не
# ставятся — а это самая первая команда, которую пользователь вообще запускает.
# Ждёт САМ apt, а не мы снаружи.
#
# ЗДЕСЬ БЫЛ ЦИКЛ НА fuser, И ОН НЕ РАБОТАЛ ВОВСЕ. `while fuser … &>/dev/null`
# на системе без psmisc падает с «command not found», условие сразу ложно, и
# тело цикла не выполняется ни разу — то есть ожидания нет, а выглядит так,
# будто оно есть. Поймано на чистой Ubuntu 26.04 (26.08.2026): fuser там не
# ставится по умолчанию, и защита, заведённая после реальной поломки
# установщика, молча отсутствовала.
#
# DPkg::Lock::Timeout умеет сам apt начиная с 1.9.11 (2019) — то есть на всех
# поддерживаемых нами системах, от 20.04. Он знает про свои замки больше любой
# внешней утилиты, ждёт их все и не требует лишнего пакета. Заводить
# зависимость ради того, чтобы подсмотреть за apt снаружи, было ошибкой.
APT_WAIT=(-o DPkg::Lock::Timeout=300)
echo -e "${YELLOW}    (если идут автообновления, apt подождёт их до 5 минут)${NC}"
apt-get "${APT_WAIT[@]}" update -qq 2>/dev/null || \
    echo -e "${YELLOW}    (списки пакетов обновились с ошибками, продолжаю)${NC}"
DEBIAN_FRONTEND=noninteractive apt-get "${APT_WAIT[@]}" install -y \
    curl git bc jq ufw qrencode openssh-client python3 gzip tar || true

MISSING=""
for c in curl git bc jq ufw qrencode ssh-keygen python3 sha256sum gzip tar; do
    command -v "$c" >/dev/null 2>&1 || MISSING="$MISSING $c"
done
if [ -n "$MISSING" ]; then
    echo -e "${RED}❌ Не установлены:$MISSING${NC}" >&2
    echo -e "${YELLOW}   Частая причина — битый сторонний репозиторий в"
    echo -e "   /etc/apt/sources.list.d/. Установите пакеты вручную и повторите.${NC}" >&2
    exit 1
fi
if ! ssh-keygen -Y verify 2>&1 | grep -qi 'namespace'; then
    echo -e "${RED}❌ ssh-keygen не поддерживает проверку подписей (нужен OpenSSH 8+).${NC}" >&2
    echo -e "${YELLOW}   Обновите пакет openssh-client и повторите установку.${NC}" >&2
    exit 1
fi
echo -e "${GREEN}✓ Зависимости на месте${NC}"

# 2. Определяем рабочую директорию
# VSM_TARGET_DIR — только для проверок и нестандартных установок. Умолчание
# прежнее: путь прописан в юнитах ботов и в crontab, и менять его «на лету»
# без переноса этих файлов нельзя.
TARGET_DIR="${VSM_TARGET_DIR:-/root/VSM}"
OLD_DIR="/root/VPS-main-menu"
OLD_CONF="/etc/server-menu"
NEW_CONF="${VSM_ETC_DIR:-/etc/vsm}"

# 2.1 Переезд со старого имени (VPS-main-menu / server-menu -> VSM / vsm).
# Каталог репозитория прописан в юнитах ботов и в crontab, а /etc/server-menu
# хранит боевые конфиги с токенами — просто клонировать в новое место нельзя,
# иначе боты останутся указывать в никуда, а настройки потеряются.
migrate_from_old_name() {
    [ -d "$OLD_DIR" ] || [ -d "$OLD_CONF" ] || return 0
    echo -e "${YELLOW}>>> Обнаружена установка под прежним именем, переношу...${NC}"

    # Боты держат рабочий каталог открытым — останавливаем до переноса
    local units="3xui-telemt-bot telemt-bot 3xui-monitor"
    for u in $units; do
        [ -f "/etc/systemd/system/$u.service" ] && systemctl stop "$u" 2>/dev/null || true
    done

    if [ -d "$OLD_DIR" ] && [ ! -d "$TARGET_DIR" ]; then
        mv "$OLD_DIR" "$TARGET_DIR"
        echo -e "${GREEN}✓ $OLD_DIR → $TARGET_DIR${NC}"
    elif [ -d "$OLD_DIR" ] && [ -d "$TARGET_DIR" ]; then
        # Оба каталога сразу: перенести нельзя, а переписать юниты ниже —
        # значит увести ботов от их баз и venv. Молча продолжать тут опаснее,
        # чем остановиться: данные останутся в старом каталоге незамеченными.
        echo -e "${RED}❌ Существуют оба каталога: $OLD_DIR и $TARGET_DIR.${NC}" >&2
        echo -e "${YELLOW}   Автоматический перенос отменён, чтобы не потерять данные."
        echo -e "   В $OLD_DIR могут быть базы ботов, venv и .env."
        echo -e "   Перенесите нужное вручную, удалите лишний каталог и запустите заново.${NC}" >&2
        exit 1
    fi
    if [ -d "$OLD_CONF" ] && [ ! -d "$NEW_CONF" ]; then
        mv "$OLD_CONF" "$NEW_CONF"
        echo -e "${GREEN}✓ $OLD_CONF → $NEW_CONF${NC}"
    fi

    # Юниты ботов, crontab и автозапуск ссылаются на старые пути.
    # Проверки через if: при set -e конструкция «условие && команда»
    # обрывает скрипт, когда условие ложно.
    local changed=0
    for f in /etc/systemd/system/*.service; do
        [ -f "$f" ] || continue
        if grep -q "$OLD_DIR" "$f"; then
            sed -i "s|$OLD_DIR|$TARGET_DIR|g" "$f"; changed=1
            echo -e "${GREEN}✓ юнит $(basename "$f") обновлён${NC}"
        fi
    done
    if [ "$changed" -eq 1 ]; then systemctl daemon-reload; fi

    if crontab -l 2>/dev/null | grep -q "$OLD_DIR"; then
        crontab -l 2>/dev/null | sed "s|$OLD_DIR|$TARGET_DIR|g" | crontab -
        echo -e "${GREEN}✓ crontab обновлён${NC}"
    fi

    # Старые симлинки ведут в исчезнувший каталог
    for link in /usr/local/bin/*; do
        [ -L "$link" ] || continue
        case "$(readlink "$link")" in "$OLD_DIR"/*) rm -f "$link" ;; esac
    done
    rm -f /usr/local/bin/server-menu

    if grep -q "server-menu" ~/.bashrc 2>/dev/null; then
        sed -i 's/\bserver-menu\b/vsm/g' ~/.bashrc
        echo -e "${GREEN}✓ автозапуск в ~/.bashrc переведён на vsm${NC}"
    fi
    # Боты не запускаем здесь: код обновится ниже, поднимем их в самом конце
}
migrate_from_old_name

# 3. Установка/обновление из ПРОВЕРЕННОГО релиза.
#
# Раньше здесь были `git fetch origin main` и `git reset --hard origin/main`
# (или git clone). Ветка на GitHub — не подписанный артефакт: случайный/ошибочный
# коммит или подмена содержимого доставки попадали на сервер без проверки.
# Теперь берём подписанный release.json + git-bundle из GitHub Releases,
# сверяем подпись зашитым публичным ключом и SHA256 bundle. Для чистой
# существующей установки это обновление, для новой — инициализация репозитория
# из проверенного bundle.
VSM_ALLOWED_SIGNER='vsm-release ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPF3K1CrDjt4okSXAYBuFX6m79YVeLVCS7DYoTvcc096'
VSM_RELEASE_REPO="${VSM_SELFUPDATE_REPO:-adkudryashov/VSM}"
VSM_RELEASE_TAG="${VSM_RELEASE_TAG:-}"
if [ -n "${VSM_RELEASE_URL:-}" ]; then
    REL_BASE="${VSM_RELEASE_URL%/}"
elif [ -n "$VSM_RELEASE_TAG" ]; then
    [[ "$VSM_RELEASE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]] || {
        echo -e "${RED}❌ VSM_RELEASE_TAG должен выглядеть как vX.Y.Z${NC}" >&2; exit 1; }
    REL_BASE="https://github.com/${VSM_RELEASE_REPO}/releases/download/${VSM_RELEASE_TAG}"
else
    REL_BASE="https://github.com/${VSM_RELEASE_REPO}/releases/latest/download"
fi

REL_TMP="$(mktemp -d "${TMPDIR:-/tmp}/vsm-install.XXXXXX")" || {
    echo -e "${RED}❌ Не создать временный каталог для релиза${NC}" >&2; exit 1; }
trap 'rm -rf "$REL_TMP"' EXIT

release_download() { # URL DEST
    case "$1" in
        file://*) cp -- "${1#file://}" "$2" ;;
        https://*) curl -fsSL --proto '=https' --proto-redir '=https' \
                       --retry 3 --max-time 180 "$1" -o "$2" ;;
        *) return 1 ;;
    esac
}

echo -e "${YELLOW}>>> Получаю подписанный релиз VSM...${NC}"
release_download "$REL_BASE/release.json" "$REL_TMP/release.json" || {
    echo -e "${RED}❌ Не скачать манифест релиза: $REL_BASE/release.json${NC}" >&2; exit 1; }
release_download "$REL_BASE/release.json.sig" "$REL_TMP/release.json.sig" || {
    echo -e "${RED}❌ Не скачать подпись релиза: $REL_BASE/release.json.sig${NC}" >&2; exit 1; }
printf '%s\n' "$VSM_ALLOWED_SIGNER" > "$REL_TMP/allowed_signers"
if ! ssh-keygen -Y verify -f "$REL_TMP/allowed_signers" -I vsm-release -n vsm-release \
        -s "$REL_TMP/release.json.sig" < "$REL_TMP/release.json" >/dev/null 2>&1; then
    echo -e "${RED}❌ Подпись release.json не подтверждена доверенным ключом VSM — установка остановлена.${NC}" >&2
    exit 1
fi

REL_PARSED="$(python3 - "$REL_TMP/release.json" <<'PY'
import json
import re
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as f:
        d = json.load(f)
except Exception as e:
    sys.exit("release.json не читается: %s" % e)
if d.get("schema") != 1 or d.get("name") != "vsm":
    sys.exit("release.json: неизвестная схема манифеста")
tag = d.get("tag")
ver = d.get("version")
commit = d.get("commit")
if not isinstance(tag, str) or not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?", tag):
    sys.exit("release.json: недопустимый tag")
if not isinstance(ver, str) or ver != tag[1:]:
    sys.exit("release.json: version не совпадает с tag")
if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{40}", commit):
    sys.exit("release.json: недопустимый commit")
names = {}
for key in ("archive", "bundle", "installer"):
    v = d.get(key)
    if not isinstance(v, str) or not re.fullmatch(r"[A-Za-z0-9._-]+", v) or v in (".", ".."):
        sys.exit("release.json: недопустимое поле %s" % key)
    names[key] = v
shas = d.get("sha256")
if not isinstance(shas, dict):
    sys.exit("release.json: нет sha256")
for key in ("archive", "bundle", "installer"):
    v = shas.get(names[key])
    if not isinstance(v, str) or not re.fullmatch(r"[0-9a-f]{64}", v):
        sys.exit("release.json: нет корректного sha256 для %s" % names[key])
print("\t".join([ver, tag, commit, names["archive"], names["bundle"], names["installer"],
                 shas[names["archive"]], shas[names["bundle"]], shas[names["installer"]]]))
PY
)" || { echo -e "${RED}❌ Манифест релиза некорректен.${NC}" >&2; exit 1; }
IFS=$'\t' read -r REL_VERSION REL_TAG REL_COMMIT REL_ARCHIVE REL_BUNDLE REL_INSTALLER REL_SHA_A REL_SHA_B REL_SHA_I <<< "$REL_PARSED"
if [ -n "$VSM_RELEASE_TAG" ] && [ "$REL_TAG" != "$VSM_RELEASE_TAG" ]; then
    echo -e "${RED}❌ Получен релиз $REL_TAG, а запрошен $VSM_RELEASE_TAG.${NC}" >&2
    exit 1
fi

release_download "$REL_BASE/$REL_BUNDLE" "$REL_TMP/$REL_BUNDLE" || {
    echo -e "${RED}❌ Не скачать git-bundle релиза: $REL_BASE/$REL_BUNDLE${NC}" >&2; exit 1; }
REL_GOT="$(sha256sum "$REL_TMP/$REL_BUNDLE" 2>/dev/null | awk '{print $1}')"
if [ "$REL_GOT" != "$REL_SHA_B" ]; then
    echo -e "${RED}❌ SHA256 git-bundle не совпал с подписанным манифестом — установка остановлена.${NC}" >&2
    exit 1
fi
echo -e "${GREEN}✓ Релиз ${REL_TAG}: подпись и SHA256 проверены${NC}"

if [ -d "$TARGET_DIR/.git" ]; then
    echo -e "${YELLOW}>>> Репозиторий уже существует. Обновляем до ${REL_TAG}...${NC}"
    REL_OLD_HEAD="$(git -C "$TARGET_DIR" rev-parse HEAD 2>/dev/null || true)"
    if [ -n "$(git -C "$TARGET_DIR" status --porcelain --untracked-files=normal 2>/dev/null)" ]; then
        echo -e "${RED}❌ В $TARGET_DIR есть незакоммиченные или неотслеживаемые файлы.${NC}" >&2
        echo -e "${YELLOW}   Обновление не будет стирать ваши правки. Закоммитьте/уберите их или используйте проверенное самообновление VSM.${NC}" >&2
        exit 1
    fi
    if [ "$REL_COMMIT" != "$REL_OLD_HEAD" ]; then
        git -C "$TARGET_DIR" fetch -q "$REL_TMP/$REL_BUNDLE" \
            "+refs/tags/$REL_TAG:refs/vsm/install-release" >/dev/null 2>&1 || {
            echo -e "${RED}❌ Не удалось загрузить объекты релиза из проверенного bundle.${NC}" >&2; exit 1; }
        REL_GOT="$(git -C "$TARGET_DIR" rev-parse "refs/vsm/install-release^{commit}" 2>/dev/null || true)"
        if [ "$REL_GOT" != "$REL_COMMIT" ]; then
            echo -e "${RED}❌ Коммит релиза в bundle ($REL_GOT) не совпал с манифестом ($REL_COMMIT).${NC}" >&2
            exit 1
        fi
        git -C "$TARGET_DIR" reset --hard "$REL_COMMIT" >/dev/null 2>&1 || {
            echo -e "${RED}❌ git reset --hard не выполнен.${NC}" >&2; exit 1; }
    fi
else
    echo -e "${YELLOW}>>> Новая установка из проверенного релиза ${REL_TAG}...${NC}"
    REL_OLD_HEAD=""
    if [ -e "$TARGET_DIR" ] && [ -n "$(ls -A "$TARGET_DIR" 2>/dev/null || true)" ]; then
        echo -e "${RED}❌ $TARGET_DIR уже существует и не является git-репозиторием VSM.${NC}" >&2
        echo -e "${YELLOW}   Не удаляю его автоматически: перенесите файлы вручную или укажите другой VSM_TARGET_DIR.${NC}" >&2
        exit 1
    fi
    rm -rf "$TARGET_DIR"
    mkdir -p "$(dirname "$TARGET_DIR")"
    git init -q "$TARGET_DIR" || { echo -e "${RED}❌ Не создать git-репозиторий в $TARGET_DIR${NC}" >&2; exit 1; }
    git -C "$TARGET_DIR" fetch -q "$REL_TMP/$REL_BUNDLE" "+refs/tags/$REL_TAG:refs/tags/$REL_TAG" >/dev/null 2>&1 || {
        echo -e "${RED}❌ Не удалось загрузить объекты релиза из проверенного bundle.${NC}" >&2; exit 1; }
    REL_GOT="$(git -C "$TARGET_DIR" rev-parse "refs/tags/$REL_TAG^{commit}" 2>/dev/null || true)"
    if [ "$REL_GOT" != "$REL_COMMIT" ]; then
        echo -e "${RED}❌ Коммит релиза в bundle ($REL_GOT) не совпал с манифестом ($REL_COMMIT).${NC}" >&2
        exit 1
    fi
    git -C "$TARGET_DIR" checkout -q -B main "$REL_COMMIT" || {
        echo -e "${RED}❌ Не удалось развернуть рабочее дерево из bundle.${NC}" >&2; exit 1; }
    git -C "$TARGET_DIR" remote add origin "https://github.com/${VSM_RELEASE_REPO}.git" 2>/dev/null || true
fi

if [ "$(git -C "$TARGET_DIR" rev-parse HEAD 2>/dev/null || true)" != "$REL_COMMIT" ]; then
    echo -e "${RED}❌ HEAD установки не совпал с проверенным коммитом релиза.${NC}" >&2
    exit 1
fi

# Запоминаем, какой именно релиз установлен. Формат тот же, что пишет
# lib/selfupdate.sh при самообновлении.
export VSM_ROOT="$TARGET_DIR"
export VSM_RELEASE_STATE="$NEW_CONF/release.json"
export VSM_RELEASE_ALLOWED_SIGNERS="$VSM_ALLOWED_SIGNER"
# shellcheck source=/dev/null
. "$TARGET_DIR/lib/selfupdate.sh"
mkdir -p "$NEW_CONF" 2>/dev/null
chmod 700 "$NEW_CONF" 2>/dev/null || true
if ! _vsm_su_write_state "$REL_TAG" "$REL_VERSION" "$REL_COMMIT" "$REL_OLD_HEAD"; then
    echo -e "${RED}❌ Не удалось записать состояние релиза в $NEW_CONF/release.json${NC}" >&2
    exit 1
fi

# 4. Права на исполнение — по каталогам, а не маской по корню.
#
# В корне теперь лежат только install.sh, uninstall.sh и vsm; всё исполняемое
# разошлось по menus/, stacks/, tools/. Бит исполнения хранится в самом
# репозитории (git update-index --chmod=+x), так что chmod здесь — страховка на
# случай переноса каталога через архив или файловую систему без прав.
echo -e "${YELLOW}>>> Установка прав на исполнение...${NC}"
chmod +x "$TARGET_DIR/vsm" 2>/dev/null
for d in menus stacks tools checks; do
    [ -d "$TARGET_DIR/$d" ] || continue
    chmod +x "$TARGET_DIR/$d"/*.sh 2>/dev/null
done
for f in .githooks/pre-commit tools/leak-guard.py; do
    [ -f "$TARGET_DIR/$f" ] && chmod +x "$TARGET_DIR/$f" 2>/dev/null || true
done
# lib/ намеренно НЕ трогаем: эти файлы сорсятся, а не запускаются. Бит
# исполнения на них — приглашение запустить библиотеку напрямую.

# 5. Системная ссылка ровно одна: vsm.
#
# Раньше здесь была маска по корню репозитория, и в /usr/local/bin уезжало
# двадцать файлов: библиотеки, которые исполнять нельзя, установщики, которые
# вызывает меню, и — что хуже всего — checks/ui.sh с checks/accept.sh, то есть
# проверки разработчика, которым на боевом сервере делать нечего. Пользователю
# из всего этого нужна одна команда.
#
# Меню и установщики меню находят по своему расположению (lib/common.sh задаёт
# VSM_ROOT), поэтому в PATH им быть незачем.
echo -e "${YELLOW}>>> Создание системной ссылки vsm...${NC}"
ln -sf "$TARGET_DIR/vsm" /usr/local/bin/vsm

# 5б. Уборка за прежней раскладкой.
#
# Два прохода, и оба нужны. Первый снимает ссылки в каталог VSM: после переезда
# они все указывают в никуда, но полагаться на это нельзя — файл с тем же именем
# может однажды снова появиться, и тогда битым он не будет. Второй добирает всё
# остальное, что указывает в никуда: так когда-то осталась ссылка на
# censorcheck.sh, удалённый из репозитория, — поимённый список за реальностью
# не поспевал.
for link in /usr/local/bin/*; do
    [ -L "$link" ] || continue
    [ "$link" = "/usr/local/bin/vsm" ] && continue
    case "$(readlink "$link")" in
        "$TARGET_DIR"/*)
            rm -f "$link"
            echo -e "${YELLOW}✓ снята ссылка прежней раскладки $(basename "$link")${NC}"
            continue ;;
    esac
    if [ ! -e "$link" ]; then
        rm -f "$link"
        echo -e "${YELLOW}✓ снята битая ссылка $(basename "$link")${NC}"
    fi
done
# 7. Настройка автозапуска при входе в систему
echo -e "${YELLOW}>>> Настройка автозапуска меню...${NC}"
# Признак — сама строка автозапуска, а не любое упоминание «vsm» в файле.
# Прежняя проверка `grep -q "vsm"` считала установленным автозапуск, если в
# .bashrc был, скажем, алиас или комментарий со словом vsm, — и строка не
# добавлялась вовсе. Обратная операция в uninstall.sh удаляла по подстроке
# все такие строки; теперь обе стороны говорят об одном и том же.
VSM_BASHRC_LINE='if [[ -t 0 ]]; then vsm; fi'
if grep -qxF "$VSM_BASHRC_LINE" ~/.bashrc 2>/dev/null; then
    echo -e "${YELLOW}! Автозапуск уже настроен${NC}"
else
    printf '\n# Автозапуск основного меню\n%s\n' "$VSM_BASHRC_LINE" >> ~/.bashrc
    echo -e "${GREEN}✓ Автозапуск добавлен в ~/.bashrc${NC}"
fi
# 8. Поднимаем ботов, если они установлены. Код мог обновиться выше, а при
# переезде со старого имени они были остановлены — оставить их лежать нельзя.
for u in 3xui-telemt-bot telemt-bot 3xui-monitor; do
    [ -f "/etc/systemd/system/$u.service" ] || continue
    systemctl restart "$u" 2>/dev/null || true
    sleep 3
    # Сообщаем по факту, а не по факту вызова: раньше «✓ перезапущена»
    # печаталось даже когда служба не поднялась, и установка рапортовала
    # об успехе при молчащем боте.
    if [ "$(systemctl is-active "$u")" = "active" ]; then
        echo -e "${GREEN}✓ служба $u работает${NC}"
    else
        echo -e "${RED}✗ служба $u не поднялась — journalctl -u $u -n 20${NC}"
    fi
done

echo -e "${GREEN}======================================================"
echo -e "✅ УСТАНОВКА ЗАВЕРШЕНА УСПЕШНО!"
echo -e "------------------------------------------------------"
echo -e "Добавлен пакет: ufw (не забудьте настроить правила)"
echo -e "Запуск меню: ${YELLOW}vsm${NC}"
echo -e "======================================================${NC}"
