"""Run Git for isolated synthetic repositories and their fixture inputs."""

import os
import subprocess
import tempfile


def git(repo, *args, allow_file_transport=False, **kwargs):
    env = {key: value for key, value in os.environ.items() if not key.upper().startswith("GIT_")}
    env.update(
        GIT_CONFIG_NOSYSTEM="1",
        GIT_CONFIG_GLOBAL=os.devnull,
        GIT_ATTR_NOSYSTEM="1",
        GIT_TEMPLATE_DIR="",
        GIT_NO_REPLACE_OBJECTS="1",
        GIT_NO_LAZY_FETCH="1",
        GIT_ALLOW_PROTOCOL="file" if allow_file_transport else "",
        GIT_TERMINAL_PROMPT="0",
        GIT_AUTHOR_NAME="Fixture",
        GIT_AUTHOR_EMAIL="fixture@example.invalid",
        GIT_COMMITTER_NAME="Fixture",
        GIT_COMMITTER_EMAIL="fixture@example.invalid",
    )
    kwargs.setdefault("check", True)
    kwargs.setdefault("text", True)
    kwargs.setdefault("capture_output", True)
    command = ["git", "-c", f"core.attributesFile={os.devnull}",
               "-c", f"core.excludesFile={os.devnull}", *args]
    # Older Git releases look up global config in HOME and XDG_CONFIG_HOME
    # even when GIT_CONFIG_GLOBAL is supplied. Give each call empty locations.
    with tempfile.TemporaryDirectory(prefix="fixture-git-") as config_home:
        env.update(HOME=config_home, USERPROFILE=config_home, XDG_CONFIG_HOME=config_home)
        return subprocess.run(command, cwd=repo, env=env, **kwargs)
