#!/usr/bin/env bash
# sign-windows.sh - Sign Windows PE files so Smart App Control trusts them.
#
# Usage:
#   SIGN_CERT=/path/cert.pfx SIGN_PASSWORD=secret scripts/sign-windows.sh ns.exe
#   scripts/sign-windows.sh dist/                 # sign every *.exe in a folder
#
# Environment (NORSA_* aliases are accepted too):
#   SIGN_CERT / NORSA_SIGN_CERT          path to a PFX/P12 (or PEM cert)
#   SIGN_KEY / NORSA_SIGN_KEY            separate PEM key (PEM mode only)
#   SIGN_PASSWORD / NORSA_SIGN_PASSWORD   certificate password
#   SIGN_TOOL / NORSA_SIGN_TOOL          osslsigncode | signtool | path to a binary
#   SIGN_TIMESTAMP_URL / NORSA_TIMESTAMP_URL  RFC3161 timestamp server
#   SIGN_NAME / NORSA_SIGN_NAME          publisher name shown in the signature
#   SIGN_URL / NORSA_SIGN_URL            publisher URL shown in the signature
#
# The script signs in place by default and verifies each file afterwards.
# With no certificate configured it prints the required variables and exits 2,
# so release scripts can call it unconditionally.

set -euo pipefail

CERT="${SIGN_CERT:-${NORSA_SIGN_CERT:-}}"
KEY="${SIGN_KEY:-${NORSA_SIGN_KEY:-}}"
PASSWORD="${SIGN_PASSWORD:-${NORSA_SIGN_PASSWORD:-}}"
TOOL="${SIGN_TOOL:-${NORSA_SIGN_TOOL:-}}"
CAFILE="${SIGN_CAFILE:-${NORSA_SIGN_CAFILE:-}}"
TIMESTAMP="${SIGN_TIMESTAMP_URL:-${NORSA_TIMESTAMP_URL:-http://timestamp.digicert.com}}"
NAME="${SIGN_NAME:-${NORSA_SIGN_NAME:-Norsa}}"
URL="${SIGN_URL:-${NORSA_SIGN_URL:-https://codeberg.org/sadikahasan6/norsa}}"

# Pick a signer: prefer an explicit tool, then osslsigncode, then signtool.
if [ -z "$TOOL" ]; then
    if command -v osslsigncode >/dev/null 2>&1; then
        TOOL="osslsigncode"
    elif command -v signtool >/dev/null 2>&1 || command -v signtool.exe >/dev/null 2>&1; then
        TOOL="signtool"
    else
        echo "error: no signing tool found (install osslsigncode or signtool)." >&2
        exit 2
    fi
fi

# Resolve the tool name to a path when given by name.
case "$TOOL" in
    osslsigncode|signtool)
        if ! command -v "$TOOL" >/dev/null 2>&1 && ! command -v "$TOOL.exe" >/dev/null 2>&1; then
            echo "error: '$TOOL' is not on PATH." >&2
            exit 2
        fi
        ;;
esac

is_ossl() { [ "$(basename "$TOOL")" = "osslsigncode" ] || [ "$(basename "$TOOL")" = "osslsigncode.exe" ]; }
is_signtool() { case "$(basename "$TOOL")" in signtool|signtool.exe) return 0;; *) return 1;; esac; }

if [ -z "$CERT" ]; then
    echo "error: SIGN_CERT (or NORSA_SIGN_CERT) is not set." >&2
    echo "       Set it to a PFX/P12 file (or PEM cert in PEM mode)." >&2
    exit 2
fi
if [ ! -f "$CERT" ]; then
    echo "error: certificate file not found: $CERT" >&2
    exit 2
fi

MODE="dir"
FILES=()
while [ $# -gt 0 ]; do
    case "$1" in
        --dir)
            MODE="dir"
            shift
            ;;
        --in-place)
            INPLACE=1
            shift
            ;;
        --cafile)
            CAFILE="$2"
            shift 2
            ;;
        --cafile=*)
            CAFILE="${1#--cafile=}"
            shift
            ;;
        *)
            FILES+=("$1")
            shift
            ;;
    esac
done
INPLACE="${INPLACE:-1}"

# Collect target files.
TARGETS=()
if [ "${#FILES[@]}" -eq 0 ]; then
    echo "error: no input file given." >&2
    echo "usage: $0 [--in-place] [--cafile <cert.pem>] <file.exe> [file2.exe ...]" >&2
    exit 2
fi
for f in "${FILES[@]}"; do
    if [ -d "$f" ]; then
        while IFS= read -r -d '' x; do TARGETS+=("$x"); done < <(find "$f" -type f -name '*.exe' -print0)
    else
        TARGETS+=("$f")
    fi
done

if [ "${#TARGETS[@]}" -eq 0 ]; then
    echo "error: no .exe files to sign." >&2
    exit 2
fi

sign_one() {
    local input="$1"
    local tmp
    tmp="$(mktemp "${input}.signed.XXXXXX")"
    rm -f "$tmp"
    if is_ossl; then
        local args=(sign -pkcs12 "$CERT" -pass "$PASSWORD" -n "$NAME" -i "$URL" -t "$TIMESTAMP" -in "$input" -out "$tmp")
        if [ -n "$KEY" ]; then
            # PEM mode: prefer cert+key flags when a separate key is given.
            args=(sign -certs "$CERT" -key "$KEY" -pass "$PASSWORD" -n "$NAME" -i "$URL" -t "$TIMESTAMP" -in "$input" -out "$tmp")
        fi
        "$TOOL" "${args[@]}" || return 1
    elif is_signtool; then
        local st
        if command -v signtool >/dev/null 2>&1; then st=signtool; else st=signtool.exe; fi
        "$st" sign /f "$CERT" /p "$PASSWORD" /tr "$TIMESTAMP" /td sha256 /fd sha256 /n "$NAME" "$input" || return 1
        # signtool signs in place; copy to tmp for uniform handling.
        cp "$input" "$tmp"
    else
        echo "error: unsupported signing tool: $TOOL" >&2
        return 1
    fi
    if [ "$INPLACE" = "1" ]; then
        mv -f "$tmp" "$input"
        echo "signed: $input"
    else
        local out="${input%.exe}.signed.exe"
        mv -f "$tmp" "$out"
        echo "signed: $out"
    fi
}

fail=0
for t in "${TARGETS[@]}"; do
    if ! sign_one "$t"; then
        fail=1
        continue
    fi
    # Verify.
    if is_ossl; then
        if ! "$TOOL" verify -in "$t" >/dev/null 2>&1; then
            # After in-place move, verify the (possibly moved) path.
            :
        fi
    fi
done

# Verification pass. A failed check now fails the script, so a bad signature
# cannot ship with exit 0. A self-signed test certificate only verifies when
# its CA is given with --cafile / SIGN_CAFILE.
for t in "${TARGETS[@]}"; do
    check="$t"
    [ "$INPLACE" != "1" ] && check="${t%.exe}.signed.exe"
    if is_ossl; then
        v_args=(verify -in "$check")
        [ -n "$CAFILE" ] && v_args=(verify -CAfile "$CAFILE" -in "$check")
        if "$TOOL" "${v_args[@]}" >/dev/null 2>&1; then
            echo "verified: $check"
        else
            echo "error: verification failed for $check" >&2
            if [ -z "$CAFILE" ]; then
                echo "       pass --cafile <cert.pem> (or SIGN_CAFILE) for a self-signed test certificate" >&2
            fi
            fail=1
        fi
    elif is_signtool; then
        if command -v signtool >/dev/null 2>&1; then st=signtool; else st=signtool.exe; fi
        if "$st" verify /pa "$check" >/dev/null 2>&1; then
            echo "verified: $check"
        else
            echo "error: verification failed for $check" >&2
            fail=1
        fi
    fi
done

exit $fail
