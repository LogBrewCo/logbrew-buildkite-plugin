#!/usr/bin/env python3
"""Validate plugin.yml against Buildkite plugin rules and check README YAML examples."""

from __future__ import annotations

import importlib
import importlib.util
import json
import pathlib
import re
import shutil
import subprocess
import sys


def load_yaml(text: str) -> object:
    if importlib.util.find_spec("yaml") is not None:
        yaml_mod = importlib.import_module("yaml")
        return yaml_mod.safe_load(text)
    ruby_bin = shutil.which("ruby") or "/usr/bin/ruby"
    proc = subprocess.run(
        [ruby_bin, "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.safe_load(STDIN.read))"],
        input=text,
        text=True,
        capture_output=True,
        check=True,
    )
    return json.loads(proc.stdout)


def validate_plugin_manifest(manifest: object) -> dict[str, object]:
    if not isinstance(manifest, dict):
        raise TypeError("plugin.yml root must be a mapping")

    for field in ("name", "description", "author"):
        value = manifest.get(field)
        if not isinstance(value, str) or not value.strip():
            raise AssertionError(f"plugin.yml missing non-empty string field '{field}'")

    if not re.match(r"^https?://", str(manifest["author"])):
        raise AssertionError("plugin.yml 'author' must be an http(s) URL")

    requirements = manifest.get("requirements")
    if not isinstance(requirements, list) or not all(isinstance(r, str) and r for r in requirements):
        raise AssertionError("plugin.yml 'requirements' must be a list of non-empty strings")

    config = manifest.get("configuration")
    if not isinstance(config, dict):
        raise TypeError("plugin.yml missing 'configuration' object")
    if config.get("additionalProperties") is not False:
        raise AssertionError("plugin.yml configuration.additionalProperties must be false")

    props = config.get("properties")
    if not isinstance(props, dict) or not props:
        raise AssertionError("plugin.yml configuration.properties must be a non-empty mapping")

    expected_props = {
        "service": "string",
        "environment": "string",
        "api-url": "string",
        "api-key-env": "string",
        "capture-on": "string",
        "fail-on-error": "boolean",
    }
    if set(props.keys()) != set(expected_props.keys()):
        raise AssertionError(
            f"unexpected configuration properties: {sorted(props.keys())} != {sorted(expected_props.keys())}"
        )

    for key, expected_type in expected_props.items():
        schema = props[key]
        if not isinstance(schema, dict):
            raise TypeError(f"property '{key}' schema must be a mapping")
        if schema.get("type") != expected_type:
            raise AssertionError(f"property '{key}' must have type '{expected_type}'")
        if not isinstance(schema.get("description"), str) or not schema["description"].strip():
            raise AssertionError(f"property '{key}' must have a description")

    if config.get("required") != ["service"]:
        raise AssertionError("configuration.required must be ['service']")
    if props["capture-on"].get("enum") != ["all", "failure"]:
        raise AssertionError("capture-on enum must be ['all', 'failure']")

    return config


def validate_config_instance(instance: object, config_schema: dict[str, object], source: str) -> None:
    if not isinstance(instance, dict):
        raise TypeError(f"{source}: plugin config must be a mapping")

    props = config_schema["properties"]
    if not isinstance(props, dict):
        raise TypeError("configuration.properties must be a mapping")
    required = config_schema.get("required", [])
    if not isinstance(required, list):
        raise TypeError("configuration.required must be a list")

    for req in required:
        if req not in instance:
            raise AssertionError(f"{source}: missing required property '{req}'")

    for key, value in instance.items():
        if key not in props:
            raise AssertionError(f"{source}: unknown property '{key}' (additionalProperties is false)")
        prop = props[key]
        prop_type = prop["type"]
        if prop_type == "string":
            if not isinstance(value, str):
                raise AssertionError(f"{source}: property '{key}' must be string")
            if "minLength" in prop and len(value) < prop["minLength"]:
                raise AssertionError(f"{source}: property '{key}' shorter than minLength")
            if "pattern" in prop and not re.search(prop["pattern"], value):
                raise AssertionError(f"{source}: property '{key}' does not match {prop['pattern']}")
            if "enum" in prop and value not in prop["enum"]:
                raise AssertionError(f"{source}: property '{key}' not in {prop['enum']}")
        elif prop_type == "boolean":
            if not isinstance(value, bool):
                raise AssertionError(f"{source}: property '{key}' must be boolean")


def validate_readme_examples(readme_text: str, config_schema: dict[str, object]) -> int:
    blocks = re.findall(r"```yaml\n(.*?)```", readme_text, flags=re.DOTALL)
    if not blocks:
        raise AssertionError("README.md must contain at least one YAML pipeline example")

    checked = 0
    for idx, block in enumerate(blocks, start=1):
        doc = load_yaml(block)
        if not isinstance(doc, dict) or not isinstance(doc.get("steps"), list):
            continue
        for step in doc["steps"]:
            if not isinstance(step, dict):
                continue
            for plugin in step.get("plugins", []):
                if not isinstance(plugin, dict):
                    continue
                for plugin_id, plugin_cfg in plugin.items():
                    if "logbrew" in str(plugin_id).lower():
                        validate_config_instance(
                            plugin_cfg, config_schema, f"README.md YAML block #{idx} ({plugin_id})"
                        )
                        checked += 1

    if checked == 0:
        raise AssertionError("README.md has no LogBrew plugin examples in YAML blocks")
    return checked


def main() -> int:
    root = pathlib.Path(__file__).resolve().parent.parent
    manifest = load_yaml((root / "plugin.yml").read_text(encoding="utf-8"))
    config_schema = validate_plugin_manifest(manifest)

    hook = root / "hooks" / "post-command"
    if not hook.is_file():
        raise AssertionError("hooks/post-command is missing")
    if not (hook.stat().st_mode & 0o111):
        raise AssertionError("hooks/post-command must be executable")

    readme_text = (root / "README.md").read_text(encoding="utf-8")
    examples = validate_readme_examples(readme_text, config_schema)

    props = config_schema["properties"]
    if not isinstance(props, dict):
        raise TypeError("configuration.properties must be a mapping")
    for key in props:
        if f"`{key}`" not in readme_text:
            raise AssertionError(f"README.md does not document option '{key}'")

    print(f"plugin.yml valid; {examples} README example(s) validated against schema")
    return 0


if __name__ == "__main__":
    sys.exit(main())
