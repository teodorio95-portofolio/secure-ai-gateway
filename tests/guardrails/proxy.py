"""Render the two Argo CD profiles and run an isolated LiteLLM process."""

import os
import socket
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from hashlib import sha256
from importlib.metadata import version
from pathlib import Path

import requests
import yaml

ROOT = Path(__file__).resolve().parents[2]
MASTER_KEY = "sk-" + os.urandom(24).hex()


def render(profile):
    app = yaml.safe_load((ROOT / profile / "litellm.yaml").read_text())
    source = app["spec"]["sources"][0]
    helm = source["helm"]
    command = [
        "helm", "template", helm["releaseName"], source["path"],
        "--namespace", app["spec"]["destination"]["namespace"],
    ]
    for path in helm["valueFiles"]:
        command.extend(["-f", path.removeprefix("$sag/")])
    result = subprocess.run(
        command, cwd=ROOT, capture_output=True, text=True, timeout=15, check=True
    )
    manifests = list(yaml.safe_load_all(result.stdout))
    maps = {
        obj["metadata"]["name"]: obj["data"]
        for obj in manifests if obj and obj["kind"] == "ConfigMap"
    }
    deployment = next(obj for obj in manifests if obj and obj["kind"] == "Deployment")
    migration = next(
        obj for obj in manifests if obj and obj["kind"] == "Job"
        and obj["metadata"]["name"] != "litellm-bootstrap"
    )
    migration_pod = migration["spec"]["template"]["spec"]
    assert all(v["name"] != "mcp-redaction" for v in migration_pod["volumes"])
    pod = deployment["spec"]["template"]["spec"]
    container = next(c for c in pod["containers"] if c["name"] == "proxy")
    assert pod["securityContext"]["runAsNonRoot"]
    assert container["securityContext"]["readOnlyRootFilesystem"]
    volumes = {v["name"]: v for v in pod["volumes"]}
    mounts = {m["name"]: m for m in container["volumeMounts"]}
    mount = mounts["mcp-redaction"]
    assert mount["readOnly"] and mount["mountPath"] == "/app/config/mcp_redaction.py"
    assert mount["subPath"] == "mcp_redaction.py"
    name = volumes["mcp-redaction"]["configMap"]["name"]
    hook = maps[name][mount["subPath"]]
    assert name == "litellm-mcp-redaction-" + sha256(hook.encode()).hexdigest()[:12], (
        "Update the ConfigMap name and volume reference when the hook changes"
    )
    gateway = maps[volumes["gateway-config"]["configMap"]["name"]]
    return yaml.safe_load(gateway["config.yaml"]), hook


def settings(config):
    return (
        config["guardrails"],
        config["litellm_settings"],
        config["general_settings"].get("store_prompts_in_spend_logs"),
    )


def configuration(url):
    values = yaml.safe_load((ROOT / "values/litellm.yaml").read_text())
    assert values["image"]["tag"] == "v" + version("litellm"), "Image and lock versions differ"
    env = {item["name"]: item.get("value") for item in values["gateway"]["extraEnv"]}
    assert env["LITELLM_SUPPRESS_SPEND_LOG_TRACEBACKS"].lower() == "true"
    config, hook = render("gitops")
    cloud, cloud_hook = render("gitops-cloud")
    assert settings(config) == settings(cloud) and hook == cloud_hook, "Profile settings differ"
    assert config["litellm_settings"]["turn_off_message_logging"] is True
    assert config["general_settings"]["store_prompts_in_spend_logs"] is False
    callbacks = config["litellm_settings"]["callbacks"]
    assert {"arize_phoenix", "prometheus", "mcp_redaction.callback"} <= set(callbacks)

    # Keep the rendered hooks and replace destinations with loopback fixtures.
    config["model_list"] = [{
        "model_name": "cheap",
        "litellm_params": {
            "model": "openai/stub", "api_key": "stub", "api_base": url + "/v1",
        },
    }]
    config.pop("router_settings", None)
    config["general_settings"]["master_key"] = MASTER_KEY
    config["mcp_servers"]["support-mcp"]["url"] = url + "/mcp"
    return config, hook, {
        "MCP_TOOL_PREFIX_SEPARATOR": env["MCP_TOOL_PREFIX_SEPARATOR"],
        "LITELLM_SUPPRESS_SPEND_LOG_TRACEBACKS": env["LITELLM_SUPPRESS_SPEND_LOG_TRACEBACKS"],
        "LITELLM_LOCAL_MODEL_COST_MAP": "True",
        "PHOENIX_COLLECTOR_HTTP_ENDPOINT": url + "/v1/traces",
        "PHOENIX_PROJECT_NAME": "guardrails-test",
        "OTEL_BSP_SCHEDULE_DELAY": "200",
        "NO_PROXY": "127.0.0.1,localhost",
        "PATH": os.environ["PATH"],
        "HOME": os.environ["HOME"],
    }


def ready(process, base):
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"Proxy exited with {process.returncode}")
        try:
            if requests.get(base + "/health/liveliness", timeout=1).ok:
                return
        except requests.ConnectionError:
            pass
        time.sleep(0.1)
    raise TimeoutError("Proxy startup timed out")


@contextmanager
def proxy(config, hook, env, log):
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        path = root / "config.yaml"
        (root / "mcp_redaction.py").write_text(hook)
        (root / "spend_probe.py").write_text(Path(__file__).with_name("spend_probe.py").read_text())
        config = dict(config)
        settings = config["litellm_settings"]
        config["litellm_settings"] = {
            **settings, "callbacks": [*settings["callbacks"], "spend_probe.callback"]
        }
        env = {**env, "SPEND_PROBE": str(log.with_suffix(".jsonl"))}
        path.write_text(yaml.safe_dump(config))
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        base = f"http://127.0.0.1:{port}"
        with log.open("w") as output:
            process = subprocess.Popen(
                [str(Path(sys.executable).with_name("litellm")), "--host", "127.0.0.1",
                 "--port", str(port), "--config", str(path)],
                cwd=root, env=env, stdout=output, stderr=subprocess.STDOUT,
            )
            try:
                try:
                    ready(process, base)
                except (RuntimeError, TimeoutError):
                    print(log.read_text()[-1600:], file=sys.stderr)
                    raise
                yield base
            finally:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=3)
