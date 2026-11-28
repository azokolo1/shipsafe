#!/usr/bin/env bash
# Helpers for oidc-check: prove what an assumed role can and cannot do.
# Every probe is harmless even if the permission unexpectedly exists (see oidc-check.yml).

# expect_denied CMD... : passes only if CMD fails with an IAM authorisation error.
expect_denied() {
  local out
  if out=$("$@" 2>&1); then
    echo "::error::UNEXPECTED SUCCESS: $*"
    return 1
  fi
  if grep -qE 'AccessDenied|not authorized|UnauthorizedOperation' <<<"$out"; then
    echo "denied as expected: $*"
  else
    echo "::error::failed, but not with an authorisation error: $*"
    echo "$out"
    return 1
  fi
}

# expect_allowed CMD... : passes unless CMD fails with an IAM authorisation error.
# (A call can be authorised and still fail, e.g. the platform cluster does not exist.)
expect_allowed() {
  local out
  if out=$("$@" 2>&1); then
    echo "allowed: $*"
    return 0
  fi
  if grep -qE 'AccessDenied|not authorized|UnauthorizedOperation' <<<"$out"; then
    echo "::error::UNEXPECTED DENY: $*"
    echo "$out"
    return 1
  fi
  echo "allowed (call failed for a non-IAM reason: $(head -1 <<<"$out")): $*"
}
