#!/bin/bash
set -uo pipefail

# Проверяемое самообновление VSM.
#   bash tools/vsm-selfupdate.sh status
#   bash tools/vsm-selfupdate.sh check
#   bash tools/vsm-selfupdate.sh apply [--allow-dirty] [--version vX.Y.Z]

VSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
# shellcheck source=../lib/oplock.sh
source "$VSM_ROOT/lib/oplock.sh"
# shellcheck source=../lib/selfupdate.sh
source "$VSM_ROOT/lib/selfupdate.sh"
vsm_oplock_install_trap

function status_cmd() {
    printf 'Каталог: %s\n' "$VSM_ROOT"
    printf 'HEAD:    %s\n' "$(git -C "$VSM_ROOT" rev-parse --short HEAD 2>/dev/null || echo '?')"
    printf 'Ветка:   %s\n' "$(git -C "$VSM_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
    if [ -f "$VSM_RELEASE_STATE" ]; then
        python3 - "$VSM_RELEASE_STATE" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        d = json.load(f)
    for k, label in (("tag", "Релиз"), ("commit", "Коммит"), ("installed_at", "Установлен"),
                     ("previous_head", "Предыдущий HEAD")):
        print("%-14s %s" % (label + ":", d.get(k, "?")))
except Exception as e:
    print("Состояние релиза не читается: %s" % e)
    sys.exit(1)
PY
    else
        printf 'Состояние релиза: ещё не записано (установка до проверяемых релизов).\n'
    fi
    local dirty
    dirty="$(git -C "$VSM_ROOT" status --porcelain 2>/dev/null || true)"
    if [ -n "$dirty" ]; then
        printf 'Рабочее дерево: есть незакоммиченные изменения\n'
    else
        printf 'Рабочее дерево: чисто\n'
    fi
}

case "${1:-status}" in
    status) status_cmd ;;
    check)
        rc=0
        vsm_selfupdate_check || rc=$?
        case "$rc" in
            0) printf 'Доступен релиз VSM %s (%s)\n' "$VSM_SU_TAG" "${VSM_SU_COMMIT:0:12}" ;;
            1) printf 'VSM уже на последнем релизе (%s).\n' "${VSM_SU_TAG:-?}" ;;
            *) printf '❌ Проверить обновления не удалось: %s\n' "${VSM_SU_ERROR:-неизвестная ошибка}" >&2; exit 2 ;;
        esac
        ;;
    apply) shift; vsm_selfupdate_apply "$@" ;;
    -h|--help) sed -n '3,8p' "${BASH_SOURCE[0]}" ;;
    *) printf 'Неизвестная команда: %s. Использование: %s [status|check|apply [--allow-dirty] [--version vX.Y.Z]]\n' "$1" "${BASH_SOURCE[0]}" >&2; exit 2 ;;
esac
