#!/bin/bash
set -euo pipefail

# ======================================================================
# СБОРКА ПОДПИСАННОГО РЕЛИЗА VSM
#
#   VSM_RELEASE_SIGNING_KEY=/path/to/private-key \
#       bash tools/make-release.sh vX.Y.Z [--out DIR] [--key FILE]
#
# Тег должен уже существовать и указывать на HEAD чистого рабочего дерева.
# Скрипт собирает детерминированный архив, git-bundle и install.sh, пишет
# manifest release.json, подписывает его Ed25519-ключом (ssh-keygen -Y sign)
# и кладёт рядом SHA256SUMS. Приватный ключ в репозиторий не попадает.
# ======================================================================

VSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
TAG=""
OUT=""
KEY="${VSM_RELEASE_SIGNING_KEY:-${HOME:-/root}/.vsm/release-signing-key}"

function die() { printf '❌ %s\n' "$*" >&2; exit 1; }
function say() { printf '%s\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --out) shift; [ $# -gt 0 ] || die "--out требует каталог"; OUT="$1" ;;
        --key) shift; [ $# -gt 0 ] || die "--key требует файл"; KEY="$1" ;;
        --key=*) KEY="${1#--key=}" ;;
        -h|--help) sed -n '3,15p' "${BASH_SOURCE[0]}"; exit 0 ;;
        -*) die "Неизвестный ключ: $1" ;;
        *)
            [ -z "$TAG" ] || die "Лишний аргумент: $1"
            TAG="$1"
            ;;
    esac
    shift
done
[ -n "$TAG" ] || die "Укажите тег релиза: bash tools/make-release.sh vX.Y.Z"
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]] || die "Тег должен выглядеть как vX.Y.Z (получено: $TAG)"
VERSION="${TAG#v}"
OUT="${OUT:-$VSM_ROOT/.dsh-tmp/release/$TAG}"

command -v git >/dev/null 2>&1 || die "Нет git"
command -v python3 >/dev/null 2>&1 || die "Нет python3"
command -v ssh-keygen >/dev/null 2>&1 || die "Нет ssh-keygen (openssh-client)"
command -v gzip >/dev/null 2>&1 || die "Нет gzip"
[ -f "$KEY" ] || die "Нет приватного ключа подписи: $KEY (задайте VSM_RELEASE_SIGNING_KEY или --key)"
chmod 600 "$KEY" 2>/dev/null || true

cd "$VSM_ROOT"
[ -d .git ] || die "$VSM_ROOT не git-репозиторий"
[ -z "$(git status --porcelain --untracked-files=normal)" ] || die "Рабочее дерево должно быть чистым: сначала закоммитьте изменения (тег ставится на HEAD)"
tag_commit="$(git rev-parse -q --verify "refs/tags/$TAG^{commit}" 2>/dev/null || true)"
[ -n "$tag_commit" ] || die "Тег $TAG не найден. Создайте его на нужном коммите: git tag -a $TAG -m 'release $TAG'"
head_commit="$(git rev-parse HEAD)"
[ "$tag_commit" = "$head_commit" ] || die "Тег $TAG указывает на ${tag_commit:0:12}, а HEAD — на ${head_commit:0:12}; релиз собирается только с HEAD"

mkdir -p "$OUT" || die "Не создать каталог релиза: $OUT"
ARCHIVE="vsm-$TAG.tar.gz"
BUNDLE="vsm-$TAG.bundle"
INSTALLER="install.sh"
say "Сборка релиза $TAG из ${tag_commit:0:12}…"

# Архив — из объектов git, а не из рабочего дерева: так в него не попадёт
# ничего лишнего. gzip -n убирает время генерации.
git archive --format=tar --prefix="vsm-$TAG/" "$TAG" | gzip -n > "$OUT/$ARCHIVE"
# В bundle кладём HEAD и тег: по нему можно и клонировать чисто, и обновить
# существующий репозиторий. Проверяем целостность bundle сразу.
git bundle create "$OUT/$BUNDLE" HEAD "refs/tags/$TAG" >/dev/null
git bundle verify "$OUT/$BUNDLE" >/dev/null 2>&1 || die "git bundle не прошёл verify"
git show "$TAG:install.sh" > "$OUT/$INSTALLER"
chmod 755 "$OUT/$INSTALLER"

# Для аннотированного тега `git show $TAG` печатает сам объект тега (с
# сообщением и подписью), а не коммит. Манифесту нужна дата коммита.
RELEASED_AT="$(git show -s --format=%cI "${TAG}^{commit}")"
python3 - "$OUT" "$TAG" "$VERSION" "$tag_commit" "$RELEASED_AT" "$ARCHIVE" "$BUNDLE" "$INSTALLER" <<'PY'
import hashlib
import json
import os
import sys

out, tag, version, commit, released, archive, bundle, installer = sys.argv[1:]
names = {"archive": archive, "bundle": bundle, "installer": installer}
sha = {}
sizes = {}
for key, name in names.items():
    path = os.path.join(out, name)
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    sha[name] = h.hexdigest()
    sizes[name] = os.path.getsize(path)
doc = {
    "schema": 1,
    "name": "vsm",
    "version": version,
    "tag": tag,
    "commit": commit,
    "released_at": released,
    "archive": archive,
    "bundle": bundle,
    "installer": installer,
    "sha256": sha,
    "sizes": sizes,
}
with open(os.path.join(out, "release.json"), "w", encoding="utf-8", newline="\n") as f:
    json.dump(doc, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY

rm -f "$OUT/release.json.sig"
# Ключ, которым подписываем, должен совпадать с закреплённым в
# lib/selfupdate.sh. Иначе релиз соберётся, но установщики и обновление его
# отклонят — лучше узнать об этом здесь, до публикации.
PUB_RAW="$(ssh-keygen -y -f "$KEY" 2>/dev/null)" || die "Не получить публичный ключ из $KEY"
# Комментарий ключа в allowed_signers не нужен; сравниваем и пишем только
# тип и base64-часть.
PUB="$(printf '%s\n' "$PUB_RAW" | awk 'NF >= 2 {print $1 " " $2; exit}')"
[ -n "$PUB" ] || die "Пустой публичный ключ"
PINNED_PUB="$(bash -c 'set -e; source "$1"; printf "%s\n" "${VSM_RELEASE_ALLOWED_SIGNERS#vsm-release }"' _ "$VSM_ROOT/lib/selfupdate.sh")" \
    || die "Не прочитать закреплённый публичный ключ из lib/selfupdate.sh"
[ "$PUB" = "$PINNED_PUB" ] || die "Приватный ключ не соответствует закреплённому в lib/selfupdate.sh публичному ключу — релиз не подписываю"
ssh-keygen -Y sign -f "$KEY" -n vsm-release "$OUT/release.json" >/dev/null 2>"$OUT/.sign.err" \
    || { cat "$OUT/.sign.err" >&2; rm -f "$OUT/.sign.err"; die "ssh-keygen не подписал release.json"; }
rm -f "$OUT/.sign.err"
[ -s "$OUT/release.json.sig" ] || die "Подпись release.json.sig не появилась"

# Самопроверка тем же способом, каким её делает lib/selfupdate.sh.
printf 'vsm-release %s\n' "$PUB" > "$OUT/.allowed_signers"
ssh-keygen -Y verify -f "$OUT/.allowed_signers" -I vsm-release -n vsm-release \
    -s "$OUT/release.json.sig" < "$OUT/release.json" >/dev/null 2>&1 \
    || { rm -f "$OUT/.allowed_signers"; die "Подпись release.json не прошла самопроверку"; }
rm -f "$OUT/.allowed_signers"

(
    cd "$OUT"
    sha256sum "$ARCHIVE" "$BUNDLE" "$INSTALLER" release.json release.json.sig > SHA256SUMS
)
say "✓ Релиз собран в $OUT"
say "  commit: ${tag_commit:0:12}"
say "  файлы: $ARCHIVE, $BUNDLE, $INSTALLER, release.json, release.json.sig, SHA256SUMS"
say "  публичный ключ (для сверки с lib/selfupdate.sh):"
say "  $PUB"
say ""
say "Дальше: прикрепите файлы к GitHub Release $TAG (без приватного ключа!),"
say "затем на сервере: bash tools/vsm-selfupdate.sh apply"
