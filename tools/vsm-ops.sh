#!/bin/bash
set -uo pipefail

# Журнал операций VSM: что выполнялось, чем закончилось и что делать с
# оборванной операцией.
#   bash tools/vsm-ops.sh status    показать последнюю операцию
#   bash tools/vsm-ops.sh resolve   пометить оборванную операцию abandoned

VSM_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/oplock.sh
source "$VSM_ROOT/lib/oplock.sh"
_vsm_oplock_init_paths
JF="$(_vsm_oplock_journal)"

function status_cmd() {
    if [ ! -f "$JF" ]; then
        echo "Активных операций VSM нет."
        return 0
    fi
    python3 - "$JF" <<'PY'
import datetime
import json
import os
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as f:
        d = json.load(f)
except Exception as e:
    print("Журнал операций не читается: %s" % e)
    sys.exit(1)

pid = int(d.get("pid") or 0)
alive = False
if pid > 0:
    try:
        os.kill(pid, 0)
        alive = True
    except OSError:
        alive = False

print("Операция:     %s %s" % (d.get("op", "?"), ("(" + d["detail"] + ")") if d.get("detail") else ""))
print("Состояние:    %s" % d.get("status", "?"))
print("PID:          %s (%s)" % (pid, "процесс существует" if alive else "процесса нет"))
print("Начало:       %s" % d.get("started_at", "?"))
print("Обновлено:    %s" % d.get("updated_at", "?"))
if d.get("branch") or d.get("head"):
    print("Git:          %s @ %s" % (d.get("branch", "?"), (d.get("head") or "?")[:12]))
if d.get("note"):
    print("Примечание:   %s" % d["note"])
if d.get("status") == "running":
    if alive:
        print("\nОперация ещё выполняется — ничего не трогайте до её окончания.")
    else:
        print("\nПроцесс уже не существует, а результат не подтверждён.")
        print("Проверьте состояние сервера, затем: bash tools/vsm-ops.sh resolve")
PY
}

function resolve_cmd() {
    if [ ! -f "$JF" ]; then
        echo "Журнала операций нет — разбирать нечего."
        return 0
    fi
    mkdir -p "$(dirname "$VSM_OPLOCK_LOCK")" "$VSM_OPLOCK_DIR" 2>/dev/null || {
        echo "❌ Не удалось подготовить каталог замка." >&2
        return 1
    }
    exec 9>"$VSM_OPLOCK_LOCK" || { echo "❌ Не открыть замок операций." >&2; return 1; }
    if ! flock -n 9; then
        exec 9>&-
        echo "❌ Прямо сейчас идёт другая операция VSM — разбирать журнал нельзя." >&2
        return 1
    fi
    python3 - "$JF" <<'PY'
import datetime
import json
import os
import sys

path = sys.argv[1]
try:
    with open(path, encoding="utf-8") as f:
        d = json.load(f)
except Exception as e:
    print("Журнал не читается: %s" % e)
    sys.exit(1)
if d.get("status") != "running":
    print("Оборванных операций нет: последняя в состоянии %s." % d.get("status"))
    sys.exit(0)
pid = int(d.get("pid") or 0)
if pid > 0:
    try:
        os.kill(pid, 0)
        print("Процесс PID %s ещё существует — операция может идти. Не трогаю." % pid)
        sys.exit(1)
    except OSError:
        pass
d["status"] = "abandoned"
d["updated_at"] = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
note = "операцию прервали; результат отмечен как неподтверждённый"
d["note"] = (d.get("note") + "; " + note) if d.get("note") else note
tmp = path + ".tmp." + str(os.getpid())
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(d, f, ensure_ascii=False, indent=2)
    f.write("\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
print("Оборванная операция помечена как abandoned. Проверьте результат вручную.")
PY
    local rc=$?
    exec 9>&-
    return "$rc"
}

case "${1:-status}" in
    status) status_cmd ;;
    resolve) resolve_cmd ;;
    -h|--help) sed -n '3,9p' "${BASH_SOURCE[0]}" ;;
    *) echo "Неизвестная команда: $1. Использование: $0 [status|resolve]" >&2; exit 2 ;;
esac
