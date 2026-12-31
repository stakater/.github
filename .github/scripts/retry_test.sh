#!/usr/bin/env bash
# retry_test.sh — table tests for the registry-push retry: .github/scripts/retry.sh (used by the
# operator build and chart-push actions) and helm.mk's helm-push (its inline copy). Each case runs
# a fake command that fails a set number of times with a given error, then succeeds, and asserts
# the outcome and how often the fake ran. Run: bash .github/scripts/retry_test.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
retry="$here/retry.sh"
helm_mk="$here/../makefiles/helm.mk"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

blob='error from registry: blob unknown to registry - sha256:abc'
manifest='Error: failed to perform "Push" on destination: response status code 400: manifest blob unknown: blob unknown to registry: sha256:abc'
gateway='Error: response status code 503: Service Unavailable'
badgw='Error: 502 Bad Gateway'
denied='Error: response status code 401: unauthorized: authentication required'
notag='Error: ghcr.io/x/y:v1: not found'

# flaky <fail-count> <counter-file> <exit-code> <stderr-message>: fails the first <fail-count>
# calls with <stderr-message> and <exit-code>, then succeeds.
cat >"$work/flaky" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$2" 2>/dev/null || echo 0) + 1 ))
echo "$n" >"$2"
if [ "$n" -le "$1" ]; then echo "$4" >&2; exit "$3"; fi
echo "pushed"
EOF
chmod +x "$work/flaky"

# fake helm for helm.mk: ignores helm's arguments (records them) and behaves like flaky, driven by env.
cat >"$work/helm" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$FAKE_ARGS"
exec "$FAKE_FLAKY" "$FAKE_FAILS" "$FAKE_COUNTER" "$FAKE_CODE" "$FAKE_MSG"
EOF
chmod +x "$work/helm"

# args: records its arguments one per line, so word splitting and quoting are visible.
cat >"$work/args" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$ARGS_OUT"
EOF
chmod +x "$work/args"

# fakebin/sleep records each wait instead of sleeping, so the backoff cap is testable.
mkdir -p "$work/fakebin"
cat >"$work/fakebin/sleep" <<'EOF'
#!/usr/bin/env bash
echo "$1" >>"$SLEEP_LOG"
EOF
chmod +x "$work/fakebin/sleep"

# bash-ec: a make SHELL that runs recipes the way kubebuilder Makefiles do
# (SHELL = /usr/bin/env bash -o pipefail, .SHELLFLAGS = -ec). Works with any GNU make version.
cat >"$work/bash-ec" <<'EOF'
#!/usr/bin/env bash
exec bash -o pipefail -e "$@"
EOF
chmod +x "$work/bash-ec"

runs() { cat "$1" 2>/dev/null || echo 0; }

# check_sleeps <name> <log> <want>: the waits, space-separated.
check_sleeps() {
	local got
	got=$(tr '\n' ' ' <"$2" 2>/dev/null | sed 's/ $//')
	if [ "$got" = "$3" ]; then
		echo "ok   $1"
	else
		echo "FAIL $1: waits '$got', want '$3'"
		failures=$((failures + 1))
	fi
}

# check <name> <got-exit> <want-exit> <got-runs> <want-runs> [<output-file> <want-substring>]
# want-exit "nonzero" accepts any failure (make reports a failed recipe as its own exit 2).
check() {
	local name=$1 got_exit=$2 want_exit=$3 got_runs=$4 want_runs=$5 out=${6:-} want_out=${7:-}
	local ok=1
	if [ "$want_exit" = nonzero ]; then [ "$got_exit" != 0 ] || ok=0; else [ "$got_exit" = "$want_exit" ] || ok=0; fi
	[ "$got_runs" = "$want_runs" ] || ok=0
	if [ -n "$want_out" ] && ! grep -qF -- "$want_out" "$out"; then ok=0; fi
	if [ "$ok" = 1 ]; then
		echo "ok   $name"
	else
		echo "FAIL $name: exit=$got_exit runs=$got_runs, want exit=$want_exit runs=$want_runs${want_out:+ and output containing '$want_out'}"
		[ -n "$out" ] && sed 's/^/    /' "$out"
		failures=$((failures + 1))
	fi
}

# The shared table, run against both implementations:
#   name | attempts | fail-count | exit-code | message | want-ok (0/1) | want-runs | want-out
table() {
	cat <<EOF
first-try-succeeds|3|0|1|$blob|0|1|
blob-unknown-succeeds-second|3|1|1|$blob|0|2|transient registry error
manifest-blob-succeeds-last|3|2|1|$manifest|0|3|
5xx-is-transient|3|1|1|$gateway|0|2|
502-is-transient|3|1|1|$badgw|0|2|
gives-up-after-attempts|3|5|1|$blob|1|3|giving up
one-attempt-means-no-retry|1|1|1|$blob|1|1|giving up
auth-error-not-retried|3|5|1|$denied|1|1|not a transient registry error
stderr-still-shown|3|5|1|$denied|1|1|authentication required
bad-tag-not-retried|3|5|1|$notag|1|1|not a transient registry error
exit-126-not-retried|3|5|126|$blob|1|1|
EOF
}

echo "-- retry.sh"
while IFS='|' read -r name attempts fails code msg want_fail want_runs want_out; do
	counter="$work/r-$name.count" got=0
	RETRY_DELAY=0 bash "$retry" "$attempts" "$work/flaky" "$fails" "$counter" "$code" "$msg" \
		>"$work/r-$name.out" 2>&1 || got=$?
	want_exit=0
	[ "$want_fail" = 1 ] && want_exit=$code
	check "retry.sh $name" "$got" "$want_exit" "$(runs "$counter")" "$want_runs" "$work/r-$name.out" "$want_out"
done < <(table)

# RETRY_EXTRA_RE adds a caller-specific transient error (the oras tag step's read-after-write 404);
# without it the same "not found" is not retried (bad-tag-not-retried above).
counter="$work/r-extra.count" got=0
RETRY_EXTRA_RE='manifest unknown|: not found' RETRY_DELAY=0 bash "$retry" 3 "$work/flaky" 1 "$counter" 1 "$notag" \
	>"$work/r-extra.out" 2>&1 || got=$?
check "retry.sh extra-pattern-retried" "$got" 0 "$(runs "$counter")" 2 "$work/r-extra.out" "transient registry error"
counter="$work/r-extra-denied.count" got=0
RETRY_EXTRA_RE='manifest unknown|: not found' RETRY_DELAY=0 bash "$retry" 3 "$work/flaky" 5 "$counter" 1 "$denied" \
	>"$work/r-extra-denied.out" 2>&1 || got=$?
check "retry.sh extra-pattern-keeps-auth-fatal" "$got" 1 "$(runs "$counter")" 1 "$work/r-extra-denied.out" "not a transient registry error"

# A missing command exits 127: it can never succeed on a retry.
got=0
RETRY_DELAY=0 bash "$retry" 3 "$work/no-such-command" >"$work/missing.out" 2>&1 || got=$?
check "retry.sh missing-command-not-retried" "$got" 127 1 1 "$work/missing.out" "could not run"

# Arguments reach the command exactly: spaces, quotes and a literal $x are not re-split or expanded.
got=0
ARGS_OUT="$work/args.out" RETRY_DELAY=0 bash "$retry" 3 "$work/args" 'a b' "it's" '"q"' '$x' "" \
	>/dev/null 2>&1 || got=$?
printf '%s\n' 'a b' "it's" '"q"' '$x' "" >"$work/args.want"
if [ "$got" = 0 ] && cmp -s "$work/args.out" "$work/args.want"; then
	echo "ok   retry.sh arguments-passed-verbatim"
else
	echo "FAIL retry.sh arguments-passed-verbatim: exit=$got"; diff "$work/args.want" "$work/args.out" || true
	failures=$((failures + 1))
fi

# Under bash -e a failed attempt must still be caught and retried, not end the script.
counter="$work/r-errexit.count" got=0
RETRY_DELAY=0 bash -e "$retry" 3 "$work/flaky" 1 "$counter" 1 "$blob" >"$work/r-errexit.out" 2>&1 || got=$?
check "retry.sh retries-under-bash-e" "$got" 0 "$(runs "$counter")" 2 "$work/r-errexit.out" "transient registry error"

# Each wait doubles and is capped at 60s: 40, then 60 (not 80), then 60 (not 160).
counter="$work/r-cap.count" got=0
SLEEP_LOG="$work/r-cap.sleeps" PATH="$work/fakebin:$PATH" RETRY_DELAY=40 \
	bash "$retry" 4 "$work/flaky" 3 "$counter" 1 "$blob" >"$work/r-cap.out" 2>&1 || got=$?
check "retry.sh backoff-succeeds-after-capped-waits" "$got" 0 "$(runs "$counter")" 4 "$work/r-cap.out" "retrying in 60s"
check_sleeps "retry.sh backoff-capped-at-60s" "$work/r-cap.sleeps" "40 60 60"

# Usage errors exit 2 and run nothing. "08" is rejected: bash arithmetic would read it as octal.
for bad in "x|" "0|" "3|RETRY_DELAY=abc" "3|RETRY_DELAY=0.5" "3|RETRY_DELAY=-1" "3|RETRY_DELAY=08"; do
	attempts=${bad%%|*} env_kv=${bad#*|}
	counter="$work/usage-$attempts-${env_kv//[^a-z0-9]/_}.count" got=0
	env RETRY_DELAY=0 ${env_kv:+"$env_kv"} bash "$retry" "$attempts" "$work/flaky" 0 "$counter" 1 x \
		>"$work/usage.out" 2>&1 || got=$?
	check "retry.sh usage-error attempts=$attempts ${env_kv:-}" "$got" 2 "$(runs "$counter")" 0 "$work/usage.out" "usage"
done

# helm_push <name> <attempts> <fails> <code> <msg> [extra make args...]: runs helm.mk's helm-push
# with the fake helm; leaves the exit in $got and the output in $work/h-<name>.out.
helm_push() {
	local name=$1 attempts=$2 fails=$3 code=$4 msg=$5
	shift 5
	got=0
	FAKE_FLAKY="$work/flaky" FAKE_FAILS="$fails" FAKE_COUNTER="$work/h-$name.count" FAKE_CODE="$code" \
		FAKE_MSG="$msg" FAKE_ARGS="$work/h-$name.args" \
		make --no-print-directory -f "$helm_mk" helm-push HELM="$work/helm" HELM_CHART_NAME=demo \
		CHART_VERSION=1.2.3 HELM_REGISTRY=registry.invalid/charts HELM_PUSH_ATTEMPTS="$attempts" \
		HELM_PUSH_RETRY_DELAY=0 "$@" >"$work/h-$name.out" 2>&1 || got=$?
}

echo "-- helm.mk helm-push"
while IFS='|' read -r name attempts fails code msg want_fail want_runs want_out; do
	helm_push "$name" "$attempts" "$fails" "$code" "$msg"
	want_exit=0
	[ "$want_fail" = 1 ] && want_exit=nonzero
	check "helm.mk $name" "$got" "$want_exit" "$(runs "$work/h-$name.count")" "$want_runs" "$work/h-$name.out" "$want_out"
done < <(table)

# helm push is called with the packaged chart and the OCI registry.
helm_push push-args 3 0 1 x
printf '%s\n' push dist/demo-1.2.3.tgz oci://registry.invalid/charts >"$work/push-args.want"
if [ "$got" = 0 ] && cmp -s "$work/h-push-args.args" "$work/push-args.want"; then
	echo "ok   helm.mk push-arguments"
else
	echo "FAIL helm.mk push-arguments: exit=$got"; diff "$work/push-args.want" "$work/h-push-args.args" || true
	failures=$((failures + 1))
fi

# A missing helm exits 127: never retried.
got=0
make --no-print-directory -f "$helm_mk" helm-push HELM="$work/no-such-helm" HELM_CHART_NAME=demo \
	CHART_VERSION=1 HELM_PUSH_RETRY_DELAY=0 >"$work/h-missing.out" 2>&1 || got=$?
check "helm.mk missing-helm-not-retried" "$got" nonzero 0 0 "$work/h-missing.out" "not retrying"
if [ "$(grep -c 'retrying in' "$work/h-missing.out")" != 0 ]; then
	echo "FAIL helm.mk missing-helm-not-retried: it retried"; failures=$((failures + 1))
fi

# Under kubebuilder's shell flags (bash -o pipefail -ec) a failed push must still be retried.
helm_push errexit 3 1 1 "$blob" SHELL="$work/bash-ec"
check "helm.mk retries-under-shellflags-ec" "$got" 0 "$(runs "$work/h-errexit.count")" 2 "$work/h-errexit.out" "transient registry error"
helm_push errexit-auth 3 5 1 "$denied" SHELL="$work/bash-ec"
check "helm.mk auth-error-under-shellflags-ec" "$got" nonzero "$(runs "$work/h-errexit-auth.count")" 1 "$work/h-errexit-auth.out" "not a transient registry error"

# Each wait doubles and is capped at 60s.
SLEEP_LOG="$work/h-cap.sleeps" PATH="$work/fakebin:$PATH" helm_push cap 4 3 1 "$blob" HELM_PUSH_RETRY_DELAY=40
check "helm.mk backoff-succeeds-after-capped-waits" "$got" 0 "$(runs "$work/h-cap.count")" 4 "$work/h-cap.out" "retrying in 60s"
check_sleeps "helm.mk backoff-capped-at-60s" "$work/h-cap.sleeps" "40 60 60"

# Bad settings fail before any push. "08" is rejected: shell arithmetic would read it as octal.
for bad in "HELM_PUSH_ATTEMPTS=0" "HELM_PUSH_ATTEMPTS=x" "HELM_PUSH_RETRY_DELAY=0.5" "HELM_PUSH_RETRY_DELAY=-1" "HELM_PUSH_RETRY_DELAY=08"; do
	helm_push "usage-${bad//[^A-Za-z0-9]/_}" 3 0 1 x "$bad"
	check "helm.mk usage-error $bad" "$got" nonzero "$(runs "$work/h-usage-${bad//[^A-Za-z0-9]/_}.count")" 0 \
		"$work/h-usage-${bad//[^A-Za-z0-9]/_}.out" "ERROR"
done

# The two classifiers must stay identical.
script_re=$(sed -n "s/^[[:space:]]*grep -qiE '\(.*\)' \"\$1\" \&\& return 0$/\1/p" "$retry")
mk_re=$(sed -n 's/^REGISTRY_TRANSIENT_RE := //p' "$helm_mk")
if [ -n "$script_re" ] && [ "$script_re" = "$mk_re" ]; then
	echo "ok   classifiers-identical"
else
	echo "FAIL classifiers-identical:"; echo "    retry.sh: $script_re"; echo "    helm.mk:  $mk_re"
	failures=$((failures + 1))
fi

if [ "$failures" -gt 0 ]; then
	echo "$failures case(s) failed"
	exit 1
fi
echo "OK retry.sh helm.mk"
