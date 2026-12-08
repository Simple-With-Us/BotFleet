#!/usr/bin/env bash
# Upload a native Mac archive's debug files to Sentry (BF-2767, the CI half
# of BF-2744).  Without them every in-app frame of a native Mac crash shows
# only the binary path, so a crash like BOTFLEET-87 cannot name the code
# that caused it.  scripts/mac-package.sh covers the local packaging path;
# the hosted native release workflow archives directly, so it calls this
# helper after its Archive step instead.
#
# Usage: native-mac-debug-files.sh <path-to.xcarchive>
#
# The caller supplies SENTRY_ORG, SENTRY_PROJECT and the already-resolved
# SENTRY_AUTH_TOKEN (in CI, from the workflow configuration and the
# infisical-secrets action with the synced GitHub secret as fallback).  The
# token is passed to sentry-cli through the environment only, never as an
# argument, and every token shape is redacted from sentry-cli's output
# before any of it is printed.  Nothing here can fail a release: a missing
# archive, destination, token or tool, and a failed upload alike, skip with
# a note and exit 0.  Sentry then simply stays unsymbolicated for that build.
set -uo pipefail

archive="${1:-}"
if [ -z "$archive" ]; then
  echo "usage: native-mac-debug-files.sh <path-to.xcarchive>" >&2
  exit 64
fi

sentry_org="${SENTRY_ORG:-}"
sentry_project="${SENTRY_PROJECT:-}"
token="${SENTRY_AUTH_TOKEN:-}"

if [ ! -d "$archive/dSYMs" ]; then
  echo "note: no dSYMs in $archive; skipping the Sentry debug-files upload"
  exit 0
fi
if [ -z "$sentry_org" ] || [ -z "$sentry_project" ]; then
  echo "note: SENTRY_ORG and SENTRY_PROJECT must be configured; skipping the Sentry debug-files upload"
  exit 0
fi
if [ -z "$token" ]; then
  echo "note: no SENTRY_AUTH_TOKEN resolved; Mac crashes stay unsymbolicated for this build"
  exit 0
fi
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  echo "::add-mask::$token"
fi

# Prefer an installed sentry-cli; otherwise use the pinned package the
# Sentry deploy workflow already runs, so CI needs no extra installer.
cli=()
if command -v sentry-cli >/dev/null 2>&1; then
  cli=(sentry-cli)
elif command -v npx >/dev/null 2>&1; then
  cli=(npx --yes @sentry/cli@2.58.6)
else
  echo "note: neither sentry-cli nor npx is on PATH; skipping the Sentry debug-files upload"
  exit 0
fi

log="$(mktemp "${TMPDIR:-/tmp}/sentry-debug-files.XXXXXXXX")"
SENTRY_AUTH_TOKEN="$token" SENTRY_ORG="$sentry_org" SENTRY_PROJECT="$sentry_project" \
  "${cli[@]}" debug-files upload --include-sources "$archive/dSYMs" >"$log" 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then
  echo "ok: Mac debug files uploaded to Sentry ($sentry_org/$sentry_project)"
else
  echo "warning: Sentry debug-files upload failed (rc=$rc); the release continues.  Tail:" >&2
  tail -n 15 "$log" | TOK="$token" perl -pe 'BEGIN{$t=$ENV{TOK}} s/\Q$t\E/[redacted]/g; s/sntry[su]_[A-Za-z0-9+\/=_.-]+/[redacted]/g; s/(Bearer\s+)\S+/${1}[redacted]/gi' >&2 || true
fi
rm -f "$log"
token=""
exit 0
