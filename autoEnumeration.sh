#!/usr/bin/env bash
set -Eeuo pipefail

# Defaults (override via environment variables if desired)
CONCURRENCY="${CONCURRENCY:-20}"
HTTP_TIMEOUT_MS="${HTTP_TIMEOUT_MS:-5000}"
ASSETFINDER_TIMEOUT_S="${ASSETFINDER_TIMEOUT_S:-120}"
OUTPUT_FILE="sorted_alive_subs.txt"
WORK_DIR=""
TMP_FINAL=""
HAS_TIMEOUT=0

die() {
  printf 'Error: %s\n' "$1" >&2
  exit "${2:-1}"
}

warn() {
  printf 'Warning: %s\n' "$1" >&2
}

usage() {
  printf 'Usage: %s <domain>\n' "$(basename "$0")"
  printf 'Example: %s example.com\n' "$(basename "$0")"
}

# Validate arguments
if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if [[ $# -ne 1 || -z "$1" ]]; then
  printf 'Invalid syntax. Please provide a single domain name.\n' >&2
  usage >&2
  exit 2
fi

word="${1,,}"
word="${word%.}"

if [[ ${#word} -gt 253 ]] || ! [[ "$word" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+([a-z]{2,63}|xn--[a-z0-9-]{2,59})$ ]]; then
  die "'${1}' is not a valid domain name." 2
fi

if ! [[ "$CONCURRENCY" =~ ^[1-9][0-9]*$ ]]; then
  die "CONCURRENCY must be a positive integer (got '${CONCURRENCY}')." 2
fi

if ! [[ "$HTTP_TIMEOUT_MS" =~ ^[1-9][0-9]*$ ]]; then
  die "HTTP_TIMEOUT_MS must be a positive integer (got '${HTTP_TIMEOUT_MS}')." 2
fi

if ! [[ "$ASSETFINDER_TIMEOUT_S" =~ ^(0|[1-9][0-9]*)$ ]]; then
  die "ASSETFINDER_TIMEOUT_S must be a non-negative integer (got '${ASSETFINDER_TIMEOUT_S}')." 2
fi

# Verify required tools
for bin in assetfinder httprobe sort awk sed mktemp; do
  command -v "$bin" >/dev/null 2>&1 || die "'${bin}' not found in PATH. Please install it first." 1
done

if (( ASSETFINDER_TIMEOUT_S > 0 )); then
  if command -v timeout >/dev/null 2>&1; then
    HAS_TIMEOUT=1
  else
    warn "'timeout' command not found; assetfinder will run without a timeout."
  fi
fi

# Cleanup & error/signal traps
cleanup() {
  local status=$?
  if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
    rm -rf "$WORK_DIR" 2>/dev/null || true
  fi
  if [[ -n "$TMP_FINAL" && -e "$TMP_FINAL" ]]; then
    rm -f "$TMP_FINAL" 2>/dev/null || true
  fi
  return "$status"
}

on_err() {
  local status=$?
  local line="${BASH_LINENO[0]:-unknown}"
  local cmd="${BASH_COMMAND:-unknown}"
  printf 'Error: command failed at line %s (exit %d): %s\n' "$line" "$status" "$cmd" >&2
}

on_signal() {
  local sig="$1"
  local code="$2"
  warn "Caught SIG${sig}; cleaning up and exiting."
  exit "$code"
}

trap cleanup EXIT
trap on_err ERR
trap 'on_signal INT 130' INT
trap 'on_signal TERM 143' TERM

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/autoEnum.XXXXXX")"
RAW_DOMAINS="${WORK_DIR}/domains_raw.txt"
CLEAN_DOMAINS="${WORK_DIR}/domains.txt"
TMP_FINAL="$(mktemp "./.sorted_alive_subs.XXXXXX")"

# Run assetfinder
printf 'Starting Assetfinder\n==============\n'
assetfinder_cmd=(assetfinder --subs-only "$word")
if (( HAS_TIMEOUT == 1 )); then
  assetfinder_cmd=(timeout -k 5 "$ASSETFINDER_TIMEOUT_S" "${assetfinder_cmd[@]}")
fi

af_status=0
"${assetfinder_cmd[@]}" > "$RAW_DOMAINS" || af_status=$?
if (( af_status != 0 )); then
  if (( HAS_TIMEOUT == 1 && (af_status == 124 || af_status == 137) )); then
    die "assetfinder timed out after ${ASSETFINDER_TIMEOUT_S}s for ${word}." 1
  fi
  die "assetfinder failed with exit code ${af_status} for ${word}." 1
fi

# Sanitize, scope-filter, deduplicate, and sort candidates (fast C locale)
LC_ALL=C awk -v domain="$word" '
  {
    sub(/\r$/, "")
    gsub(/^[[:space:]]+|[[:space:]]+$/, "")
    if ($0 == "") next
    $0 = tolower($0)
    sub(/^\*\./, "")
    sub(/\.$/, "")
    if (length($0) > 253 || $0 !~ /^[a-z0-9.-]+$/ || $0 ~ /\.\./ || $0 ~ /^\./ || $0 ~ /(^|[.])-|-([.]|$)/) next
    if ($0 == domain || (length($0) > length(domain) && substr($0, length($0) - length(domain)) == "." domain)) {
      print
    }
  }
' "$RAW_DOMAINS" | LC_ALL=C sort -u -o "$CLEAN_DOMAINS"

rm -f "$RAW_DOMAINS"

found_count=$(awk 'END { print NR }' "$CLEAN_DOMAINS")
if (( found_count == 0 )); then
  warn "No in-scope subdomains found for ${word}."
  : > "$TMP_FINAL"
  mv -f "$TMP_FINAL" "$OUTPUT_FILE"
  TMP_FINAL=""
  printf 'Script Execution Completed\nTotal 0 Subdomains Found\n'
  exit 0
fi

# Probe alive domains and stream-normalize straight to output (avoids slow bash loop & extra disk I/O)
printf 'Checking For Alive Domains (concurrency: %s, timeout: %sms)\n==============\n' \
  "$CONCURRENCY" "$HTTP_TIMEOUT_MS"

probe_status=0
httprobe -c "$CONCURRENCY" -t "$HTTP_TIMEOUT_MS" < "$CLEAN_DOMAINS" \
  | LC_ALL=C sed -E \
      -e 's/\r$//' \
      -e 's#^[a-zA-Z][a-zA-Z0-9+.-]*://##' \
      -e 's#/.*$##' \
      -e '/^[[:space:]]*$/d' \
  | LC_ALL=C sort -u -o "$TMP_FINAL" \
  || probe_status=$?

if (( probe_status != 0 )); then
  die "httprobe pipeline failed with exit code ${probe_status}." 1
fi

mv -f "$TMP_FINAL" "$OUTPUT_FILE"
TMP_FINAL=""

count=$(awk 'END { print NR }' "$OUTPUT_FILE")
printf 'Script Execution Completed\nTotal %s Subdomains Found\nResults saved to: %s\n' \
  "$count" "$OUTPUT_FILE"

