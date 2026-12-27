"""
Учётные данные MTProxyL-Panel 1.5.3+ (lib/panels.sh).

Установщик панели сохраняет url_base, логин и пароль в
/root/.mtproxyl-panel-admin.json (0600). VSM читает оттуда только три
известных поля для экранов «Доступы и домены» и «Учётные данные стека».
Все пути временные: настоящий файл на сервере не читается.
"""
import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
pytestmark = pytest.mark.skipif(not shutil.which("bash"), reason="нужен bash")


def _bash_has_python3():
    return subprocess.run(["bash", "-c", "command -v python3"],
                          capture_output=True).returncode == 0


needs_python3 = pytest.mark.skipif(not _bash_has_python3(),
                                   reason="в bash недоступен python3")


def call(tmp_path, script, admin_file=None):
    env = dict(os.environ)
    if admin_file is not None:
        env["MTPL_PANEL_ADMIN_FILE"] = str(admin_file)
    else:
        env.pop("MTPL_PANEL_ADMIN_FILE", None)
    lib = (ROOT / "lib").as_posix()
    r = subprocess.run(["bash", "-c", f'. "{lib}/panels.sh"\n' + script],
                       env=env, capture_output=True, text=True)
    return r.returncode, r.stdout, r.stderr


def admin_file(tmp_path, data):
    p = tmp_path / "mtproxyl-panel-admin.json"
    p.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    return p


@needs_python3
def test_читает_три_поля_без_изменений(tmp_path):
    values = {
        "url_base": "https://adk.egevad.se/9b0c9b0c9b0c9b0c9b0c9b0c9b0c827/",
        "username": "admin\\user",
        "password": " p@ss&\\word ",
    }
    p = admin_file(tmp_path, dict(values, installed_at="2026-12-27"))
    for key, want in values.items():
        rc, out, err = call(tmp_path, f"mtpl_panel_cred {key}", p)
        assert rc == 0, err
        assert out == want
        assert err == ""


@needs_python3
@pytest.mark.parametrize("content", [
    None,                       # файла нет
    "",                         # пустой
    "{not json",                # битый JSON
    "[]",                       # не объект
])
def test_нет_файла_или_битый_json(tmp_path, content):
    p = tmp_path / "mtproxyl-panel-admin.json"
    if content is not None:
        p.write_text(content, encoding="utf-8")
    rc, out, err = call(tmp_path, "mtpl_panel_cred password", p)
    assert rc == 1
    assert out == ""
    assert err == ""


@needs_python3
@pytest.mark.parametrize("data", [
    {"url_base": 123},
    {"url_base": ""},
    {"url_base": None},
    {"username": "admin"},
])
def test_пустое_или_нестроковое_поле(tmp_path, data):
    p = admin_file(tmp_path, data)
    rc, out, err = call(tmp_path, "mtpl_panel_cred url_base", p)
    assert rc == 1
    assert out == ""
    assert err == ""


@needs_python3
def test_неизвестный_ключ_не_читается(tmp_path):
    p = admin_file(tmp_path, {"password": "secret123"})
    rc, out, err = call(tmp_path, "mtpl_panel_cred installed_at", p)
    assert rc == 1
    assert out == ""
    assert err == ""


@needs_python3
def test_вывод_скрывает_пароль_до_раскрытия(tmp_path):
    p = admin_file(tmp_path, {
        "url_base": "https://adk.egevad.se/secret-path/",
        "username": "admin",
        "password": "p@ss\\word",
    })
    stubs = (
        "ui_pad() { printf '%s' \"$1\"; }\n"
        "ui_kv() { printf 'KV|%s|%s\\n' \"$1\" \"$2\"; }\n"
        "C_NAME=''; C_SECRET=''; NC=''; C_DESC=''\n"
        "_addr_clean() { printf '%s' \"$1\"; }\n"
        "_secret_clean() { printf '%s' \"$1\"; }\n"
    )
    rc, out, err = call(tmp_path, stubs + "mtpl_panel_show_credentials 0", p)
    assert rc == 0, err
    assert "https://adk.egevad.se/secret-path/" in out
    assert "admin" in out
    assert "p@ss" not in out
    assert "скрыт, показать — P" in out

    rc, out, err = call(tmp_path, stubs + "mtpl_panel_show_credentials 1 20", p)
    assert rc == 0, err
    assert "p@ss\\word" in out
    assert "скрыт" not in out


@needs_python3
def test_без_файла_вывод_возвращает_ошибку(tmp_path):
    rc, out, err = call(
        tmp_path,
        "mtpl_panel_show_credentials 0; echo RC=$?",
        tmp_path / "нет-такого-файла.json")
    assert rc == 0, err
    assert out == "RC=1\n"
