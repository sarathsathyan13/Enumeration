#!/usr/bin/env bash
#
# subrecon.sh — Advanced subdomain enumeration & liveness check
#
# Wraps assetfinder + httprobe with strict error handling, dependency
# checks, input sanitization, timeouts, isolated working directories
# (safe to run concurrently against multiple domains), and fast
# C-locale streaming normalization.
#
# Intended for use only against domains/assets you own or are explicitly
# authorized to test.
#
# Usage:
#   ./subrecon.sh example.com
#   ./subrecon.sh -o ./results -c 50 -t 3000 -T 90 -S example.com
#
set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
OUT_DIR="./recon_output"
CONCURRENCY=20
HTTP_TIMEOUT_MS=5000
ASSETFINDER_TIMEOUT_S=120
PREFER_HTTPS=0
DOMAIN=""
WORK_DIR=""
RUN_DIR=""
RUN_DIR_CREATED=0
OUTPUT_READY=0
HAS_TIMEOUT=0

# Exit codes
readonly EXIT_OK=0
readonly EXIT_RUNTIME=1
readonly EXIT_USAGE=2

usage() {
  cat <<EOF
Usage: $(basename "$0") [options] <domain>

Options:
  -o DIR   Output directory (default: ${OUT_DIR})
  -c N     httprobe concurrency (default: ${CONCURRENCY})
  -t MS    httprobe per-request timeout in ms (default: ${HTTP_TIMEOUT_MS})
  -T SEC   assetfinder timeout in seconds, 0 to disable (default: ${ASSETFINDER_TIMEOUT_S})
  -S       Pass --prefer-https to httprobe (skip HTTP when HTTPS is alive)
  -h       Show this help

Exit codes:
  0  Success (including when 0 candidate or alive subdomains are found)
  1  Runtime, dependency, timeout, or tool error
  2  Invalid usage or arguments

Example:
  $(basename "$0") -o ./results -c 50 -t 3000 -S example.com
EOF
}

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------
log()  { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
step() { printf '\n'; log "== $* =="; }
die()  {
  local code="${2:-$EXIT_RUNTIME}"
  printf '[%s] ERROR: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >&2
  exit "$code"
}

is_positive_int() {
  [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

is_non_negative_int() {
  [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]
}

# ---------------------------------------------------------------------------
# Arg parsing
# ---------------------------------------------------------------------------
while getopts ":o:c:t:T:Sh" opt; do
  case "$opt" in
    o) OUT_DIR="$OPTARG" ;;
    c) CONCURRENCY="$OPTARG" ;;
    t) HTTP_TIMEOUT_MS="$OPTARG" ;;
    T) ASSETFINDER_TIMEOUT_S="$OPTARG" ;;
    S) PREFER_HTTPS=1 ;;
    h) usage; exit "$EXIT_OK" ;;
    \?) printf 'Invalid option: -%s\n' "$OPTARG" >&2; usage >&2; exit "$EXIT_USAGE" ;;
    :) printf 'Option -%s requires an argument.\n' "$OPTARG" >&2; usage >&2; exit "$EXIT_USAGE" ;;
  esac
done
shift $((OPTIND - 1))

if [[ $# -ne 1 ]]; then
  printf 'Invalid syntax. Please provide exactly one domain name.\n' >&2
  usage >&2
  exit "$EXIT_USAGE"
fi

if [[ -z "$OUT_DIR" ]]; then
  die "Output directory (-o) cannot be empty." "$EXIT_USAGE"
fi
# Strip trailing slashes (preserve lone "/")
if [[ "$OUT_DIR" != "/" ]]; then
  OUT_DIR="${OUT_DIR%"${OUT_DIR##*[!/]}"}"
fi

is_positive_int "$CONCURRENCY" \
  || die "Concurrency (-c) must be a positive integer (got '${CONCURRENCY}')." "$EXIT_USAGE"
is_positive_int "$HTTP_TIMEOUT_MS" \
  || die "HTTP timeout (-t) must be a positive integer in ms (got '${HTTP_TIMEOUT_MS}')." "$EXIT_USAGE"
is_non_negative_int "$ASSETFINDER_TIMEOUT_S" \
  || die "assetfinder timeout (-T) must be a non-negative integer in seconds (got '${ASSETFINDER_TIMEOUT_S}')." "$EXIT_USAGE"

# Normalize domain: lowercase and strip a single trailing root dot
DOMAIN="${1,,}"
DOMAIN="${DOMAIN%.}"

# RFC 1035 / 1123 domain validation (supports punycode TLDs like xn--p1ai)
if [[ ${#DOMAIN} -gt 253 ]] || ! [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+([a-z]{2,63}|xn--[a-z0-9-]{2,59})$ ]]; then
  die "'${1}' is not a valid domain name." "$EXIT_USAGE"
fi

# ---------------------------------------------------------------------------
# Dependency checks
# ---------------------------------------------------------------------------
for bin in assetfinder httprobe sort awk sed mktemp date; do
  command -v "$bin" >/dev/null 2>&1 \
    || die "'${bin}' not found in PATH. Please install it first." "$EXIT_RUNTIME"
done

if (( ASSETFINDER_TIMEOUT_S > 0 )); then
  if command -v timeout >/dev/null 2>&1; then
    HAS_TIMEOUT=1
  else
    warn "'timeout' command not found; assetfinder will run without a timeout."
  fi
fi

# ---------------------------------------------------------------------------
# Traps & cleanup
# ---------------------------------------------------------------------------
cleanup() {
  local status=$?
  if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
    rm -rf "$WORK_DIR" 2>/dev/null || true
  fi
  if (( OUTPUT_READY == 0 )) && [[ -n "${TMP_FINAL:-}" && -e "$TMP_FINAL" ]]; then
    rm -f "$TMP_FINAL" 2>/dev/null || true
  fi
  if (( RUN_DIR_CREATED == 1 && OUTPUT_READY == 0 )) && [[ -n "$RUN_DIR" && -d "$RUN_DIR" ]]; then
    rmdir "$RUN_DIR" 2>/dev/null || true
  fi
  return "$status"
}

on_err() {
  local status=$?
  local line="${BASH_LINENO[0]:-unknown}"
  local cmd="${BASH_COMMAND:-unknown}"
  printf '[%s] ERROR: Command failed at line %s (exit %d): %s\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$line" "$status" "$cmd" >&2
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

# ---------------------------------------------------------------------------
# Working directory setup — unique per run so concurrent or same-second
# invocations never collide or clobber prior results.
# ---------------------------------------------------------------------------
DOMAIN_OUT_DIR="${OUT_DIR}/${DOMAIN}"
mkdir -p "$DOMAIN_OUT_DIR"

TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
RUN_DIR="$(mktemp -d "${DOMAIN_OUT_DIR}/${TIMESTAMP}_XXXXXX")"
RUN_DIR_CREATED=1
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/subrecon.XXXXXX")"

RAW_DOMAINS="${WORK_DIR}/domains_raw.txt"
CLEAN_DOMAINS="${WORK_DIR}/domains.txt"
TMP_FINAL="${RUN_DIR}/.sorted_alive_subs.tmp.$$"
FINAL_LIST="${RUN_DIR}/sorted_alive_subs.txt"

# ---------------------------------------------------------------------------
# Step 1: Enumerate subdomains
# ---------------------------------------------------------------------------
step "Running assetfinder against ${DOMAIN}"
assetfinder_cmd=(assetfinder --subs-only "$DOMAIN")
if (( HAS_TIMEOUT == 1 )); then
  assetfinder_cmd=(timeout -k 5 "$ASSETFINDER_TIMEOUT_S" "${assetfinder_cmd[@]}")
fi

af_status=0
"${assetfinder_cmd[@]}" > "$RAW_DOMAINS" || af_status=$?
if (( af_status != 0 )); then
  if (( HAS_TIMEOUT == 1 && (af_status == 124 || af_status == 137) )); then
    die "assetfinder timed out after ${ASSETFINDER_TIMEOUT_S}s for ${DOMAIN}." "$EXIT_RUNTIME"
  fi
  die "assetfinder failed with exit code ${af_status} for ${DOMAIN}." "$EXIT_RUNTIME"
fi

# ---------------------------------------------------------------------------
# Step 2: Sanitize, scope-filter, deduplicate, and sort candidates
# ---------------------------------------------------------------------------
step "Sanitizing and deduplicating candidate subdomains"
LC_ALL=C awk -v domain="$DOMAIN" '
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
  warn "No in-scope candidate subdomains found for ${DOMAIN}."
  : > "$TMP_FINAL"
  mv -f "$TMP_FINAL" "$FINAL_LIST"
  OUTPUT_READY=1
  step "Script Execution Completed"
  log "Total 0 alive subdomains found (out of 0 discovered)."
  log "Results saved to: ${FINAL_LIST}"
  exit "$EXIT_OK"
fi

log "Found ${found_count} unique in-scope candidate subdomains."

# ---------------------------------------------------------------------------
# Step 3: Probe for alive hosts & stream-normalize straight to output
# ---------------------------------------------------------------------------
step "Checking for alive domains (concurrency: ${CONCURRENCY}, timeout: ${HTTP_TIMEOUT_MS}ms)"
httprobe_cmd=(httprobe -c "$CONCURRENCY" -t "$HTTP_TIMEOUT_MS")
if (( PREFER_HTTPS == 1 )); then
  httprobe_cmd+=(--prefer-https)
fi

probe_status=0
"${httprobe_cmd[@]}" < "$CLEAN_DOMAINS" \
  | LC_ALL=C sed -E \
      -e 's/\r$//' \
      -e 's#^[a-zA-Z][a-zA-Z0-9+.-]*://##' \
      -e 's#/.*$##' \
      -e '/^[[:space:]]*$/d' \
  | LC_ALL=C sort -u -o "$TMP_FINAL" \
  || probe_status=$?

if (( probe_status != 0 )); then
  rm -f "$TMP_FINAL"
  die "httprobe pipeline failed with exit code ${probe_status}." "$EXIT_RUNTIME"
fi

mv -f "$TMP_FINAL" "$FINAL_LIST"
OUTPUT_READY=1

alive_count=$(awk 'END { print NR }' "$FINAL_LIST")
if (( alive_count == 0 )); then
  log "No alive hosts found among the ${found_count} candidates."
fi

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
step "Script Execution Completed"
log "Total ${alive_count} alive subdomains found (out of ${found_count} discovered)."
log "Results saved to: ${FINAL_LIST}"

