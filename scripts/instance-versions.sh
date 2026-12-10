#!/usr/bin/env bash
# Lists every site nginx proxies to on this server, with the local port, the container (or process)
# behind it and the Next.js version it runs, so outdated instances can be found and redeployed.
#
# Usage: sudo scripts/instance-versions.sh [--min-version 16.4.5] [--nginx-config dump.txt]
#   --min-version   lowest Next.js version counted as patched (default: 16.4.5)
#   --nginx-config  read a saved `nginx -T` dump instead of running nginx -T
#
# Needs root to read the nginx config, query Docker and see which process owns a port.
set -euo pipefail

min_version="16.4.5"
nginx_dump=""
while [ $# -gt 0 ]; do
  case "$1" in
    --min-version) min_version="$2"; shift 2 ;;
    --nginx-config) nginx_dump="$2"; shift 2 ;;
    -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [ -n "$nginx_dump" ]; then
  config=$(cat "$nginx_dump")
elif ! config=$(nginx -T 2>/dev/null); then
  echo "Could not read the nginx config with 'nginx -T'. Run this script with sudo." >&2
  exit 1
fi

# Prints one tab-separated row per site: URL, then the backend (host:port) nginx proxies it to.
# Upstream blocks are resolved to their servers, and plain-HTTP duplicates of HTTPS sites dropped.
parse_nginx() {
  # Quoted strings are blanked first, as they may contain braces, semicolons or #
  sed -e 's/"[^"]*"/""/g' -e "s/'[^']*'/''/g" -e 's/#.*$//' | tr '\n' ' ' | sed -e 's/[{;}]/&\n/g' | awk '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    { line = trim($0) }
    line == "" { next }
    line ~ /\{$/ {
      depth++
      sub(/[ \t]*\{$/, "", line)
      n = split(line, w, /[ \t]+/)
      if (w[1] == "server" && n == 1 && !srv) { srv = depth; names = ""; ssl = 0; np = 0 }
      else if (w[1] == "upstream") { ups = depth; upname = w[2] }
      else if (w[1] == "location" && srv) { sub(/^location[ \t]+/, "", line); loc[depth] = line }
      next
    }
    line == "}" {
      if (srv && depth == srv) {
        nn = split(names, sn, / /)
        for (i = 1; i <= nn; i++) {
          if (sn[i] == "" || sn[i] == "_") continue
          for (j = 1; j <= np; j++) site[++ns] = (ssl ? "https" : "http") "\t" sn[i] "\t" ploc[j] "\t" ptarget[j]
        }
        srv = 0
      }
      if (ups && depth == ups) ups = 0
      delete loc[depth]
      depth--
      next
    }
    {
      sub(/[ \t]*;$/, "", line)
      n = split(line, w, /[ \t]+/)
    }
    ups && w[1] == "server" { upstream[upname] = upstream[upname] (upstream[upname] == "" ? "" : " ") w[2]; next }
    srv && w[1] == "server_name" { for (i = 2; i <= n; i++) names = names " " w[i] }
    srv && w[1] == "listen" { for (i = 2; i <= n; i++) if (w[i] == "ssl" || w[i] ~ /(^|:)443$/) ssl = 1 }
    srv && w[1] == "proxy_pass" {
      l = "/"
      for (d = depth; d > srv; d--) if (d in loc) { l = loc[d]; break }
      ploc[++np] = l; ptarget[np] = w[2]
    }
    END {
      for (i = 1; i <= ns; i++) {
        split(site[i], f, "\t")
        target = f[4]
        sub(/^[a-z]+:\/\//, "", target)
        sub(/\/.*$/, "", target)
        backends = (target in upstream) ? upstream[target] : target
        nb = split(backends, b, / /)
        for (k = 1; k <= nb; k++) {
          key = f[2] "\t" b[k]
          url = f[1] "://" f[2] (f[3] == "/" ? "" : f[3])
          # Prefer HTTPS over HTTP and the root location over sub-locations of the same site
          if (key in seen) {
            split(seen[key], old, "\t")
            if (!(f[1] == "https" && old[1] == "http") && !(f[1] == old[1] && f[3] == "/")) continue
          } else order[++nk] = key
          seen[key] = f[1] "\t" f[3] "\t" url
        }
      }
      for (i = 1; i <= nk; i++) {
        split(order[i], k2, "\t"); split(seen[order[i]], s2, "\t")
        print s2[3] "\t" k2[2]
      }
    }'
}

version_at_least() {
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]
}

containers=""
if command -v docker >/dev/null 2>&1; then
  containers=$(docker ps --format '{{.ID}}\t{{.Names}}\t{{.Ports}}' 2>/dev/null || true)
fi

rows=$'URL\tBACKEND\tCONTAINER / PROCESS\tLOCATION\tBUILT\tNEXT.JS\tSTATUS'
while IFS=$'\t' read -r url backend; do
  owner="-" where="-" built="-" version="-" status=""
  port="${backend##*:}"
  [ "$port" = "$backend" ] && port=80

  if [[ "$backend" == unix:* ]] || ! [[ "$port" =~ ^[0-9]+$ ]]; then
    status="not checked (backend is not a TCP port)"
  else
    container=$(awk -F'\t' -v p=":$port->" 'index($3, p) { print $1 "\t" $2; exit }' <<<"$containers")
    if [ -n "$container" ]; then
      id="${container%%$'\t'*}"
      owner="${container#*$'\t'}"
      where=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$id" 2>/dev/null || true)
      built=$(docker inspect -f '{{.Created}}' "$(docker inspect -f '{{.Image}}' "$id")" 2>/dev/null | cut -c1-10 || true)
      version=$(docker exec "$id" node -p 'require("next/package.json").version' 2>/dev/null || true)
    else
      # Not published by Docker: find the process listening on the port instead
      listener=$(ss -Hltnp "sport = :$port" 2>/dev/null | grep -o 'users:(("[^"]*",pid=[0-9]*' | head -n1 || true)
      if [ -n "$listener" ]; then
        pid="${listener##*pid=}"
        name="${listener#'users:(("'}"
        owner="${name%%\"*} (pid $pid)"
        where=$(readlink "/proc/$pid/cwd" 2>/dev/null || echo "-")
        if [ -f "$where/node_modules/next/package.json" ]; then
          version=$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$where/node_modules/next/package.json" | head -n1)
        fi
      else
        status="nothing listening on port $port"
      fi
    fi
    [ -z "$where" ] && where="-"
    [ -z "$built" ] && built="-"
    if [ -z "$status" ]; then
      if [ -z "$version" ] || [ "$version" = "-" ]; then
        version="-"; status="no Next.js found"
      elif version_at_least "$version" "$min_version"; then
        status="OK"
      else
        status="OUTDATED (< $min_version)"
      fi
    fi
  fi
  rows+=$'\n'"$url"$'\t'"$backend"$'\t'"$owner"$'\t'"$where"$'\t'"$built"$'\t'"$version"$'\t'"$status"
done < <(parse_nginx <<<"$config")

if command -v column >/dev/null 2>&1; then
  column -t -s $'\t' <<<"$rows"
else
  printf '%s\n' "$rows"
fi
