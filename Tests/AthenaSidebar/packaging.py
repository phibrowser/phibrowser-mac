"""Check the pack environments without checking out Athena or running pnpm."""

import os
from pathlib import Path
import runpy
import tempfile
from unittest.mock import patch

build = runpy.run_path("build-scripts/build-athena-canary-extensions.py")["build"]
SIDECAR = ["pnpm", "--filter", "@sidecar/extension", "pack:crx"]
NAMES = ("lexington", "kensington", "mirage")


def commands(directory, *environment):
    with tempfile.TemporaryDirectory(dir=".") as tmp:
        workspace = Path(tmp)
        config = workspace / "ai-extension/deployment/env" / directory
        config.mkdir(parents=True)
        for name in ("ai-extension", "browser-use-extension", "mirage"):
            (config / f"{name}.env").write_text("UPDATE_SERVER_URL=unused\nKEPT=1\n")
        with patch.dict(os.environ, SIDECAR_ATHENA_TRIAL="inherited"), patch("subprocess.run") as run:
            build("unused", "unused", "1.2.3.4", workspace, *environment)
        assert {path.read_text() for path in config.iterdir()} == {"KEPT=1\n"}
    return [(call.args[0], call.kwargs["env"]) for call in run.call_args_list
            if call.args[0][0] == "pnpm" and call.args[0][1] != "install"]


staging = commands("dev")
assert [command for command, _ in staging] == [
    ["pnpm", *(f"--filter=@phi-ai/{name}..." for name in NAMES), "run", "build"], SIDECAR]
production = commands("prod", "production")
assert [command for command, _ in production] == [
    ["pnpm", *(f"--filter=@phi-ai/{name}^..." for name in NAMES), "run", "build"],
    ["pnpm", *(f"--filter=@phi-ai/{name}" for name in NAMES), "run", "build:prod"], [*SIDECAR, "--prod"]]
for calls, expected in ((staging, ("dev", "staging")), (production, ("prod", "production"))):
    for command, env in calls:
        # Only Sidecar is built for Athena, in both environments.
        assert env.get("SIDECAR_ATHENA_TRIAL") == ("1" if "@sidecar/extension" in command else None)
        assert (env["DEPLOY_ENV"], env["CI_ENV_NAME"]) == expected
        assert env["AI_EXTENSION_VERSION"] == env["SIDECAR_VERSION"] == "1.2.3.4"
print("Extension packaging environments passed")
