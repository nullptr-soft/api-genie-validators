#!/usr/bin/env bash
# Runs a Lua script in OpenResty's LuaJIT with the `ngx` API, as Kong runs plugins:
#
#   bench/run-lua.sh <script.lua> [arguments ...]
#
# With OpenResty's `resty` on the PATH it runs `resty <script> <arguments>`. Otherwise it starts
# nginx with the lua module loaded dynamically (Debian and Ubuntu: nginx-core,
# libnginx-mod-http-lua, lua-resty-core), in one process, and runs the script from a timer;
# NGINX, NGINX_MODULES and LUA_RESTY_CORE override where those are. LUA_PATH and LUA_CPATH are
# passed on, and the script's `arg` holds its arguments in both cases.
#
# The nginx prefix (configuration, logs) goes in a temporary directory under TMPDIR, removed on
# exit.
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "usage: run-lua.sh <script.lua> [arguments ...]" >&2
  exit 2
fi

if command -v resty > /dev/null 2>&1; then
  # nginx doesn't pass LUA_PATH and LUA_CPATH on to its workers: they go in the configuration
  exec resty --http-conf "lua_package_path '${LUA_PATH:-};;'; lua_package_cpath '${LUA_CPATH:-};;';" "$@"
fi

nginx_bin="${NGINX:-$(command -v nginx || true)}"
modules="${NGINX_MODULES:-/usr/lib/nginx/modules}"
resty_core="${LUA_RESTY_CORE:-/usr/share/lua/5.1}"
if [[ -z "$nginx_bin" || ! -f "$modules/ngx_http_lua_module.so" ]]; then
  echo "run-lua.sh: neither OpenResty's resty nor nginx with $modules/ngx_http_lua_module.so was found" >&2
  exit 2
fi

script="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
shift
prefix="$(mktemp -d "${TMPDIR:-/tmp}/run-lua.XXXXXX")"
trap 'rm -rf "$prefix"' EXIT
mkdir -p "$prefix/logs"

# the arguments as a Lua table, each one a long string
{
  echo "return {"
  for a in "$@"; do
    printf '  [==========[%s]==========],\n' "$a"
  done
  echo "}"
} > "$prefix/args.lua"

ndk=""
if [[ -f "$modules/ndk_http_module.so" ]]; then
  ndk="load_module $modules/ndk_http_module.so;"
fi
cat > "$prefix/nginx.conf" << EOF
$ndk
load_module $modules/ngx_http_lua_module.so;
daemon off;
master_process off;
worker_processes 1;
error_log stderr error;
pid logs/nginx.pid;
events { worker_connections 16; }
http {
  access_log off;
  lua_package_path "${LUA_PATH:-};$resty_core/?.lua;;";
  lua_package_cpath "${LUA_CPATH:-};;";
  init_worker_by_lua_block {
    ngx.timer.at(0, function()
      rawset(_G, "arg", dofile("$prefix/args.lua"))
      -- print writes to stdout, as in resty (ngx_lua's print logs)
      rawset(_G, "print", function(...)
        local n = select("#", ...)
        local parts = { ... }
        for i = 1, n do
          parts[i] = tostring(parts[i])
        end
        io.stdout:write(table.concat(parts, "\t", 1, n), "\n")
      end)
      arg[0] = "$script"
      local ok, err = xpcall(function() dofile("$script") end, debug.traceback)
      if not ok then
        io.stderr:write(tostring(err), "\n")
      end
      io.stdout:flush()
      os.exit(ok and 0 or 1)
    end)
  }
}
EOF

"$nginx_bin" -p "$prefix/" -c "$prefix/nginx.conf"
