"""Операционный замок VSM: один долгий шаг за раз и разбор оборванных."""

import os
import shutil
import subprocess
import time
from pathlib import Path

import pytest

pytestmark = pytest.mark.skipif(
    not shutil.which("bash") or not shutil.which("flock") or not shutil.which("python3"),
    reason="нужны bash, flock и python3 (Linux)",
)

ROOT = Path(__file__).resolve().parents[1]


@pytest.fixture
def env(tmp_path):
    e = os.environ.copy()
    e["VSM_OPLOCK_LOCK"] = str(tmp_path / "op.lock")
    e["VSM_OPLOCK_DIR"] = str(tmp_path / "ops")
    e["TMPDIR"] = str(tmp_path)
    return e


def bash(script, e, **kw):
    return subprocess.run(
        ["bash", "-c", ". lib/oplock.sh\n" + script],
        cwd=ROOT, env=e, text=True, capture_output=True, timeout=30, **kw,
    )


def test_begin_writes_running_journal(env, tmp_path):
    r = bash('vsm_oplock_begin demo "тест" || exit 9\nvsm_oplock_end success', env)
    assert r.returncode == 0, r.stderr
    journal = (tmp_path / "ops" / "current.json").read_text(encoding="utf-8")
    assert '"op": "demo"' in journal
    assert '"status": "success"' in journal


def test_second_process_is_refused_while_first_holds(env, tmp_path):
    holder = subprocess.Popen(
        ["bash", "-c", '. lib/oplock.sh\nvsm_oplock_begin hold || exit 1\necho READY\nsleep 5\nvsm_oplock_end success'],
        cwd=ROOT, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    assert holder.stdout.readline().strip() == "READY"
    try:
        r = bash("vsm_oplock_begin second", env)
        assert r.returncode != 0
        assert "уже выполняется" in r.stderr
    finally:
        holder.terminate()
        holder.wait(timeout=10)


def test_nested_begin_end_keep_outer_lock(env, tmp_path):
    r = bash(
        "vsm_oplock_begin outer || exit 1\n"
        "vsm_oplock_begin inner || exit 1\n"
        "vsm_oplock_end success; python3 -c 'import json; print(json.load(open(\"" + str(tmp_path / "ops" / "current.json") + "\"))[\"status\"])'\n"
        "vsm_oplock_end success",
        env,
    )
    assert r.returncode == 0, r.stderr
    assert "running" in r.stdout
    assert '"status": "success"' in (tmp_path / "ops" / "current.json").read_text(encoding="utf-8")


def test_killed_process_leaves_stale_then_resolve(env, tmp_path):
    holder = subprocess.Popen(
        ["bash", "-c", '. lib/oplock.sh\nvsm_oplock_begin crash || exit 1\necho READY\nsleep 60'],
        cwd=ROOT, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    assert holder.stdout.readline().strip() == "READY"
    holder.kill()
    holder.wait(timeout=10)
    time.sleep(0.2)
    r = bash("vsm_oplock_begin next", env)
    assert r.returncode != 0
    assert "не завершена" in r.stderr
    st = subprocess.run(["bash", "tools/vsm-ops.sh", "status"], cwd=ROOT, env=env, text=True, capture_output=True)
    assert st.returncode == 0
    assert "процесса нет" in st.stdout
    res = subprocess.run(["bash", "tools/vsm-ops.sh", "resolve"], cwd=ROOT, env=env, text=True, capture_output=True)
    assert res.returncode == 0, res.stderr
    assert '"status": "abandoned"' in (tmp_path / "ops" / "current.json").read_text(encoding="utf-8")
    r = bash("vsm_oplock_begin next", env)
    assert r.returncode == 0, r.stderr


def test_terminal_journal_does_not_block_next(env):
    assert bash("vsm_oplock_begin one && vsm_oplock_end failed 'ошибка'", env).returncode == 0
    r = bash("vsm_oplock_begin two", env)
    assert r.returncode == 0, r.stderr
    assert '"op": "two"' in Path(env["VSM_OPLOCK_DIR"], "current.json").read_text(encoding="utf-8")
