#!/bin/bash
# Create a throwaway signing keychain and import the Developer ID certificate
# into it, with neither secret ever in a process argument.
#
# Why this exists (BF-2722): `security create-keychain -p "$PW"`,
# `security unlock-keychain -p "$PW"`, `security import -P "$PASSPHRASE"` and
# `security set-key-partition-list -k "$PW"` all put the secret in argv, where
# any process of the same user on the runner can read it with `ps`.  The
# `security` tool reads the same passwords from stdin when they are not given
# as flags, so this helper feeds them there instead.
#
# The keychain password and the certificate passphrase arrive in the
# environment (KEYCHAIN_PASSWORD, CERT_PASSPHRASE).  They are never written
# to a file, never echoed, and never passed as an argument to anything.
#
# Usage: native-mac-signing-keychain.sh <keychain-path> <certificate-p12-path>
#
# The keychain is left unlocked and on the user's search list, which is what
# the signing job needs next; the caller deletes the file afterwards.
set -euo pipefail

if [ "$#" -ne 2 ]; then
    echo "usage: $0 <keychain-path> <certificate-p12-path>" >&2
    exit 64
fi

KEYCHAIN="$1"
CERTIFICATE="$2"

# The keychain list as it stands, so a test can put it back.
ORIGINAL_KEYCHAINS="$(security list-keychains -d user | tr -d '"' | tr '\n' ' ')"

KEYCHAIN_PASSWORD="${KEYCHAIN_PASSWORD:-}"
CERT_PASSPHRASE="${CERT_PASSPHRASE:-}"

if [ -z "$KEYCHAIN_PASSWORD" ]; then
    echo "the keychain password is missing" >&2
    exit 65
fi
if [ -z "$CERT_PASSPHRASE" ]; then
    echo "the certificate passphrase is missing" >&2
    exit 65
fi
if [ ! -f "$CERTIFICATE" ]; then
    echo "the certificate file is not there" >&2
    exit 66
fi

# `security` prompts for the new keychain password and its retype, then for
# the unlock, then for the certificate passphrase.  Each one reads stdin, so
# the secret never reaches a command line: the value is printed into the
# prompt's input, never named as an argument.
printf '%s\n%s\n' "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PASSWORD" \
    | security create-keychain "$KEYCHAIN"
printf '%s\n' "$KEYCHAIN_PASSWORD" | security unlock-keychain "$KEYCHAIN"
security set-keychain-settings -lut 21600 "$KEYCHAIN"

# The trusted applications decide which programs may use the key without a
# prompt.  The signing job allows any application (-A); the native host job
# allows codesign alone (-T).  TRUSTED_APPLICATIONS carries that choice, so
# each job keeps exactly the access scope it has today.
TRUSTED_APPLICATIONS="${TRUSTED_APPLICATIONS:-}"
ACCESS_ARGS=(-A)
if [ -n "$TRUSTED_APPLICATIONS" ]; then
    ACCESS_ARGS=(-T "$TRUSTED_APPLICATIONS")
fi

# No -P: the passphrase goes in on stdin, so it is not in the process list.
printf '%s\n' "$CERT_PASSPHRASE" \
    | security import "$CERTIFICATE" "${ACCESS_ARGS[@]}" -t cert -f pkcs12 -k "$KEYCHAIN"

# The partition list needs the keychain password too; it reads it from stdin
# when -k is absent.
printf '%s\n' "$KEYCHAIN_PASSWORD" \
    | security set-key-partition-list -S apple-tool:,apple: "$KEYCHAIN"

if [ "${RESTORE_KEYCHAIN_LIST:-0}" = "1" ]; then
    # The caller is a test: put the user's own keychain list back.
    security list-keychains -d user -s "$ORIGINAL_KEYCHAINS"
else
    security list-keychains -d user -s "$KEYCHAIN" login.keychain
fi

# The key is in place; prove it, so a failure here is a loud one.
# `security find-identity` exits 0 even when it found nothing, so the count in
# its own output is what says whether the import gave us a usable identity.
IDENTITIES="$(security find-identity -v -p codesigning "$KEYCHAIN" | sed -n 's/^ *\([0-9][0-9]*\) valid identities found.*/\1/p' | head -1)"
if [ -z "$IDENTITIES" ] || [ "$IDENTITIES" -lt 1 ]; then
    echo "the certificate did not give a usable code-signing identity" >&2
    security find-identity -v -p codesigning "$KEYCHAIN" >&2 || true
    exit 70
fi
