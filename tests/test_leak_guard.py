"""leak-guard: находит секреты и не шумит на обычный код."""
import importlib.util
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("leak_guard", ROOT / "tools" / "leak-guard.py")
lg = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(lg)


def test_flags_obvious_secrets():
    text = "\n".join([
        'TELEMT_SECRET="0123456789abcdef0123456789abcdef"',
        'password = "hunter2!"',
        "TOKEN=ghp_" + "A" * 36,
        "-----BEGIN " + "OPENSSH PRIVATE KEY-----",
    ])
    rules = [rule for _, _, rule in lg.scan_text("x", text)]
    assert any(r.startswith("secret-assignment(TELEMT_SECRET)") for r in rules)
    assert any(r.startswith("secret-assignment(password)") for r in rules)
    assert "github-token" in rules
    assert "private-key" in rules


def test_does_not_flag_code_references_and_paths():
    text = "\n".join([
        "token=settings.COMBINED_BOT_TOKEN",
        'token_name="COMBINED_BOT_TOKEN"',
        "has_token = bool(settings.RU_CHECK_TOKEN)",
        "password = (old[i].get('settings') or {}).get('password')",
        "VSM_RELEASE_SIGNING_KEY=~/.vsm/release-signing-key",
        "VSM_RELEASE_SIGNING_KEY=/path/to/private-key",
        "FAKE_TOKEN = '123456789:" + "A" * 35 + "'",
    ])
    rules = [rule for _, _, rule in lg.scan_text("x", text)]
    assert rules == ["telegram-bot-token"]


def test_placeholder_values_are_ignored():
    text = "\n".join([
        "API_KEY=example",
        "SECRET=changeme",
        "PASSWORD=<redacted>",
        "TOKEN=$BOT_TOKEN",
    ])
    assert lg.scan_text("x", text) == []


def test_allowlist_requires_reason(tmp_path):
    p = tmp_path / "allow"
    p.write_text("tests/x.py\ttelegram-bot-token\t\n", encoding="utf-8")
    try:
        lg.load_allowlist(p)
    except SystemExit:
        pass
    else:
        raise AssertionError("пустая причина должна отклоняться")
