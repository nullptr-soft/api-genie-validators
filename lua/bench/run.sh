#!/usr/bin/env bash
# Runs the whole benchmark: builds the workloads, times every validator on each, one process per
# validator and workload, and writes the report.
#
#   bench/run.sh --out <directory> [--seconds S] [--cold-kb N] [--tools <directory>] [--stress] [<document> ...]
#
#   --out      where the workloads, the results (one JSON file per validator and workload) and
#              report.md go; keep it outside the checkout
#   --seconds  how long each validator checks each workload (1 by default)
#   --cold-kb  what the Lua validators overwrite before each check of the cold-cache timing, in
#              kilobytes (2048 by default; 0 leaves that timing out)
#   --tools    an API Genie build directory with the tools contract_check and jv_schema_check
#              (WITH_TOOLS), for the native validators; left out, they aren't timed
#   --stress   also the synthetic workloads of make-stress.lua: small and large bodies,
#              patternProperties, patterns and formats
#
# The Lua validators run under bench/run-lua.sh, so OpenResty (or nginx with the lua module) and
# the rocks of the other validators must be on LUA_PATH and LUA_CPATH (README.md); ROCKS_TREE names
# their luarocks tree, for the versions in environment.txt. API Genie's C validator (packages/c)
# runs when apigenie.openapi.native is on LUA_PATH and its library on LUA_CPATH. A validator
# that isn't installed, or doesn't read a document, is reported as such, and one that crashes is
# reported with its exit status.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
out=""
seconds=1
cold_kb=2048
tools=""
stress=0
documents=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out="$2"; shift 2 ;;
    --seconds) seconds="$2"; shift 2 ;;
    --cold-kb) cold_kb="$2"; shift 2 ;;
    --tools) tools="$2"; shift 2 ;;
    --stress) stress=1; shift ;;
    *) documents+=("$1"); shift ;;
  esac
done
if [[ -z "$out" || ( ${#documents[@]} -eq 0 && $stress -eq 0 ) ]]; then
  echo "usage: run.sh --out <directory> [--seconds S] [--cold-kb N] [--tools <directory>] [--stress] [<document> ...]" >&2
  exit 2
fi

mkdir -p "$out/workloads" "$out/results"
out="$(cd "$out" && pwd)"
rm -f "$out/results/"*.json "$out/workloads/"*.json

echo "== workloads"
: > "$out/workloads/summary.txt"
if [[ ${#documents[@]} -gt 0 ]]; then
  "$here/run-lua.sh" "$here/make-workload.lua" --out "$out/workloads" "${documents[@]}" | tee -a "$out/workloads/summary.txt"
fi
if [[ $stress -eq 1 ]]; then
  "$here/run-lua.sh" "$here/make-stress.lua" --out "$out/workloads" | tee -a "$out/workloads/summary.txt"
fi

# run_one <result file> <command ...>: the command's JSON output, or a note that it crashed
run_one() {
  local result="$1" validator="$2" workload="$3"
  shift 3
  local status=0
  "$@" > "$result.tmp" 2> "$result.err" || status=$?
  if [[ $status -eq 0 && -s "$result.tmp" ]]; then
    mv "$result.tmp" "$result"
    rm -f "$result.err"
  else
    printf '{"validator":"%s","workload":"%s","crashed":"exit status %s"}\n' "$validator" "$workload" "$status" > "$result"
    rm -f "$result.tmp"
  fi
}

for workload in "$out/workloads/"*.requests.json "$out/workloads/"*.responses.json "$out/workloads/"*.schemas.json; do
  [[ -f "$workload" ]] || continue
  base="$(basename "$workload" .json)"
  if [[ "$base" == *.requests || "$base" == *.responses ]]; then
    validators=(apigenie apigenie-native api7 oasvalidator)
    native="contract_check"
  else
    validators=(apigenie-schema apigenie-native-schema jsonschema ljsonschema)
    native="jv_schema_check"
  fi
  for v in "${validators[@]}"; do
    echo "== $base: $v"
    run_one "$out/results/$base.$v.json" "$v" "$(basename "$workload")" \
      "$here/run-lua.sh" "$here/bench.lua" --validator "$v" --workload "$workload" --seconds "$seconds" \
      --cold-kb "$cold_kb"
  done
  tool=""
  if [[ -n "$tools" ]]; then
    tool="$(find "$tools" -type f -name "$native" -perm -u+x 2>/dev/null | head -1)"
  fi
  if [[ -n "$tool" ]]; then
    echo "== $base: native ($native)"
    run_one "$out/results/$base.native.json" native "$(basename "$workload")" \
      "$tool" --bench "$seconds" "$workload"
  elif [[ -n "$tools" ]]; then
    echo "== $base: native: no $native under $tools" >&2
  fi
done

{
  echo "machine: $(uname -sm), $(getconf _NPROCESSORS_ONLN 2>/dev/null || echo '?') CPUs"
  if [[ -r /proc/cpuinfo ]]; then
    echo "cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ //')"
  elif command -v sysctl > /dev/null; then
    echo "cpu: $(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)"
  fi
  if command -v resty > /dev/null; then
    echo "runtime: $(resty -V 2>&1 | head -1)"
  else
    echo "runtime: $(${NGINX:-nginx} -v 2>&1) with the lua module"
  fi
  echo 'print(jit.version)' > "$out/jit-version.lua"
  echo "luajit: $("$here/run-lua.sh" "$out/jit-version.lua" 2>/dev/null || true)"
  rm -f "$out/jit-version.lua"
  # the tree's rocks-5.1/<name>/<version> folders: `luarocks list` needs a Lua 5.1 interpreter on
  # the PATH, which OpenResty from Homebrew doesn't put there
  if [[ -n "${ROCKS_TREE:-}" && -d "$ROCKS_TREE/lib/luarocks/rocks-5.1" ]]; then
    echo "rocks:"
    for rock in "$ROCKS_TREE"/lib/luarocks/rocks-5.1/*/*/; do
      rock="${rock%/}"
      echo "  $(basename "$(dirname "$rock")") $(basename "$rock")"
    done
  elif command -v luarocks > /dev/null; then
    echo "rocks:"
    luarocks --lua-version 5.1 ${ROCKS_TREE:+--tree "$ROCKS_TREE"} list --porcelain 2>/dev/null | awk '{print "  " $1 " " $2}' || true
  fi
  echo "seconds per validator and workload: $seconds"
  echo "cold-cache timing: $cold_kb KB overwritten before each check"
} > "$out/environment.txt"

"$here/run-lua.sh" "$here/report.lua" "$out" > "$out/report.md"
echo "== report: $out/report.md"
