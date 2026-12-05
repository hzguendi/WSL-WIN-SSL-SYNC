#!/usr/bin/env bash

# ============================
# WSL Windows Certificate Sync
# ============================

# Errors are handled explicitly; -u and pipefail catch typos and failed pipelines
set -uo pipefail

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Variables
POWERSHELL="${POWERSHELL:-/mnt/c/WINDOWS/System32/WindowsPowerShell/v1.0/powershell.exe}"
WSL_CERT_IMPORT_DIR="/usr/local/share/ca-certificates/windows"
CA_BUNDLE="/etc/ssl/certs/ca-certificates.crt"
STAGE_DIR=""
ACTION=""
ACTION_FLAG=""
DOMAIN=""
RESET_CERTS=false
INCLUDE_INTERMEDIATE=false
DEBUG=false
VERBOSE=false

# ============================
# Helper Functions
# ============================

print_help() {
    echo -e "${BLUE}Usage:${NC} sudo $0 [OPTIONS]"
    echo -e "\nOptions:"
    echo -e "  -u        Update certificates from Windows to WSL (needs root)"
    echo -e "  -r        Remove previously imported Windows certificates (needs root)"
    echo -e "  -i        Also import intermediate CAs (Windows 'CA' store) with -u or -n"
    echo -e "  -t URL    Test an HTTPS URL or host[:port][/path] against the WSL certificates"
    echo -e "  -n        Dry-run (list certificates that would be imported, no changes)"
    echo -e "  -d        Debug mode (detailed logs)"
    echo -e "  -v        Verbose mode (even more detailed logs)"
    echo -e "  -h        Show this help message"

    echo -e "\n${YELLOW}Flag Compatibility:${NC}"
    echo -e "  - Only one of ${RED}-u${NC} (update), ${RED}-t${NC} (test) and ${RED}-n${NC} (dry-run) can be used at a time."
    echo -e "  - ${RED}-r${NC} (reset) must be used alone (only ${RED}-d${NC} or ${RED}-v${NC} can be added)."
    echo -e "  - ${RED}-i${NC} (intermediates) only works with ${RED}-u${NC} or ${RED}-n${NC}."
    echo -e "  - Cannot use both ${RED}-d${NC} (debug) and ${RED}-v${NC} (verbose) together."

    echo -e "\n${BLUE}Usage Examples:${NC}"
    echo -e "  sudo $0 -u"
    echo -e "    → Replaces the imported Windows certificates in WSL with the current ones."
    echo -e "  $0 -t example.com"
    echo -e "    → Tests if 'example.com' validates with the WSL certificates."
    echo -e "  $0 -n -i"
    echo -e "    → Lists root and intermediate certificates that would be imported."
    echo -e "  sudo $0 -u -d"
    echo -e "    → Updates certificates with debug logs enabled."
}

log() {
    local level=$1
    local message=$2
    case $level in
        INFO) echo -e "${BLUE}[INFO]${NC} $message" ;;
        SUCCESS) echo -e "${GREEN}[SUCCESS]${NC} $message" ;;
        WARN) echo -e "${YELLOW}[WARNING]${NC} $message" ;;
        ERROR) echo -e "${RED}[ERROR]${NC} $message" >&2 ;;
    esac
}

is_chatty() {
    [ "$DEBUG" = true ] || [ "$VERBOSE" = true ]
}

require_root() {
    if [ "$EUID" -ne 0 ]; then
        log ERROR "This action changes the system certificate store. Run it with sudo."
        exit 1
    fi
}

# Exits with one message listing every missing command
require_commands() {
    local missing=() cmd
    for cmd in "$@"; do
        command -v "$cmd" > /dev/null 2>&1 || missing+=("$cmd")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        log ERROR "Missing required commands: ${missing[*]}"
        log ERROR "On Debian/Ubuntu: sudo apt-get install ca-certificates openssl curl"
        exit 1
    fi
}

# Uses the default path, else powershell.exe from PATH (sudo usually drops the Windows PATH)
find_powershell() {
    if [ -x "$POWERSHELL" ]; then
        return
    fi
    local found
    found=$(command -v powershell.exe 2> /dev/null) || found=""
    if [ -n "$found" ]; then
        POWERSHELL=$found
        return
    fi
    log ERROR "PowerShell not found at $POWERSHELL or on PATH."
    log ERROR "Run this inside WSL with Windows interop enabled."
    exit 1
}

cleanup() {
    if [ -n "$STAGE_DIR" ] && [ -d "$STAGE_DIR" ]; then
        rm -rf "$STAGE_DIR"
    fi
}
trap cleanup EXIT

# ============================
# Windows Certificate Export
# ============================

# PowerShell writes each valid certificate to stdout as a PEM block preceded
# by a "THUMBPRINT:<hex>" line. Log messages go to stderr so stdout carries
# only certificate data. Nothing is written to a shared Windows folder.
# __LOG__ (true/false) and __STORES__ (comma-separated store names) are
# replaced before running. Self-signed certificates in the CA store are
# skipped: they are not real intermediates and should not become trust anchors.
PS_EXPORT_SCRIPT='
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
try {
    $env:PSModulePath = [Environment]::GetEnvironmentVariable("PSModulePath", "Machine")
    $log = [bool]::Parse("__LOG__")
    $now = Get-Date
    foreach ($store in "__STORES__".Split(",")) {
        foreach ($cert in Get-ChildItem -Path ("Cert:\LocalMachine\" + $store)) {
            if ($cert.NotAfter -le $now -or $cert.NotBefore -gt $now) {
                if ($log) {
                    [Console]::Error.WriteLine("Skipped (not valid now, expiry " + $cert.NotAfter + "): " + $cert.Subject)
                }
                continue
            }
            if ($store -eq "CA" -and $cert.Subject -eq $cert.Issuer) {
                if ($log) {
                    [Console]::Error.WriteLine("Skipped (self-signed in CA store): " + $cert.Subject)
                }
                continue
            }
            $base64 = [Convert]::ToBase64String($cert.RawData, [Base64FormattingOptions]::InsertLineBreaks) -replace "`r", ""
            [Console]::Out.Write("THUMBPRINT:" + $cert.Thumbprint + "`n-----BEGIN CERTIFICATE-----`n" + $base64 + "`n-----END CERTIFICATE-----`n")
            if ($log) {
                [Console]::Error.WriteLine("Exported [" + $store + "]: " + $cert.Subject + " | Issuer: " + $cert.Issuer + " | Expiry: " + $cert.NotAfter)
            }
        }
    }
} catch {
    [Console]::Error.WriteLine("PowerShell error: " + $_)
    exit 1
}
exit 0
'

# Exports valid Windows certificates into $STAGE_DIR/certs as <thumbprint>.crt
export_windows_certs() {
    local log_flag="false" stores="Root"
    is_chatty && log_flag="true"
    [ "$INCLUDE_INTERMEDIATE" = true ] && stores="Root,CA"

    STAGE_DIR=$(mktemp -d) || { log ERROR "Could not create a temporary directory."; exit 1; }
    mkdir -p "$STAGE_DIR/certs"

    log INFO "Exporting valid certificates from Windows store(s): ${stores//,/, }..."

    # -EncodedCommand (UTF-16LE base64) avoids quoting problems across the WSL/Windows boundary
    local script encoded
    script=${PS_EXPORT_SCRIPT//__LOG__/$log_flag}
    script=${script//__STORES__/$stores}
    if ! encoded=$(printf '%s' "$script" | iconv -f UTF-8 -t UTF-16LE | base64 -w0); then
        log ERROR "Could not encode the PowerShell command."
        exit 1
    fi

    if ! "$POWERSHELL" -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "$encoded" > "$STAGE_DIR/export.txt"; then
        log ERROR "PowerShell certificate export failed."
        exit 1
    fi

    # Split the stream into one file per certificate, named by thumbprint
    if ! tr -d '\r' < "$STAGE_DIR/export.txt" | awk -v dir="$STAGE_DIR/certs" '
        /^THUMBPRINT:[0-9A-Fa-f]+$/ { name = substr($0, 12); next }
        /^-----BEGIN CERTIFICATE-----$/ {
            if (name == "") { name = "cert" NR }
            out = dir "/" name ".crt"
        }
        out != "" { print > out }
        /^-----END CERTIFICATE-----$/ { if (out != "") close(out); out = ""; name = "" }
    '; then
        log ERROR "Could not split the exported certificates."
        exit 1
    fi

    # Check every certificate without changing it; drop anything OpenSSL cannot parse
    # so update-ca-certificates never sees it
    local cert
    for cert in "$STAGE_DIR"/certs/*.crt; do
        [ -f "$cert" ] || continue
        if ! openssl x509 -in "$cert" -noout > /dev/null 2>&1; then
            log WARN "Skipping unreadable certificate: $(basename "$cert")"
            rm -f "$cert"
        elif is_chatty; then
            log SUCCESS "Valid PEM certificate: $(basename "$cert")"
        fi
    done
}

# ============================
# Dry-Run: List Certificates Only
# ============================

dry_run_list_certs() {
    log INFO "Performing dry-run: nothing in WSL will be changed."
    export_windows_certs

    local cert count=0
    for cert in "$STAGE_DIR"/certs/*.crt; do
        [ -f "$cert" ] || continue
        count=$((count + 1))
        echo "  $(openssl x509 -in "$cert" -noout -subject -enddate 2> /dev/null | paste -sd '|' | sed 's/|/ | /')"
    done

    log SUCCESS "Dry-run completed: $count certificates would be imported."
}

# ============================
# Import Certificates into WSL
# ============================

import_certs_to_wsl() {
    local staged=() cert
    for cert in "$STAGE_DIR"/certs/*.crt; do
        [ -f "$cert" ] && staged+=("$cert")
    done

    # Leave the current store untouched if the export produced nothing
    if [ "${#staged[@]}" -eq 0 ]; then
        log ERROR "No valid certificates were exported from Windows. The WSL store was not changed."
        exit 1
    fi

    log INFO "Replacing imported Windows certificates in $WSL_CERT_IMPORT_DIR..."

    # Clear the target folder so certificates removed from Windows stop being trusted
    if ! rm -rf "$WSL_CERT_IMPORT_DIR" || ! mkdir -p "$WSL_CERT_IMPORT_DIR"; then
        log ERROR "Could not prepare $WSL_CERT_IMPORT_DIR."
        exit 1
    fi

    if ! install -m 0644 "${staged[@]}" "$WSL_CERT_IMPORT_DIR"/; then
        log ERROR "Failed to copy certificates into $WSL_CERT_IMPORT_DIR."
        exit 1
    fi
    log SUCCESS "Copied: ${#staged[@]} certificates."

    if ! update-ca-certificates --fresh; then
        log ERROR "update-ca-certificates failed."
        exit 1
    fi
    log SUCCESS "Updated WSL certificate store."
}

# ============================
# Test a URL with cURL
# ============================

test_certificate() {
    local target=$DOMAIN
    target=${target#https://}
    if [[ $target == http://* ]]; then
        log WARN "http:// given; testing over https:// instead."
        target=${target#http://}
    fi

    # host (name, IPv4 or [IPv6]), optional :port, optional /path
    local pattern='^([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?|\[[0-9A-Fa-f:.]+\])(:[0-9]{1,5})?(/[^[:space:]]*)?$'
    if [[ ! $target =~ $pattern ]]; then
        log ERROR "Invalid URL or host: $DOMAIN"
        exit 1
    fi

    local url="https://$target"
    local opts=(--cacert "$CA_BUNDLE" --connect-timeout 10 --max-time 30 -o /dev/null)
    log INFO "Testing SSL connection to $url..."

    local rc
    if [ "$VERBOSE" = true ]; then
        curl -v "${opts[@]}" "$url"
        rc=$?
    elif [ "$DEBUG" = true ]; then
        curl -sS "${opts[@]}" -w "HTTP status: %{http_code}\n" "$url"
        rc=$?
    else
        curl -s "${opts[@]}" "$url"
        rc=$?
    fi

    case $rc in
        0) log SUCCESS "Certificate is working!"; return 0 ;;
        60) log ERROR "Certificate verification failed: the server's certificate is not trusted, or does not match the host name." ;;
        35|58|59|77|80|83|90|91) log ERROR "TLS error (curl exit code $rc); this may not be a missing certificate." ;;
        6) log ERROR "Could not resolve host: $target" ;;
        7) log ERROR "Could not connect to $target" ;;
        28) log ERROR "Connection timed out." ;;
        *) log ERROR "Request failed (curl exit code $rc)." ;;
    esac
    exit 1
}

# ============================
# Remove imported Windows certificates
# ============================

reset_wsl_certs() {
    log INFO "Removing imported Windows certificates..."
    if ! rm -rf "$WSL_CERT_IMPORT_DIR"; then
        log ERROR "Failed to remove $WSL_CERT_IMPORT_DIR."
        exit 1
    fi
    if ! update-ca-certificates --fresh; then
        log ERROR "Failed to update CA certificates."
        exit 1
    fi
    log SUCCESS "WSL root certificates reset to the system defaults."
}

# ============================
# Argument Parsing
# ============================

set_action() {
    local action=$1 flag=$2
    if [ -n "$ACTION" ] && [ "$ACTION" != "$action" ]; then
        log ERROR "Options -$ACTION_FLAG and -$flag cannot be used together."
        print_help
        exit 1
    fi
    ACTION=$action
    ACTION_FLAG=$flag
}

while getopts "ut:ndvhri" opt; do
    case "$opt" in
        u) set_action update u ;;
        t) set_action test t; DOMAIN="$OPTARG" ;;
        n) set_action dry-run n ;;
        r) RESET_CERTS=true ;;
        i) INCLUDE_INTERMEDIATE=true ;;
        d) DEBUG=true ;;
        v) VERBOSE=true ;;
        h) print_help; exit 0 ;;
        *) log ERROR "Invalid option"; print_help; exit 1 ;;
    esac
done
shift $((OPTIND - 1))

if [ "$#" -gt 0 ]; then
    log ERROR "Unexpected argument: $1"
    print_help
    exit 1
fi

if [ "$DEBUG" = true ] && [ "$VERBOSE" = true ]; then
    log ERROR "Options -d and -v cannot be used together."
    exit 1
fi

# -u already replaces the whole imported set, and resetting first would leave
# the store without the Windows certificates if the export then failed
if [ "$RESET_CERTS" = true ] && [ -n "$ACTION" ]; then
    log ERROR "Option -r cannot be used with -$ACTION_FLAG."
    exit 1
fi

if [ "$INCLUDE_INTERMEDIATE" = true ] && [ "$ACTION" != "update" ] && [ "$ACTION" != "dry-run" ]; then
    log ERROR "Option -i can only be used with -u or -n."
    exit 1
fi

# ============================
# Main Execution Logic
# ============================

EXPORT_COMMANDS=(iconv base64 mktemp awk tr openssl)

if [ "$ACTION" = "update" ]; then
    require_root
    require_commands "${EXPORT_COMMANDS[@]}" install update-ca-certificates
    find_powershell
    export_windows_certs
    import_certs_to_wsl
elif [ "$ACTION" = "test" ]; then
    require_commands curl
    test_certificate
elif [ "$ACTION" = "dry-run" ]; then
    require_commands "${EXPORT_COMMANDS[@]}" paste sed
    find_powershell
    dry_run_list_certs
elif [ "$RESET_CERTS" = true ]; then
    require_root
    require_commands update-ca-certificates
    reset_wsl_certs
else
    log ERROR "No action specified."
    print_help
    exit 1
fi
