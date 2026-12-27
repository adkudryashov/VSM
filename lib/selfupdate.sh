# shellcheck shell=bash
# Проверяемые релизы и самообновление VSM.
#
# Источник истины — подписанный release.json в GitHub Releases, а не ветка
# origin/main. В манифесте закреплены коммит и SHA256 архива, git-bundle и
# install.sh. Подпись проверяется публичным ключом ниже через
# `ssh-keygen -Y verify`; приватный ключ в репозитории не хранится.

VSM_ROOT="${VSM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
VSM_SELFUPDATE_REPO="${VSM_SELFUPDATE_REPO:-adkudryashov/VSM}"
_VSM_SU_DEFAULT_BASE="https://github.com/${VSM_SELFUPDATE_REPO}/releases/latest/download"
VSM_RELEASE_URL="${VSM_RELEASE_URL:-$_VSM_SU_DEFAULT_BASE}"
VSM_SELFUPDATE_BACKUP_DIR="${VSM_SELFUPDATE_BACKUP_DIR:-/var/backups/vsm/selfupdate}"
VSM_SELFUPDATE_TMP_PARENT="${VSM_SELFUPDATE_TMP_PARENT:-${TMPDIR:-/tmp}}"
VSM_RELEASE_STATE="${VSM_RELEASE_STATE:-${VSM_ETC_DIR:-/etc/vsm}/release.json}"
VSM_RELEASE_ALLOWED_SIGNERS="${VSM_RELEASE_ALLOWED_SIGNERS:-vsm-release ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPF3K1CrDjt4okSXAYBuFX6m79YVeLVCS7DYoTvcc096}"

VSM_SU_VERSION=""
VSM_SU_TAG=""
VSM_SU_COMMIT=""
VSM_SU_CURRENT=""
VSM_SU_ERROR=""
_VSM_SU_LAST_ERROR=""

function _vsm_su_error() {
    _VSM_SU_LAST_ERROR="$*"
    VSM_SU_ERROR="$*"
    printf '❌ %s\n' "$*" >&2
}

function _vsm_su_download() { # URL DEST
    local url="$1" dest="$2"
    case "$url" in
        file://*)
            cp -- "${url#file://}" "$dest" 2>/dev/null
            return $?
        ;;
        https://*)
            curl -fsSL --proto '=https' --proto-redir '=https' \
                --retry 3 --max-time 120 "$url" -o "$dest" 2>/dev/null
            return $?
            ;;
        *)
            _vsm_su_error "Недопустимый адрес релиза: $url (ожидается https://)"
            return 1
            ;;
    esac
}

function _vsm_su_release_base() { # [tag] → печатает URL каталога релиза
    local tag="${1:-}"
    if [ -n "${VSM_RELEASE_URL_TAG_BASE:-}" ] && [ -n "$tag" ]; then
        printf '%s/%s\n' "${VSM_RELEASE_URL_TAG_BASE%/}" "$tag"
    elif [ -n "$tag" ] && [ "$VSM_RELEASE_URL" = "$_VSM_SU_DEFAULT_BASE" ]; then
        printf 'https://github.com/%s/releases/download/%s\n' "$VSM_SELFUPDATE_REPO" "$tag"
    else
        printf '%s\n' "${VSM_RELEASE_URL%/}"
    fi
}

function _vsm_su_parse_manifest() { # FILE → задаёт VSM_SU_* из проверенного манифеста
    local file="$1" ver tag commit archive bundle installer sha_a sha_b sha_i
    local parsed
    parsed="$(python3 - "$file" <<'PY'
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
)" || { _vsm_su_error "${parsed:-release.json: разбор не удался}"; return 1; }
    IFS=$'\t' read -r ver tag commit archive bundle installer sha_a sha_b sha_i <<< "$parsed"
    VSM_SU_VERSION="$ver"
    VSM_SU_TAG="$tag"
    VSM_SU_COMMIT="$commit"
    _VSM_SU_ARCHIVE="$archive"
    _VSM_SU_BUNDLE="$bundle"
    _VSM_SU_INSTALLER="$installer"
    _VSM_SU_SHA_ARCHIVE="$sha_a"
    _VSM_SU_SHA_BUNDLE="$sha_b"
    _VSM_SU_SHA_INSTALLER="$sha_i"
    return 0
}

# Скачать manifest + подпись из каталога релиза, проверить подпись и разобрать.
function _vsm_su_fetch_release() { # BASE WORKDIR
    local base="$1" work="$2"
    _VSM_SU_LAST_ERROR=""
    if ! command -v ssh-keygen >/dev/null 2>&1; then
        _vsm_su_error "Нет ssh-keygen (пакет openssh-client) — подпись релиза не проверить"
        return 1
    fi
    if ! _vsm_su_download "$base/release.json" "$work/release.json"; then
        _vsm_su_error "Не скачать манифест релиза: $base/release.json"
        return 1
    fi
    if ! _vsm_su_download "$base/release.json.sig" "$work/release.json.sig"; then
        _vsm_su_error "Не скачать подпись релиза: $base/release.json.sig"
        return 1
    fi
    printf '%s\n' "$VSM_RELEASE_ALLOWED_SIGNERS" > "$work/allowed_signers" 2>/dev/null || {
        _vsm_su_error "Не записать список доверенных ключей во временный каталог"
        return 1
    }
    if ! ssh-keygen -Y verify -f "$work/allowed_signers" -I vsm-release -n vsm-release \
            -s "$work/release.json.sig" < "$work/release.json" >/dev/null 2>&1; then
        _vsm_su_error "Подпись release.json не подтверждена доверенным ключом VSM — обновление отклонено"
        return 1
    fi
    if ! _vsm_su_parse_manifest "$work/release.json"; then
        return 1
    fi
    return 0
}

# 0 — есть доступный релиз; 1 — уже установлен; 2 — проверить не удалось.
function vsm_selfupdate_check() {
    local work cur base
    VSM_SU_ERROR=""
    _VSM_SU_LAST_ERROR=""
    if ! mkdir -p "$VSM_SELFUPDATE_TMP_PARENT" 2>/dev/null; then
        _vsm_su_error "Не подготовить временный каталог: $VSM_SELFUPDATE_TMP_PARENT"
        return 2
    fi
    work="$(mktemp -d "$VSM_SELFUPDATE_TMP_PARENT/vsm-check.XXXXXX")" || {
        _vsm_su_error "Не создать временный каталог для проверки обновления"
        return 2
    }
    base="$(_vsm_su_release_base "")"
    if ! _vsm_su_fetch_release "$base" "$work"; then
        rm -rf "$work"
        return 2
    fi
    cur="$(git -C "$VSM_ROOT" rev-parse HEAD 2>/dev/null || true)"
    VSM_SU_CURRENT="$cur"
    rm -rf "$work"
    if [ "$cur" = "$VSM_SU_COMMIT" ]; then
        return 1
    fi
    return 0
}

function _vsm_su_validate() { # ROOT EXPECTED_COMMIT
    local root="$1" expect="$2" head bad=0 f
    head="$(git -C "$root" rev-parse HEAD 2>/dev/null || true)"
    [ "$head" = "$expect" ] || { _vsm_su_error "После обновления HEAD=$head, ожидался $expect"; return 1; }
    if [ -n "$(git -C "$root" status --porcelain --untracked-files=normal 2>/dev/null)" ]; then
        _vsm_su_error "После обновления в $root остались изменения рабочего дерева"
        return 1
    fi
    [ -r "$root/lib/common.sh" ] || { _vsm_su_error "После обновления нет lib/common.sh"; return 1; }
    [ -r "$root/lib/oplock.sh" ] || { _vsm_su_error "После обновления нет lib/oplock.sh"; return 1; }
    [ -r "$root/tools/vsm-ops.sh" ] || { _vsm_su_error "После обновления нет tools/vsm-ops.sh"; return 1; }
    [ -x "$root/vsm" ] || { _vsm_su_error "После обновления vsm не исполняемый"; return 1; }
    [ -x "$root/install.sh" ] || { _vsm_su_error "После обновления install.sh не исполняемый"; return 1; }
    while IFS= read -r -d '' f; do
        [ -f "$root/$f" ] || continue
        if ! bash -n "$root/$f" 2>/dev/null; then
            _vsm_su_error "Синтаксис не прошёл: $f"
            bad=1
            break
        fi
    done < <(git -C "$root" ls-files -z -- '*.sh' vsm)
    [ "$bad" -eq 0 ] || return 1
    if [ "${VSM_SELFUPDATE_SKIP_SYMLINK_CHECK:-0}" != "1" ] \
       && { [ -e /usr/local/bin/vsm ] || [ -L /usr/local/bin/vsm ]; }; then
        if [ "$(readlink -f /usr/local/bin/vsm 2>/dev/null)" != "$(readlink -f "$root/vsm" 2>/dev/null)" ]; then
            _vsm_su_error "/usr/local/bin/vsm указывает не на $root/vsm"
            return 1
        fi
    fi
    return 0
}

function _vsm_su_write_state() { # TAG VERSION COMMIT OLD_HEAD
    local tag="$1" ver="$2" commit="$3" old="$4" dir
    dir="$(dirname "$VSM_RELEASE_STATE")"
    mkdir -p "$dir" 2>/dev/null || { _vsm_su_error "Не создать каталог состояния $dir"; return 1; }
    python3 - "$VSM_RELEASE_STATE" "$tag" "$ver" "$commit" "$old" "$VSM_RELEASE_ALLOWED_SIGNERS" <<'PY' || { _vsm_su_error "Не записать состояние релиза: $VSM_RELEASE_STATE"; return 1; }
import datetime
import json
import os
import sys

path, tag, ver, commit, old, signer = sys.argv[1:]
doc = {
    "schema": 1,
    "tag": tag,
    "version": ver,
    "commit": commit,
    "previous_head": old,
    "installed_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "signature": "ssh-keygen -Y verify, namespace vsm-release",
    "allowed_signer": signer,
}
tmp = path + ".tmp." + str(os.getpid())
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(doc, f, ensure_ascii=False, indent=2)
    f.write("\n")
    f.flush()
    os.fsync(f.fileno())
os.chmod(tmp, 0o644)
os.replace(tmp, path)
PY
}

function _vsm_su_make_dirty_backup() { # печатает путь резервной копии
    local root="$1" dir stamp
    stamp="$(date +%Y%m%d-%H%M%S 2>/dev/null || echo now)-$$"
    dir="$VSM_SELFUPDATE_BACKUP_DIR/$stamp"
    ( umask 077; mkdir -p "$dir" ) || { _vsm_su_error "Не создать каталог резервной копии $dir"; return 1; }
    git -C "$root" status --porcelain > "$dir/status.txt" 2>/dev/null || return 1
    git -C "$root" diff HEAD --binary > "$dir/changes.patch" 2>/dev/null || return 1
    if [ -n "$(git -C "$root" ls-files --others --exclude-standard 2>/dev/null)" ]; then
        ( cd "$root" && git ls-files --others --exclude-standard -z | tar --null -T - -czf "$dir/untracked.tar.gz" ) \
            || _vsm_su_error "Не сохранить неотслеживаемые файлы в $dir"
    fi
    printf '%s\n' "$dir"
}

function _vsm_su_restore_dirty() { # BACKUP_DIR
    local b="$1" root="$2"
    [ -n "$b" ] && [ -d "$b" ] || return 0
    if [ -s "$b/changes.patch" ]; then
        git -C "$root" apply --binary "$b/changes.patch" >/dev/null 2>&1 || return 1
    fi
    if [ -s "$b/untracked.tar.gz" ]; then
        tar -xzf "$b/untracked.tar.gz" -C "$root" 2>/dev/null || return 1
    fi
    return 0
}

function _vsm_su_rollback() { # OLD_HEAD BACKUP_DIR
    local old="$1" backup="$2" root="$VSM_ROOT"
    if ! git -C "$root" reset --hard "$old" >/dev/null 2>&1; then
        return 1
    fi
    _vsm_su_restore_dirty "$backup" "$root" || return 1
    [ "$(git -C "$root" rev-parse HEAD 2>/dev/null)" = "$old" ] || return 1
    return 0
}

function _vsm_su_fail_locked() { # MESSAGE — завершить текущую операцию как failed
    _vsm_su_error "$1"
    vsm_oplock_end failed "$1"
}

# Применить проверенный релиз. Замок берётся внутри; если вызывающий уже держит
# замок (меню VSM), сработает реентерабельность.
function vsm_selfupdate_apply() {
    local allow_dirty=0 version="" arg work="" base="" rc=0
    local old_head="" commit="" tag="" ver="" backup="" applied=0 why="" got=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --allow-dirty) allow_dirty=1 ;;
            --version)
                shift
                version="${1:-}"
                [ -n "$version" ] || { _vsm_su_error "--version требует тег, например v1.2.3"; return 1; }
                ;;
            --version=*)
                version="${1#--version=}"
                [ -n "$version" ] || { _vsm_su_error "--version требует тег, например v1.2.3"; return 1; }
                ;;
            *)
                _vsm_su_error "Неизвестный аргумент самообновления: $1"
                return 1
                ;;
        esac
        shift
    done
    if ! declare -F vsm_oplock_begin >/dev/null 2>&1; then
        # shellcheck source=oplock.sh
        . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/oplock.sh"
    fi
    vsm_oplock_begin "selfupdate" "VSM ${version:-последняя}" || return 1

    mkdir -p "$VSM_SELFUPDATE_TMP_PARENT" 2>/dev/null
    work="$(mktemp -d "$VSM_SELFUPDATE_TMP_PARENT/vsm-update.XXXXXX")" || {
        _vsm_su_fail_locked "Не создать временный каталог для обновления"
        return 1
    }
    base="$(_vsm_su_release_base "$version")"
    if ! _vsm_su_fetch_release "$base" "$work"; then
        _vsm_su_fail_locked "${_VSM_SU_LAST_ERROR:-релиз не проверен}"
        rm -rf "$work"
        return 1
    fi
    commit="$VSM_SU_COMMIT"; tag="$VSM_SU_TAG"; ver="$VSM_SU_VERSION"
    old_head="$(git -C "$VSM_ROOT" rev-parse HEAD 2>/dev/null || true)"
    if [ -z "$old_head" ]; then
        _vsm_su_fail_locked "$VSM_ROOT не является git-репозиторием"
        rm -rf "$work"; return 1
    fi
    if [ "$commit" = "$old_head" ]; then
        printf '✓ VSM уже на релизе %s (%s)\n' "$tag" "${commit:0:12}"
        vsm_oplock_end success "уже установлена"
        rm -rf "$work"
        return 0
    fi

    local dirty
    dirty="$(git -C "$VSM_ROOT" status --porcelain --untracked-files=normal 2>/dev/null || true)"
    if [ -n "$dirty" ] && [ "$allow_dirty" -ne 1 ]; then
        _vsm_su_fail_locked "Есть незакоммиченные изменения — обновитесь с --allow-dirty, они уйдут в резервную копию"
        rm -rf "$work"
        return 1
    fi
    if [ -n "$dirty" ]; then
        backup="$(_vsm_su_make_dirty_backup "$VSM_ROOT")" || {
            _vsm_su_fail_locked "Не удалось сохранить локальные изменения — обновление отменено"
            rm -rf "$work"; return 1
        }
        printf '  локальные изменения сохранены: %s\n' "$backup"
    fi

    if ! _vsm_su_download "$base/$_VSM_SU_BUNDLE" "$work/$_VSM_SU_BUNDLE"; then
        _vsm_su_fail_locked "Не скачать git-bundle релиза: $base/$_VSM_SU_BUNDLE"
        rm -rf "$work"; return 1
    fi
    got="$(sha256sum "$work/$_VSM_SU_BUNDLE" 2>/dev/null | awk '{print $1}')"
    if [ "$got" != "$_VSM_SU_SHA_BUNDLE" ]; then
        _vsm_su_fail_locked "SHA256 git-bundle не совпал с подписанным manifest"
        rm -rf "$work"; return 1
    fi
    if ! git -C "$VSM_ROOT" fetch -q "$work/$_VSM_SU_BUNDLE" \
            "+refs/tags/$tag:refs/vsm/release" >/dev/null 2>&1; then
        _vsm_su_fail_locked "Не удалось загрузить объекты релиза из проверенного bundle"
        rm -rf "$work"; return 1
    fi
    got="$(git -C "$VSM_ROOT" rev-parse "refs/vsm/release^{commit}" 2>/dev/null || true)"
    if [ "$got" != "$commit" ]; then
        _vsm_su_fail_locked "Коммит релиза в bundle ($got) не совпал с manifest ($commit)"
        rm -rf "$work"; return 1
    fi

    applied=1
    if ! git -C "$VSM_ROOT" reset --hard "$commit" >/dev/null 2>&1; then
        why="git reset --hard не выполнен"
    elif [ -n "$backup" ] && ! git -C "$VSM_ROOT" clean -fdq >/dev/null 2>&1; then
        # Неотслеживаемые файлы уже лежат в untracked.tar.gz: убираем их,
        # иначе проверка нового релиза увидит грязное дерево.
        why="не удалось убрать неотслеживаемые файлы после резервного копирования"
    elif ! _vsm_su_validate "$VSM_ROOT" "$commit"; then
        why="проверка после обновления не прошла"
    elif ! _vsm_su_write_state "$tag" "$ver" "$commit" "$old_head"; then
        why="не записалось состояние релиза"
    fi
    if [ -n "$why" ]; then
        printf '⚠  %s — возвращаю прежний код.\n' "$why" >&2
        if _vsm_su_rollback "$old_head" "$backup"; then
            _vsm_su_error "$why; выполнен откат на ${old_head:0:12}"
            vsm_oplock_end rolled_back "откат на ${old_head:0:12} после ошибки: $why"
            if [ -n "$backup" ]; then
                printf '  локальные изменения возвращены из %s\n' "$backup"
            fi
        else
            _vsm_su_error "$why; ОТКАТ НЕ ПОДТВЕРЖДЁН — проверьте $VSM_ROOT вручную"
            vsm_oplock_end rollback_unverified "откат не подтверждён: $why"
        fi
        rm -rf "$work"
        return 1
    fi

    vsm_oplock_end success "обновлено до $tag"
    printf '✓ VSM обновлён: %s (%s)\n' "$tag" "${commit:0:12}"
    printf '  подпись release.json проверена; исходник — проверенный git-bundle\n'
    if [ -n "$backup" ]; then
        printf '  прежние локальные изменения сохранены: %s\n' "$backup"
    fi
    rm -rf "$work"
    return 0
}
