"""Fuzz public-guard, post-command JSON escaping, and plugin manifest validation with Atheris.

python3 tests/fuzz_parsers.py CORPUS_DIR -max_total_time=60
"""

from __future__ import annotations

import atexit
import functools
import http.server
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import tomllib
from pathlib import Path
from typing import TYPE_CHECKING

import atheris

if TYPE_CHECKING:
    from types import ModuleType

ROOT = Path(__file__).resolve().parent.parent
GUARD_SCRIPT = ROOT / "scripts" / "public-guard.sh"
HOOK_SCRIPT = ROOT / "hooks" / "post-command"
BASH = shutil.which("bash") or "/bin/bash"
CANARY = "LB_FUZZ_CANARY_9821"
CANARY_KEY = "lbw_ingest_example_key_for_tests"


def clean_text(raw: str) -> str:
    return raw.replace("\x00", "")


@functools.lru_cache(maxsize=1)
def _load_validator_module() -> ModuleType:
    spec = importlib.util.spec_from_file_location(
        "validate_plugin",
        ROOT / "tests" / "validate_plugin.py",
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("unable to load validate_plugin.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class _IntakeState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.bodies: list[str] = []


class _IntakeServer:
    def __init__(self) -> None:
        self.state = _IntakeState()
        state = self.state

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length).decode("utf-8", errors="replace")
                with state.lock:
                    state.bodies.append(body)
                payload = b'{"ok":true}'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def log_message(self, format_str: str, *args: object) -> None:
                _ = (format_str, args)

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = int(self.server.server_address[1])
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.min_bin_dir = tempfile.TemporaryDirectory(prefix="lb-fuzz-bin-")
        min_bin = Path(self.min_bin_dir.name)
        for cmd in ("bash", "curl", "date", "mktemp", "rm"):
            resolved = shutil.which(cmd)
            if resolved:
                (min_bin / cmd).symlink_to(resolved)
        atexit.register(self.close)

    def drain_bodies(self) -> list[str]:
        with self.state.lock:
            bodies = list(self.state.bodies)
            self.state.bodies.clear()
        return bodies

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.min_bin_dir.cleanup()


@functools.lru_cache(maxsize=1)
def get_intake() -> _IntakeServer:
    return _IntakeServer()


def fuzz_public_guard(provider: atheris.FuzzedDataProvider) -> None:
    include_canary = provider.ConsumeBool()
    payload = clean_text(provider.ConsumeUnicodeNoSurrogates(2048))
    if include_canary:
        payload = f"{payload}\n{CANARY}\n"

    with tempfile.TemporaryDirectory() as tmp:
        payload_file = Path(tmp) / "payload.txt"
        payload_file.write_text(payload, encoding="utf-8")
        env = os.environ.copy()
        env["PUBLIC_GUARD_TERMS"] = f"test\t={CANARY}"
        env.pop("PUBLIC_GUARD_TERMS_FILE", None)
        result = subprocess.run(
            [BASH, str(GUARD_SCRIPT), "text", f"payload={payload_file}"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
            timeout=10,
        )
        assert CANARY not in result.stdout, "canary leaked to stdout"
        assert CANARY not in result.stderr, "canary leaked to stderr"
        if include_canary:
            assert result.returncode == 1, f"canary missed: rc={result.returncode}"
        else:
            assert result.returncode in (0, 1), f"guard error: rc={result.returncode}"


def fuzz_post_command(provider: atheris.FuzzedDataProvider) -> None:
    intake = get_intake()
    intake.drain_bodies()
    branch = clean_text(provider.ConsumeUnicodeNoSurrogates(256))
    label = clean_text(provider.ConsumeUnicodeNoSurrogates(256))
    pipeline = clean_text(provider.ConsumeUnicodeNoSurrogates(128))
    commit = clean_text(provider.ConsumeUnicodeNoSurrogates(128))
    exit_status = str(provider.ConsumeIntInRange(-1, 255))
    use_invalid_env = provider.ConsumeBool()

    with tempfile.TemporaryDirectory() as tmp:
        marker = Path(tmp) / "marker"
        env = {
            "PATH": intake.min_bin_dir.name,
            "HOME": tmp,
            "TMPDIR": tmp,
            "FUZZ_MARKER": str(marker),
            "BUILDKITE_PLUGIN_LOGBREW_SERVICE": "fuzz-service",
            "BUILDKITE_PLUGIN_LOGBREW_ENVIRONMENT": clean_text(provider.ConsumeUnicodeNoSurrogates(32))
            if use_invalid_env
            else "ci",
            "BUILDKITE_PLUGIN_LOGBREW_API_URL": f"http://127.0.0.1:{intake.port}",
            "BUILDKITE_PLUGIN_LOGBREW_FAIL_ON_ERROR": "true",
            "LOGBREW_SERVER_API_KEY": CANARY_KEY,
            "BUILDKITE_COMMAND_EXIT_STATUS": exit_status,
            "BUILDKITE_BRANCH": branch,
            "BUILDKITE_LABEL": label,
            "BUILDKITE_PIPELINE_SLUG": pipeline,
            "BUILDKITE_COMMIT": commit,
            "BUILDKITE_JOB_ID": "job-fuzz",
        }
        result = subprocess.run(
            [BASH, str(HOOK_SCRIPT)],
            env=env,
            capture_output=True,
            text=True,
            check=False,
            timeout=10,
        )
        assert not marker.exists(), "hook executed unexpected command"
        assert CANARY_KEY not in result.stdout, "ingest key leaked to stdout"
        assert CANARY_KEY not in result.stderr, "ingest key leaked to stderr"
        assert result.returncode in (0, 1), f"hook error: rc={result.returncode}"
        for body in intake.drain_bodies():
            parsed = json.loads(body)
            assert isinstance(parsed, dict)
            assert isinstance(parsed.get("events"), list)


def fuzz_manifest_and_toml(provider: atheris.FuzzedDataProvider) -> None:
    toml_text = clean_text(provider.ConsumeUnicodeNoSurrogates(1024))
    try:
        parsed_toml = tomllib.loads(toml_text)
    except tomllib.TOMLDecodeError:
        pass
    else:
        assert isinstance(parsed_toml, dict)

    json_text = clean_text(provider.ConsumeUnicodeNoSurrogates(1024))
    try:
        candidate = json.loads(json_text)
    except json.JSONDecodeError:
        return
    validator = _load_validator_module()
    try:
        config_schema = validator.validate_plugin_manifest(candidate)
    except (AssertionError, TypeError):
        return
    try:
        validator.validate_config_instance(candidate, config_schema, "fuzz")
    except (AssertionError, TypeError):
        pass


def test_one_input(data: bytes) -> None:
    provider = atheris.FuzzedDataProvider(data)
    target = provider.ConsumeIntInRange(0, 2)
    if target == 0:
        fuzz_public_guard(provider)
    elif target == 1:
        fuzz_post_command(provider)
    else:
        fuzz_manifest_and_toml(provider)


if __name__ == "__main__":
    atheris.Setup(sys.argv, test_one_input)
    atheris.Fuzz()
