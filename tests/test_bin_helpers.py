"""Guard test: every Home/.local/bin shell script follows the canonical skeleton."""

import pathlib
import re

import pytest

BIN = pathlib.Path(__file__).resolve().parents[1] / "Home/.local/bin"
EXEMPT = {"xdg-open", "codium.sh"}

CANONICAL = {
    "has": 'has() { command -v -- "$1" &> /dev/null; }',
    "log": "log() { printf '\\e[34m::\\e[0m %s\\n' \"$*\" >&2; }",
    "warn": "warn() { printf '\\e[33mWARN:\\e[0m %s\\n' \"$*\" >&2; }",
    "die": 'die() { printf \'\\e[31mERROR:\\e[0m %s\\n\' "$1" >&2 && exit "${2:-1}"; }',
}

DEF_RE = re.compile(r"^\s*(?:function\s+)?(has|log|warn|die)\s*(?:\(\))?\s*\{")


def _scripts():
    files = [p for p in BIN.iterdir() if p.suffix == ".sh" or p.name == "xsudo"]
    return sorted(p for p in files if p.name not in EXEMPT)


def _lines(path):
    return path.read_text(encoding="utf-8").splitlines()


@pytest.mark.parametrize("path", _scripts(), ids=lambda p: p.name)
def test_helpers_are_canonical(path):
    for line in _lines(path):
        m = DEF_RE.match(line)
        if m:
            assert line == CANONICAL[m.group(1)], (
                f"{path.name}: non-canonical {m.group(1)}"
            )


@pytest.mark.parametrize("path", _scripts(), ids=lambda p: p.name)
def test_strict_mode(path):
    assert "set -euo pipefail" in _lines(path)


@pytest.mark.parametrize("path", _scripts(), ids=lambda p: p.name)
def test_defines_main(path):
    assert any(re.match(r"^main\s*\(\)\s*\{", ln) for ln in _lines(path))


@pytest.mark.parametrize("path", _scripts(), ids=lambda p: p.name)
def test_last_code_line_runs_main(path):
    code = [ln for ln in _lines(path) if ln.strip() and not ln.lstrip().startswith("#")]
    assert code[-1] == 'main "$@"'
