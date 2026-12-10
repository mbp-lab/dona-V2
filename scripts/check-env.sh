#!/usr/bin/env bash
# Compares an .env file with .env.example and appends the keys it is missing: optional keys with
# their default from .env.example, required keys without a value, as they have no default.
#
# Usage: scripts/check-env.sh [--dry-run] [ENV_FILE]
#   --dry-run  only report, do not change the file
#   ENV_FILE   the file to check (default: .env next to .env.example)
#
# Exits with 1 if a required key is missing or empty, so it can guard a deployment.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
example="$root/.env.example"
env_file="$root/.env"
dry_run=false
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry_run=true; shift ;;
    -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; exit 1 ;;
    *) env_file="$1"; shift ;;
  esac
done

if [ ! -f "$env_file" ]; then
  echo "$env_file does not exist. Create it with: cp .env.example $env_file" >&2
  exit 1
fi
if [ "$(tr -d '\000' < "$env_file" | wc -c)" -ne "$(wc -c < "$env_file")" ]; then
  echo "$env_file is not plain text (probably saved as UTF-16). Save it as UTF-8, as docker compose needs too." >&2
  exit 1
fi

additions=$(mktemp)
report=$(mktemp)
trap 'rm -f "$additions" "$report"' EXIT

# Reads the .env file, then .env.example, whose comment paragraphs document the keys below them.
# Writes the lines to append to $additions and tab-separated findings to $report:
#   required-missing <key> <tag>, required-empty <key> <tag>, example-secret <key>,
#   added <key> <value>, commented <key>, unknown <key>
LC_ALL=C awk -v additions="$additions" -v report="$report" '
  function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
  # Key of a KEY=value line, also with `export` or spaces around the =, otherwise ""
  function key_of(line) {
    sub(/^[ \t]*(export[ \t]+)?/, "", line)
    if (line !~ /^[A-Za-z_][A-Za-z0-9_]*[ \t]*=/) return ""
    return trim(substr(line, 1, index(line, "=") - 1))
  }
  function value_of(line) { return trim(substr(line, index(line, "=") + 1)) }
  function unquote(v) {
    if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) return substr(v, 2, length(v) - 2)
    return v
  }

  # Files saved on Windows may have CRLF line endings and a byte order mark
  { sub(/\r$/, "") }
  FNR == 1 { sub(/^\357\273\277/, "") }

  FILENAME == ARGV[1] {
    k = key_of($0)
    if (k != "") { in_env[k] = 1; env_value[k] = unquote(value_of($0)); env_order[++n_env] = k }
    else {
      # Keys commented out on purpose count as present, so their default is not added again
      c = $0
      if (sub(/^[ \t]*#[ \t]*/, "", c) && (k = key_of(c)) != "") commented[k] = 1
    }
    next
  }

  function append(line) {
    if (!block_written) { printf "\n%s", block > additions; block_written = 1 }
    print line > additions
  }

  /^[ \t]*$/ { block = ""; block_written = 0; next }
  /^[ \t]*#/ {
    block = block $0 "\n"
    # Keys that are only shown commented out are documented, but have no default to add
    c = $0; sub(/^[ \t]*#[ \t]?/, "", c); k = key_of(c)
    if (k != "") documented[k] = 1
    next
  }
  {
    k = key_of($0)
    if (k == "") next
    documented[k] = 1
    tag = "optional"
    if (match(block, /\[required[^]]*\]/)) tag = substr(block, RSTART + 1, RLENGTH - 2)
    value = value_of($0)

    if (tag ~ /^required/) {
      # The example values of required keys are placeholders, so these are added without a value
      if (!(k in in_env)) { append(k "="); print "required-missing\t" k "\t" tag > report }
      else if (env_value[k] == "") print "required-empty\t" k "\t" tag > report
      else if (k ~ /(PASSWORD|SECRET)$/ && env_value[k] == value) print "example-secret\t" k > report
    } else if (k in commented) {
      if (!(k in in_env)) print "commented\t" k > report
    } else if (!(k in in_env)) {
      append($0)
      print "added\t" k "\t" value > report
    }
  }

  END {
    for (i = 1; i <= n_env; i++) if (!(env_order[i] in documented)) print "unknown\t" env_order[i] > report
  }
' "$env_file" "$example"

section() {
  awk -F'\t' -v t="$1" '$1 == t' "$report"
}

if ! $dry_run && [ -s "$additions" ]; then
  # Make sure the appended block starts on its own line
  [ -s "$env_file" ] && [ -n "$(tail -c1 "$env_file")" ] && echo >> "$env_file"
  {
    echo
    echo "# Added by scripts/check-env.sh on $(date +%F) from .env.example"
    cat "$additions"
  } >> "$env_file"
fi

list_required() {
  section "$1" | while IFS=$'\t' read -r _ key tag; do echo "    $key  ($tag)"; done
}

status=0
if [ -n "$(section required-missing)$(section required-empty)" ]; then
  status=1
  echo "MISSING REQUIRED KEYS - they have no default, so set them by hand in $env_file:"
  if [ -n "$(section required-missing)" ]; then
    if $dry_run; then echo "  Missing (would be added without a value):"; else echo "  Were missing, now added without a value:"; fi
    list_required required-missing
  fi
  if [ -n "$(section required-empty)" ]; then
    echo "  Present, but empty:"
    list_required required-empty
  fi
  echo "  See .env.example for what each of them is."
  echo
fi

if [ -n "$(section example-secret)" ]; then
  echo "Still set to the example value from .env.example - replace with a strong secret:"
  section example-secret | while IFS=$'\t' read -r _ key; do echo "  $key"; done
  echo
fi

if [ -n "$(section added)" ]; then
  if $dry_run; then
    echo "Missing optional keys (would be added with their default):"
  else
    echo "Added missing optional keys with their default to $env_file:"
  fi
  section added | while IFS=$'\t' read -r _ key value; do echo "  $key=$value"; done
  echo
fi

if [ -n "$(section commented)" ]; then
  echo "Commented out in $env_file, so left as they are (the default applies):"
  section commented | while IFS=$'\t' read -r _ key; do echo "  $key"; done
  echo
fi

if [ -n "$(section unknown)" ]; then
  echo "Keys not in .env.example (obsolete or misspelled? Check them against .env.example):"
  section unknown | while IFS=$'\t' read -r _ key; do echo "  $key"; done
  echo
fi

if [ ! -s "$report" ]; then
  echo "$env_file has all keys from .env.example."
elif [ "$status" -eq 0 ]; then
  echo "No required keys are missing."
fi
exit "$status"
