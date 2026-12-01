#!/usr/bin/env bash
# Downloads GitHub's REST API description (OpenAPI 3.0, 1,281 operations), the large document of
# the benchmark, at a fixed commit of github/rest-api-description:
#
#   bench/fetch-github.sh <directory>     # writes <directory>/api.github.com.json
set -euo pipefail

commit=c9c95fe34ced05fe076001f5c55704742bc8e7f8
if [[ $# -ne 1 ]]; then
  echo "usage: fetch-github.sh <directory>" >&2
  exit 2
fi
mkdir -p "$1"
curl -fsSL -o "$1/api.github.com.json" \
  "https://raw.githubusercontent.com/github/rest-api-description/$commit/descriptions/api.github.com/api.github.com.json"
echo "$1/api.github.com.json (github/rest-api-description@$commit)"
