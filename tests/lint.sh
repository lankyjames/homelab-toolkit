#!/usr/bin/env bash
# Static checks: shellcheck, shfmt, ruff, yamllint and (if installed)
# actionlint. Run from anywhere. Ruff runs without writing a cache.
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

mapfile -t shell_files < <(find . -type f \( -name '*.sh' -o -path './tests/stubs/*' \) -not -path './.git/*' | sort)
mapfile -t yaml_files < <(find . -type f \( -name '*.yml' -o -name '*.yaml' \) -not -path './.git/*' | sort)

echo "shellcheck: ${#shell_files[@]} files"
shellcheck -x "${shell_files[@]}"

echo "shfmt: ${#shell_files[@]} files"
shfmt -i 2 -ci -d "${shell_files[@]}"

echo "ruff"
ruff check --no-cache .
ruff format --no-cache --check .

echo "yamllint: ${#yaml_files[@]} files"
yamllint -s -c .yamllint.yaml "${yaml_files[@]}"

if command -v actionlint >/dev/null 2>&1; then
  echo "actionlint"
  actionlint .github/workflows/*.yml
else
  echo "actionlint: not installed, skipped (CI runs it)"
fi

echo "all static checks passed"
