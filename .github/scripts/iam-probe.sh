#!/usr/bin/env bash
# Helpers for oidc-check: prove what an assumed role can and cannot do.
# Every probe is harmless even if the permission unexpectedly exists (see oidc-check.yml).
# Probes record failures and carry on, so one run reports every result;
# call probe_summary last to fail the step if anything was wrong.

PROBE_FAILURES=0
AUTHZ_ERROR='AccessDenied|not authorized|UnauthorizedOperation'

# expect_denied CMD... : passes only if CMD fails with an IAM authorisation error.
expect_denied() {
  local out
  if out=$("$@" 2>&1); then
    echo "::error::UNEXPECTED SUCCESS: $*"
    PROBE_FAILURES=$((PROBE_FAILURES + 1))
  elif grep -qE "$AUTHZ_ERROR" <<<"$out"; then
    echo "denied as expected: $*"
  else
    echo "::error::failed, but not with an authorisation error: $*"
    echo "$out"
    PROBE_FAILURES=$((PROBE_FAILURES + 1))
  fi
  return 0
}

# expect_allowed CMD... : passes unless CMD fails with an IAM authorisation error.
# (A call can be authorised and still fail, e.g. the platform cluster does not exist.)
expect_allowed() {
  local out
  if out=$("$@" 2>&1); then
    echo "allowed: $*"
  elif grep -qE "$AUTHZ_ERROR" <<<"$out"; then
    echo "::error::UNEXPECTED DENY: $*"
    echo "$out"
    PROBE_FAILURES=$((PROBE_FAILURES + 1))
  else
    echo "allowed (call failed for a non-IAM reason: $(head -1 <<<"$out")): $*"
  fi
  return 0
}

probe_summary() {
  if [ "$PROBE_FAILURES" -ne 0 ]; then
    echo "::error::${PROBE_FAILURES} probe(s) did not behave as expected"
    return 1
  fi
  echo "all probes behaved as expected"
}
