"""Check the trial pack environment without checking out Athena or running pnpm."""

import os
from pathlib import Path
import runpy
import tempfile
from unittest.mock import patch

build = runpy.run_path("build-scripts/build-athena-canary-extensions.py")["build"]
with tempfile.TemporaryDirectory(dir=".") as tmp:
    workspace = Path(tmp)
    config = workspace / "ai-extension/deployment/env/dev"
    config.mkdir(parents=True)
    for name in ("ai-extension", "browser-use-extension", "mirage"):
        (config / f"{name}.env").write_text("UPDATE_SERVER_URL=unused\n")
    with patch.dict(os.environ, SIDECAR_ATHENA_TRIAL="inherited"), patch("subprocess.run") as run:
        build("unused", "unused", "1.2.3.4", workspace)
    commands = [call for call in run.call_args_list if call.args[0][0] == "pnpm"]
    flagged = [call.args[0] for call in commands if "SIDECAR_ATHENA_TRIAL" in call.kwargs["env"]]
    assert flagged == [["pnpm", "--filter", "@sidecar/extension", "pack:crx"]]
    assert commands[-1].kwargs["env"]["SIDECAR_ATHENA_TRIAL"] == "1"
print("Trial packaging environment passed")
