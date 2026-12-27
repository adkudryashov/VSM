# shellcheck shell=bash
# Операционный замок VSM.
#
# Один долгий шаг VSM за раз: обновление, восстановление, бэкап. Замок — ядро
# (flock на дескрипторе 9), поэтому он снимается сам, даже если скрипт убили.
# Рядом лежит журнал текущей операции: если он остался в состоянии running,
# значит прошлый запуск не дошёл до подтверждения результата, и следующий
# должен остановиться, пока человек не посмотрит, что там стало.
#
# Замок реентерабельный внутри одного процесса: vsm-backup --restore вызывает
# create_backup, не отпуская внешнюю операцию.

VSM_OPLOCK_LOCK="${VSM_OPLOCK_LOCK:-}"
VSM_OPLOCK_DIR="${VSM_OPLOCK_DIR:-}"
VSM_OPLOCK_DEPTH="${VSM_OPLOCK_DEPTH:-0}"
VSM_OPLOCK_PID="${VSM_OPLOCK_PID:-}"
VSM_OPLOCK_OP="${VSM_OPLOCK_OP:-}"
VSM_OPLOCK_DETAIL="${VSM_OPLOCK_DETAIL:-}"
VSM_OPLOCK_STARTED="${VSM_OPLOCK_STARTED:-}"
VSM_OPLOCK_BRANCH="${VSM_OPLOCK_BRANCH:-}"
VSM_OPLOCK_HEAD="${VSM_OPLOCK_HEAD:-}"
VSM_OPLOCK_ROOT="${VSM_OPLOCK_ROOT:-}"
VSM_OPLOCK_ERROR="${VSM_OPLOCK_ERROR:-}"
VSM_OPLOCK_EXIT_NOTE="${VSM_OPLOCK_EXIT_NOTE:-}"
_VSM_OPLOCK_DEFAULT_LOCK="/run/lock/vsm/op.lock"

function _vsm_oplock_init_paths() {
    if [ -z "$VSM_OPLOCK_LOCK" ]; then
        if [ "$(id -u)" -eq 0 ]; then
            VSM_OPLOCK_LOCK="$_VSM_OPLOCK_DEFAULT_LOCK"
        else
            VSM_OPLOCK_LOCK="${TMPDIR:-/tmp}/vsm-oplock-$(id -u).lock"
        fi
    fi
    if [ -z "$VSM_OPLOCK_DIR" ]; then
        if [ "$VSM_OPLOCK_LOCK" = "$_VSM_OPLOCK_DEFAULT_LOCK" ]; then
            VSM_OPLOCK_DIR="/var/lib/vsm/ops"
        else
            VSM_OPLOCK_DIR="${VSM_OPLOCK_LOCK}.ops"
        fi
    fi
}

function _vsm_oplock_journal() {
    printf '%s/current.json\n' "$VSM_OPLOCK_DIR"
}

function _vsm_oplock_write() {
    local status="$1" note="${2:-}" jf
    jf="$(_vsm_oplock_journal)"
    python3 - "$jf" "$VSM_OPLOCK_PID" "$VSM_OPLOCK_OP" "$VSM_OPLOCK_DETAIL" \
        "$status" "$VSM_OPLOCK_STARTED" "$VSM_OPLOCK_BRANCH" "$VSM_OPLOCK_HEAD" \
        "$note" <<'PY'
import datetime
import json
import os
import sys

(path, pid, op, detail, status, started, branch, head, note) = sys.argv[1:]
doc = {
    "schema": 1,
    "pid": int(pid),
    "op": op,
    "detail": detail,
    "status": status,
    "started_at": started,
    "updated_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "branch": branch,
    "head": head,
    "note": note,
}
tmp = path + ".tmp." + str(os.getpid())
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(doc, f, ensure_ascii=False, indent=2)
    f.write("\n")
    f.flush()
    os.fsync(f.fileno())
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PY
}

# Возвращает 0, если журнал остался в running. В stdout — строка для человека.
function _vsm_oplock_running_info() {
    local jf
    jf="$(_vsm_oplock_journal)"
    [ -f "$jf" ] || return 1
    python3 - "$jf" <<'PY'
import json
import os
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as f:
        d = json.load(f)
except Exception:
    sys.exit(1)
if d.get("status") != "running":
    sys.exit(1)
pid = int(d.get("pid") or 0)
alive = False
if pid > 0:
    try:
        os.kill(pid, 0)
        alive = True
    except OSError:
        alive = False
print("%s|%s|%s" % (pid, d.get("op", "?"), "жив" if alive else "не существует"))
PY
}

function vsm_oplock_begin() {
    local op="${1:-operation}" detail="${2:-}" info pid state root_hint
    _vsm_oplock_init_paths
    VSM_OPLOCK_ERROR=""

    if [ "${VSM_OPLOCK_DEPTH:-0}" -gt 0 ] && [ "${VSM_OPLOCK_PID:-}" = "$$" ]; then
        VSM_OPLOCK_DEPTH=$((VSM_OPLOCK_DEPTH + 1))
        return 0
    fi

    if ! command -v flock >/dev/null 2>&1; then
        VSM_OPLOCK_ERROR="no-flock"
        echo "❌ Не найдена команда flock — без неё замок операций не поставить." >&2
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        VSM_OPLOCK_ERROR="no-python3"
        echo "❌ Не найден python3 — без него не записать журнал операций." >&2
        return 1
    fi

    mkdir -p "$(dirname "$VSM_OPLOCK_LOCK")" "$VSM_OPLOCK_DIR" 2>/dev/null || {
        VSM_OPLOCK_ERROR="mkdir"
        echo "❌ Не удалось подготовить каталог замка: $VSM_OPLOCK_LOCK" >&2
        return 1
    }
    chmod 700 "$VSM_OPLOCK_DIR" 2>/dev/null || true

    # `exec 9>` открывает/создаёт файл, не подменяя inode. Все процессы VSM
    # открывают один и тот же путь, поэтому flock видит один и тот же файл.
    exec 9>"$VSM_OPLOCK_LOCK" || {
        VSM_OPLOCK_ERROR="open"
        echo "❌ Не удалось открыть замок операций: $VSM_OPLOCK_LOCK" >&2
        return 1
    }
    if ! flock -n 9; then
        VSM_OPLOCK_ERROR="busy"
        exec 9>&-
        echo "❌ Другая операция VSM уже выполняется. Дождитесь её окончания." >&2
        return 1
    fi

    if info="$(_vsm_oplock_running_info)"; then
        pid="${info%%|*}"
        state="${info#*|}"
        state="${state#*|}"
        root_hint="${VSM_ROOT:-$(pwd)}"
        exec 9>&-
        VSM_OPLOCK_ERROR="stale"
        echo "⚠  Прошлая операция VSM не завершена: PID $pid ($state)." >&2
        echo "    Замок свободен, но журнал остался в running — сначала проверьте" >&2
        echo "    результат: bash $root_hint/tools/vsm-ops.sh status" >&2
        echo "    Если всё в порядке: bash $root_hint/tools/vsm-ops.sh resolve" >&2
        return 1
    fi

    VSM_OPLOCK_DEPTH=1
    VSM_OPLOCK_PID="$$"
    VSM_OPLOCK_OP="$op"
    VSM_OPLOCK_DETAIL="$detail"
    VSM_OPLOCK_STARTED="$(date -Is 2>/dev/null || date '+%Y-%m-%dT%H:%M:%S%z')"
    VSM_OPLOCK_ROOT="${VSM_ROOT:-$(pwd)}"
    VSM_OPLOCK_BRANCH="$(git -C "$VSM_OPLOCK_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
    VSM_OPLOCK_HEAD="$(git -C "$VSM_OPLOCK_ROOT" rev-parse HEAD 2>/dev/null || true)"
    if ! _vsm_oplock_write running "" 2>/dev/null; then
        VSM_OPLOCK_ERROR="journal"
        VSM_OPLOCK_DEPTH=0
        VSM_OPLOCK_PID=""
        exec 9>&-
        echo "❌ Замок взят, но журнал операций не записался — отменяю действие." >&2
        return 1
    fi
    return 0
}

function vsm_oplock_end() {
    local status="${1:-failed}" note="${2:-}"
    if [ "${VSM_OPLOCK_DEPTH:-0}" -le 0 ] || [ "${VSM_OPLOCK_PID:-}" != "$$" ]; then
        return 0
    fi
    if [ "$VSM_OPLOCK_DEPTH" -gt 1 ]; then
        VSM_OPLOCK_DEPTH=$((VSM_OPLOCK_DEPTH - 1))
        return 0
    fi
    _vsm_oplock_write "$status" "$note" 2>/dev/null || true
    VSM_OPLOCK_DEPTH=0
    VSM_OPLOCK_PID=""
    exec 9>&-
    return 0
}

# Подключается в скриптах-владельцах операции: если скрипт вышел через die или
# set -e, не дойдя до vsm_oplock_end, журнал не должен врать «running» вечно.
function vsm_oplock_install_trap() {
    trap '_vsm_oplock_on_exit' EXIT
}

function _vsm_oplock_on_exit() {
    if [ "${VSM_OPLOCK_DEPTH:-0}" -gt 0 ] && [ "${VSM_OPLOCK_PID:-}" = "$$" ]; then
        local note="${VSM_OPLOCK_EXIT_NOTE:-операция прервана до подтверждения результата}"
        vsm_oplock_end failed "$note"
    fi
}
