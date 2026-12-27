"""Проверяемые релизы VSM: подпись, SHA256, обновление, откат и грязное дерево."""

import json
import os
import re
import shutil
import stat
import subprocess
from pathlib import Path

import pytest

pytestmark = pytest.mark.skipif(
    not all(shutil.which(x) for x in ("bash", "git", "ssh-keygen", "python3", "gzip", "sha256sum")),
    reason="нужны bash, git, ssh-keygen, python3, gzip, sha256sum (Linux)",
)

ROOT = Path(__file__).resolve().parents[1]

GIT_ENV = {
    "GIT_AUTHOR_NAME": "VSM test",
    "GIT_AUTHOR_EMAIL": "vsm-test@example.invalid",
    "GIT_COMMITTER_NAME": "VSM test",
    "GIT_COMMITTER_EMAIL": "vsm-test@example.invalid",
    "GIT_CONFIG_NOSYSTEM": "1",
}


def run(cmd, cwd, env=None, check=True):
    e = os.environ.copy()
    e.update(GIT_ENV)
    if env:
        e.update(env)
    r = subprocess.run(cmd, cwd=cwd, env=e, text=True, capture_output=True, timeout=120)
    if check and r.returncode != 0:
        raise AssertionError(f"{cmd!r} failed ({r.returncode})\nSTDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}")
    return r


@pytest.fixture
def release_env(tmp_path):
    if not shutil.which("bash") or not shutil.which("git"):
        pytest.skip("нужен Linux с bash и git")
    key = tmp_path / "signing-key"
    run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "vsm-test", "-f", str(key)], cwd=tmp_path)
    pub = " ".join(run(["ssh-keygen", "-y", "-f", str(key)], cwd=tmp_path).stdout.split()[:2])
    signer = "vsm-release " + pub

    src = tmp_path / "src"
    src.mkdir()
    run(["git", "init", "-q", "-b", "main"], cwd=src)
    for rel in ("vsm", "install.sh", "tools/vsm-ops.sh", "tools/vsm-selfupdate.sh",
                "tools/make-release.sh", "lib/common.sh", "lib/oplock.sh",
                "lib/selfupdate.sh"):
        dst = src / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / rel, dst)
        if rel.endswith(".sh") or rel == "vsm":
            dst.chmod(dst.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    # В тестовом репозитории доверяем сгенерированному здесь ключу, а не
    # боевому: иначе make-release справедливо откажется подписывать чужым ключом.
    pub_b64 = pub.split()[1]
    for rel in ("lib/selfupdate.sh", "install.sh"):
        p = src / rel
        text = p.read_text(encoding="utf-8")
        assert "AAAAC3NzaC1lZDI1NTE5AAAAIPF3K1CrDjt4okSXAYBuFX6m79YVeLVCS7DYoTvcc096" in text
        p.write_text(text.replace(
            "AAAAC3NzaC1lZDI1NTE5AAAAIPF3K1CrDjt4okSXAYBuFX6m79YVeLVCS7DYoTvcc096", pub_b64
        ), encoding="utf-8")
    (src / "README.md").write_text("fixture v1\n", encoding="utf-8")
    (src / ".gitignore").write_text(".dsh-tmp/\n", encoding="utf-8")
    run(["git", "add", "-A"], cwd=src)
    run(["git", "commit", "-q", "-m", "v1"], cwd=src)
    run(["git", "tag", "-a", "v1.0.0", "-m", "release v1.0.0"], cwd=src)
    feed1 = tmp_path / "feed1"
    feed1.mkdir()
    run(["bash", "tools/make-release.sh", "v1.0.0", "--out", str(feed1), "--key", str(key)], cwd=src)

    target = tmp_path / "target"
    run(["git", "clone", "-q", str(src), str(target)], cwd=tmp_path)
    run(["git", "-C", str(target), "checkout", "-q", "-B", "main", "v1.0.0"], cwd=tmp_path)

    def new_release(version, mutate=None, out_name=None):
        (src / "README.md").write_text(f"fixture {version}\n", encoding="utf-8")
        if mutate:
            mutate(src)
        run(["git", "add", "-A"], cwd=src)
        run(["git", "commit", "-q", "-m", version], cwd=src)
        tag = "v" + version
        run(["git", "tag", "-a", tag, "-m", "release " + tag], cwd=src)
        feed = tmp_path / (out_name or ("feed-" + version))
        feed.mkdir(exist_ok=True)
        run(["bash", "tools/make-release.sh", tag, "--out", str(feed), "--key", str(key)], cwd=src)
        return feed

    env = {
        "VSM_ROOT": str(target),
        "VSM_RELEASE_URL": "file://" + str(feed1),
        "VSM_RELEASE_ALLOWED_SIGNERS": signer,
        "VSM_RELEASE_STATE": str(tmp_path / "state" / "release.json"),
        "VSM_SELFUPDATE_BACKUP_DIR": str(tmp_path / "backups"),
        "VSM_SELFUPDATE_TMP_PARENT": str(tmp_path / "tmp"),
        "VSM_SELFUPDATE_SKIP_SYMLINK_CHECK": "1",
        "VSM_OPLOCK_LOCK": str(tmp_path / "oplock" / "op.lock"),
        "VSM_OPLOCK_DIR": str(tmp_path / "oplock" / "ops"),
        "GIT_AUTHOR_NAME": GIT_ENV["GIT_AUTHOR_NAME"],
        "GIT_AUTHOR_EMAIL": GIT_ENV["GIT_AUTHOR_EMAIL"],
        "GIT_COMMITTER_NAME": GIT_ENV["GIT_COMMITTER_NAME"],
        "GIT_COMMITTER_EMAIL": GIT_ENV["GIT_COMMITTER_EMAIL"],
    }
    return {"tmp": tmp_path, "src": src, "target": target, "feed1": feed1, "key": key,
            "signer": signer, "env": env, "new_release": new_release}


def sh(script, env, cwd):
    return run(["bash", "-c", script], cwd=cwd, env=env, check=False)


def test_check_and_apply_signed_release(release_env):
    e = release_env
    feed = e["new_release"]("1.1.0")
    env = dict(e["env"], VSM_RELEASE_URL="file://" + str(feed))
    target = e["target"]
    old = run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip()
    r = sh(". lib/selfupdate.sh\nvsm_selfupdate_check", env, target)
    assert r.returncode == 0, r.stderr
    assert "VSM_SU_VERSION" not in r.stdout  # только код возврата
    r = sh(". lib/selfupdate.sh\nvsm_selfupdate_check; rc=$?; echo \"RC=$rc V=$VSM_SU_VERSION T=$VSM_SU_TAG C=$VSM_SU_COMMIT\"", env, target)
    assert "RC=0 V=1.1.0 T=v1.1.0" in r.stdout
    assert r.stdout.strip().split()[-1].startswith("C=")
    commit = r.stdout.strip().split()[-1][2:]
    r = sh(". lib/selfupdate.sh\nvsm_selfupdate_apply", env, target)
    assert r.returncode == 0, r.stdout + r.stderr
    assert run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip() == commit
    assert old != commit
    assert run(["git", "status", "--porcelain"], cwd=target).stdout.strip() == ""
    state = e["tmp"] / "state" / "release.json"
    text = state.read_text(encoding="utf-8")
    assert '"tag": "v1.1.0"' in text and commit in text
    assert "подпись" not in r.stderr or "не подтверждена" not in r.stderr
    # Повторное применение идемпотентно и ничего не ломает.
    r2 = sh(". lib/selfupdate.sh\nvsm_selfupdate_apply", env, target)
    assert r2.returncode == 0
    assert "уже на релизе" in r2.stdout
    assert run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip() == commit


def test_release_manifest_timestamp_is_single_commit_date(release_env):
    e = release_env
    doc = json.loads((e["feed1"] / "release.json").read_text(encoding="utf-8"))
    assert re.fullmatch(
        r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}", doc["released_at"]
    ), doc["released_at"]


def test_tampered_manifest_is_rejected(release_env):
    e = release_env
    feed = e["new_release"]("1.1.1")
    manifest = feed / "release.json"
    manifest.write_text(manifest.read_text(encoding="utf-8").replace('"v1.1.1"', '"v1.1.2"'), encoding="utf-8")
    env = dict(e["env"], VSM_RELEASE_URL="file://" + str(feed))
    target = e["target"]
    head = run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip()
    r = sh(". lib/selfupdate.sh\nvsm_selfupdate_check", env, target)
    assert r.returncode == 2
    assert "подпись" in r.stderr.lower()
    r = sh(". lib/selfupdate.sh\nvsm_selfupdate_apply", env, target)
    assert r.returncode != 0
    assert run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip() == head


def test_tampered_bundle_is_rejected_by_sha256(release_env):
    e = release_env
    feed = e["new_release"]("1.1.2")
    bundle = next(feed.glob("*.bundle"))
    bundle.write_bytes(bundle.read_bytes() + b"tamper")
    env = dict(e["env"], VSM_RELEASE_URL="file://" + str(feed))
    target = e["target"]
    head = run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip()
    r = sh(". lib/selfupdate.sh\nvsm_selfupdate_apply", env, target)
    assert r.returncode != 0
    assert "SHA256" in r.stderr
    assert run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip() == head


def test_dirty_tree_needs_flag_and_is_backed_up(release_env):
    e = release_env
    feed = e["new_release"]("1.1.3")
    env = dict(e["env"], VSM_RELEASE_URL="file://" + str(feed))
    target = e["target"]
    (target / "README.md").write_text("my local change\n", encoding="utf-8")
    (target / "notes.txt").write_text("untracked note\n", encoding="utf-8")
    head = run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip()
    r = sh(". lib/selfupdate.sh\nvsm_selfupdate_apply", env, target)
    assert r.returncode != 0
    assert "незакоммиченные" in r.stderr
    assert run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip() == head
    assert (target / "README.md").read_text(encoding="utf-8") == "my local change\n"
    assert (target / "notes.txt").exists()
    # С --allow-dirty — обновляемся, предварительно сохранив изменения.
    r = sh(". lib/selfupdate.sh\nvsm_selfupdate_apply --allow-dirty", env, target)
    assert r.returncode == 0, r.stdout + r.stderr
    backups = list((e["tmp"] / "backups").glob("*"))
    assert len(backups) == 1
    b = backups[0]
    assert (b / "changes.patch").read_text(encoding="utf-8").find("my local change") >= 0
    assert (b / "status.txt").read_text(encoding="utf-8").find("notes.txt") >= 0
    assert (b / "untracked.tar.gz").exists()
    assert (target / "README.md").read_text(encoding="utf-8") == "fixture 1.1.3\n"
    assert not (target / "notes.txt").exists()


def test_broken_release_rolls_back(release_env):
    e = release_env
    feed = e["new_release"]("1.2.0")
    env = dict(e["env"], VSM_RELEASE_URL="file://" + str(feed))
    target = e["target"]
    head_before = run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip()
    # Сломаем vsm в статье релиза уже после сборки: манифест и bundle при этом
    # остаются подлинными, а проверка bash -n после reset обязана не пропустить.
    r = sh(". lib/selfupdate.sh\nvsm_selfupdate_apply", env, target)
    assert r.returncode == 0
    assert run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip() != head_before

    # Следующий релиз с синтаксической ошибкой в vsm должен откатиться.
    def break_vsm(src):
        (src / "vsm").write_text("#!/bin/bash\nif then\n", encoding="utf-8")

    # new_release создаёт коммит от src (он сейчас на главной после 1.2.0).
    # Переключаем целевую копию на 1.2.0 — HEAD и тег совпадают с src.
    feed2 = e["new_release"]("1.3.0", mutate=break_vsm)
    env2 = dict(env, VSM_RELEASE_URL="file://" + str(feed2))
    cur = run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip()
    r = sh(". lib/selfupdate.sh\nvsm_selfupdate_apply", env2, target)
    assert r.returncode != 0
    assert "откат" in r.stderr.lower() or "откат" in r.stdout.lower()
    assert run(["git", "rev-parse", "HEAD"], cwd=target).stdout.strip() == cur
    assert run(["git", "status", "--porcelain"], cwd=target).stdout.strip() == ""
    journal = e["tmp"] / "oplock" / "ops" / "current.json"
    if journal.exists():
        assert "rolled_back" in journal.read_text(encoding="utf-8")


def test_make_release_rejects_foreign_key(release_env):
    e = release_env
    other = e["tmp"] / "other-key"
    run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "other", "-f", str(other)], cwd=e["tmp"])
    out = e["tmp"] / "foreign-feed"
    r = run(["bash", "tools/make-release.sh", "v1.0.0", "--out", str(out), "--key", str(other)],
            cwd=e["src"], check=False)
    assert r.returncode != 0
    assert "не соответствует закреплённому" in r.stderr
    assert not (out / "release.json.sig").exists()


def test_pinned_release_key_is_same_in_installer_and_updater():
    import re
    a = (ROOT / "lib/selfupdate.sh").read_text(encoding="utf-8")
    b = (ROOT / "install.sh").read_text(encoding="utf-8")
    m1 = re.search(r'VSM_RELEASE_ALLOWED_SIGNERS="\$\{VSM_RELEASE_ALLOWED_SIGNERS:-vsm-release ([^}"]+)\}"', a)
    m2 = re.search(r"VSM_ALLOWED_SIGNER='vsm-release ([^']+)'", b)
    assert m1 and m2, "не найден закреплённый ключ подписи"
    assert m1.group(1) == m2.group(1)
    assert m1.group(1).startswith("ssh-ed25519 AAAA")


def test_helper_scripts_are_executable_in_git():
    """Установщик делает chmod +x; git не должен после этого считать дерево грязным."""
    expected = (
        ".githooks/pre-commit",
        "tools/leak-guard.py",
        "tools/make-release.sh",
        "tools/vsm-ops.sh",
        "tools/vsm-selfupdate.sh",
    )
    if not (ROOT / ".git").exists():
        pytest.skip("исходники без git-метаданных")
    lines = run(["git", "ls-files", "-s", "--", *expected], cwd=ROOT).stdout.splitlines()
    modes = {}
    for line in lines:
        if "\t" not in line:
            continue
        meta, path = line.split("\t", 1)
        modes[path] = meta.split()[0]
    missing = [path for path in expected if modes.get(path) != "100755"]
    assert not missing, "скрипты не отмечены исполняемыми в git: %s" % ", ".join(missing)
