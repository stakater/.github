#!/usr/bin/env bash
# retry.sh <attempts> <command...> — run a registry push, retrying with backoff on a transient
# registry error.
#
# GHCR intermittently rejects a push with "blob unknown to registry" (docker push) or "manifest
# blob unknown" (helm push / oras): the layer was just uploaded but the registry has not made it
# visible when the manifest that references it arrives. A rerun of the same push passes, and a
# push is idempotent per digest (blobs that landed are skipped), so retrying the same command is
# safe.
#
# Only a transient error is retried (see is_transient). Anything else (a failed login, a missing
# token, a bad tag, a command that can't run) fails at once with its own exit code, because a
# retry cannot fix it. Only wrap pushes with this: retrying a build would hide real failures.
# A 429 (rate limit) and network errors (connection reset, timeout) are deliberately not retried:
# a few seconds' wait does not clear a rate limit, and a network error is not the registry race
# this works around, so a rerun of the job is the right fix for both.
#
# RETRY_DELAY (whole seconds, default 5, no leading zero) is the first wait; it doubles after each
# failed attempt, and each wait is capped at 60s. The script also works under `bash -e`.
#
# RETRY_EXTRA_RE (optional, extended regex) adds errors that are transient for one caller's command
# only, e.g. the 404 of `oras tag` reading a chart the step before has just pushed. It stays out of
# the shared classifier, so a push never retries a real "not found".
#
# helm.mk carries the same classifier inline (REGISTRY_TRANSIENT_RE), because callers download
# that makefile on its own. Keep the two patterns identical; retry_test.sh runs one table
# against both.
set -uo pipefail

usage() {
	echo "usage: retry.sh <attempts> <command...>   (RETRY_DELAY: whole seconds)" >&2
	exit 2
}

# is_transient <file>: the registry-side errors a rerun fixes. "blob unknown" covers both the
# docker ("blob unknown to registry") and helm/oras ("manifest blob unknown") wording; a 5xx is
# the registry failing, not the request.
is_transient() {
	grep -qiE 'blob unknown|status code 5[0-9][0-9]|HTTP status: 5[0-9][0-9]|(502 Bad Gateway|503 Service Unavailable|504 Gateway Time-?out)' "$1" && return 0
	[ -n "${RETRY_EXTRA_RE:-}" ] && grep -qiE -- "$RETRY_EXTRA_RE" "$1"
}

attempts=${1:-}
delay=${RETRY_DELAY:-5}
if ! [[ "$attempts" =~ ^[1-9][0-9]*$ ]] || ! [[ "$delay" =~ ^(0|[1-9][0-9]*)$ ]] || [ $# -lt 2 ]; then
	usage
fi
shift

errf=$(mktemp)
trap 'rm -f "$errf"' EXIT

n=1
while true; do
	# stdout streams live; stderr is captured to classify the failure, then shown.
	rc=0
	"$@" 2>"$errf" || rc=$?
	cat "$errf" >&2
	if [ "$rc" -eq 0 ]; then
		exit 0
	fi
	if [ "$rc" -eq 126 ] || [ "$rc" -eq 127 ]; then
		echo "retry.sh: could not run '$1' (exit $rc); not retrying" >&2
		exit "$rc"
	fi
	if ! is_transient "$errf"; then
		echo "retry.sh: '$*' failed (exit $rc) with an error that is not a transient registry error; not retrying" >&2
		exit "$rc"
	fi
	if [ "$n" -ge "$attempts" ]; then
		echo "retry.sh: '$*' failed $n time(s) with a transient registry error, giving up (exit $rc)" >&2
		exit "$rc"
	fi
	if [ "$delay" -gt 60 ]; then delay=60; fi
	echo "retry.sh: '$*' hit a transient registry error (exit $rc), attempt $n/$attempts; retrying in ${delay}s" >&2
	sleep "$delay"
	delay=$((delay * 2))
	n=$((n + 1))
done
