#!/usr/bin/env bash
set -euo pipefail

# The Python Feature's shared pipx home is writable by other accounts.
# Install the same convenience tools as the remote user with the image's uv.
python=/usr/local/python/current/bin/python3
tools=(flake8 autopep8 black yapf mypy pydocstyle pycodestyle bandit pipenv virtualenv pytest pylint)

for tool in "${tools[@]}"; do
    /usr/sbin/runuser -u "${_REMOTE_USER:?}" -- /usr/bin/env HOME="${_REMOTE_USER_HOME:?}" \
        /usr/local/bin/uv --no-config --no-cache --system-certs tool install \
        --no-python-downloads --python "$python" "$tool"
done
