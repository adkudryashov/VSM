#!/usr/bin/env python3
"""Поиск секретов и приватных ключей в файлах, попадающих в git.

Запуск:
    python3 tools/leak-guard.py            # все отслеживаемые git файлы
    python3 tools/leak-guard.py --staged   # только добавленные/изменённые в индексе

Исключения — только осознанные, с причиной, в .leak-guard-allowlist:
    <glob пути>\t<правило>\t<причина>
Правило `*` допустимо, но причина всё равно обязательна. Значения секретов
никогда не печатаются: только путь, номер строки и имя правила/переменной.
"""
from __future__ import annotations

import argparse
import fnmatch
import re
import subprocess
import sys
from pathlib import Path

MAX_BYTES = 5 * 1024 * 1024
PLACEHOLDER = re.compile(
    r"^(?:$|\$\{.*\}|\$[A-Za-z_][A-Za-z0-9_]*|<.*>|%\(.*\)s|"
    r"example|placeholder|changeme|change_me|your[_-].*|xxxx+|\*+|\.\.\.|"
    r"test|dummy|fake|redacted|none|null|true|false|yes|no|on|off|"
    r"re_[a-z0-9_]+|@[A-Za-z0-9_]+@)$",
    re.IGNORECASE,
)

PATTERNS = [
    ("private-key", re.compile(r"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----")),
    ("github-token", re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b")),
    ("aws-access-key", re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b")),
    ("telegram-bot-token", re.compile(r"\b\d{8,10}:[A-Za-z0-9_-]{30,}\b")),
    ("slack-token", re.compile(r"\bxox[abprs]-[A-Za-z0-9-]{10,}\b")),
    ("google-api-key", re.compile(r"\bAIza[0-9A-Za-z_-]{35}\b")),
]
ASSIGN = re.compile(
    r"^\s*(?:export\s+)?([A-Za-z0-9_.-]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_KEY|APIKEY|"
    r"PRIVATE_KEY|SIGNING_KEY|WEBHOOK|DSN|DATABASE_URL)[A-Za-z0-9_.-]*)\s*[:=]\s*(.*)$",
    re.IGNORECASE,
)
ENV_FILE = re.compile(r"(^|/)\.env(\.[^/]+)?$")


def git(*args: str) -> bytes:
    return subprocess.check_output(["git", *args], stderr=subprocess.DEVNULL)


def norm(path: str) -> str:
    return path.replace("\\", "/")


def load_allowlist(path: Path) -> list[tuple[str, str, str]]:
    entries: list[tuple[str, str, str]] = []
    if not path.exists():
        return entries
    for n, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = raw.split("\t")
        if len(parts) != 3 or not all(p.strip() for p in parts):
            sys.exit(f"{path}:{n}: нужен формат <glob>\\t<правило>\\t<причина>")
        entries.append((norm(parts[0].strip()), parts[1].strip(), parts[2].strip()))
    return entries


def allowed(entries: list[tuple[str, str, str]], path: str, rule: str) -> bool:
    for glob, r, _ in entries:
        if (r == "*" or r == rule) and fnmatch.fnmatchcase(path, glob):
            return True
    return False


def scan_text(path: str, text: str) -> list[tuple[str, int, str]]:
    out: list[tuple[str, int, str]] = []
    for n, line in enumerate(text.splitlines(), 1):
        for rule, rx in PATTERNS:
            if rx.search(line):
                out.append((path, n, rule))
        m = ASSIGN.match(line)
        if m:
            key, raw_val = m.group(1), m.group(2).strip()
            # Только литералы. Присваивания вида token=settings.BOT_TOKEN,
            # password = (old[i] ...), has_token = bool(...) — код, не секрет.
            if re.match(r"^(?:FAKE|TEST|DUMMY|SAMPLE|EXAMPLE)_", key, re.IGNORECASE):
                raw_val = ""
            if re.search(r"(?:^|_)(?:name|id|path|file|url|uri|enabled|enable|use|using)$", key, re.IGNORECASE):
                raw_val = ""
            if re.match(r"^has_", key, re.IGNORECASE):
                raw_val = ""
            if raw_val.startswith(("(", "[", "{")) or "(" in raw_val:
                raw_val = ""
            # Пути к файлам ключей в документации и командах — не содержимое ключа.
            if raw_val.startswith(("~/", "/", "./", "../", "$HOME/", "${HOME}/", "file://")):
                raw_val = ""
            val = raw_val.split()[0] if raw_val else ""
            val = val.strip("'\"`;,")
            if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+", val):
                val = ""
            if len(val) >= 8 and not PLACEHOLDER.match(val) and not val.startswith("$"):
                # Если это короткое слово без цифр/спецсимволов, похожее на
                # русское/английское слово-заглушку, тоже не считаем секретом.
                if re.search(r"[0-9_\-:/@.+=]", val) or len(val) >= 20:
                    out.append((path, n, f"secret-assignment({key})"))
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--staged", action="store_true", help="сканировать индекс (git diff --cached)")
    ap.add_argument("--allowlist", type=Path, default=None,
                    help="путь к файлу исключений (по умолчанию .leak-guard-allowlist рядом с репозиторием)")
    args = ap.parse_args()

    default_allow = Path(__file__).resolve().parents[1] / ".leak-guard-allowlist"
    allow_path = args.allowlist or default_allow
    allow = load_allowlist(allow_path)
    allow_errors: list[str] = []
    for glob, rule, reason in allow:
        if not reason.strip():
            allow_errors.append(f"пустая причина в исключении {glob} / {rule}")
    if allow_errors:
        for e in allow_errors:
            print("❌ leak-guard allowlist: " + e, file=sys.stderr)
        return 2

    try:
        if args.staged:
            names = [p.decode("utf-8", "replace") for p in git("diff", "--cached", "--name-only",
                     "--diff-filter=ACMR", "-z").split(b"\0") if p]
        else:
            names = [p.decode("utf-8", "replace") for p in git("ls-files", "-z").split(b"\0") if p]
    except Exception as e:
        print(f"❌ leak-guard: не удалось получить список файлов от git: {e}", file=sys.stderr)
        return 2

    findings: list[tuple[str, int, str]] = []
    scanned = 0
    for name in names:
        name = norm(name)
        skip_reason = None
        if ENV_FILE.search(name) and not re.search(r"\.(example|sample|template)$", name):
            findings.append((name, 0, "env-file"))
        try:
            if args.staged:
                data = git("show", f":{name}")
            else:
                data = Path(name).read_bytes()
        except Exception:
            continue
        if len(data) > MAX_BYTES or b"\0" in data[:8192]:
            continue
        text = data.decode("utf-8", "replace")
        scanned += 1
        for path, line, rule in scan_text(name, text):
            base_rule = rule.split("(", 1)[0]
            if allowed(allow, path, base_rule) or allowed(allow, path, rule):
                continue
            findings.append((path, line, rule))

    # Исключения только для точных правил: если файл в allowlist под `*`,
    # это тоже явное решение, но в отчёте показываем только реальные находки.
    if findings:
        print("❌ leak-guard: возможные секреты/утечки:", file=sys.stderr)
        for path, line, rule in findings:
            if line:
                print(f"  {path}:{line}: {rule}", file=sys.stderr)
            else:
                print(f"  {path}: {rule}", file=sys.stderr)
        print(f"Проверено файлов: {scanned}; замечаний: {len(findings)}.", file=sys.stderr)
        print("Если это осознанная заглушка/тест — добавьте строку в .leak-guard-allowlist с причиной.", file=sys.stderr)
        return 1
    print(f"✓ leak-guard: проверено файлов {scanned}, замечаний нет")
    return 0


if __name__ == "__main__":
    sys.exit(main())
