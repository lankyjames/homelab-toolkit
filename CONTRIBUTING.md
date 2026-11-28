# Contributing

Issues and pull requests are welcome.

## Guidelines

- Keep each tool standalone and parameterized; no hard-coded hostnames,
  addresses, paths from a specific environment, or credentials.
- Bash: `#!/usr/bin/env bash`, `set -euo pipefail`, a `usage()` function,
  `--dry-run` for anything destructive, quoted variables. Must pass
  `shellcheck -x` and be formatted with `shfmt -i 2 -ci`.
- Python: standard library where possible, type hints, `argparse`,
  `logging`; must pass `ruff check` and `ruff format --check`.
- Compose: every variable documented in `.env.example`, no secrets (leave
  secret values empty so compose refuses to start), pinned image tags where
  practical (document any exception in `.env.example`), yamllint clean.
- Add or update tests for behaviour changes. Use synthetic data only, and
  stub external tools (see `tests/stubs/`).

## Running the checks

```bash
bash tests/lint.sh
python3 -I tests/test_media_organizer.py
podman run --rm --network=none -v "$PWD:/src:ro,Z" docker.io/library/ubuntu:24.04 bash /src/tests/run.sh
```

Docker works the same way (`docker run --rm --network=none -v "$PWD:/src:ro" ubuntu:24.04 bash /src/tests/run.sh`).
