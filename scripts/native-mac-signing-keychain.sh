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

KEYCHAIN_PASSWORD="${KEYCHAIN_PASSWORD:-}"
CERT_PASSPHRASE="${CERT_PASSPHRASE:-}"

if [ -z "$KEYCHAIN_PASSWORD" ]; then
    echo "the keychain password is missing" >&2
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

security list-keychains -d user -s "$KEYCHAIN" login.keychain

# The key is in place; prove it, so a failure here is a loud one.
security find-identity -v -p codesigning "$KEYCHAIN"
