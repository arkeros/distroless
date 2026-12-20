#!/usr/bin/env bash
# Every mirror_push signer runs cosign off TUF: `--signing-config` and
# `--trusted-root` name pinned files that ship in its runfiles. Without them
# `cosign sign` and `cosign attest` fetch the signing config from TUF into a
# cache the publish workers share, and lose the race for it ("tuf refresh
# failed: failed to persist metadata"). See //oci:sigstore_signing_config.
set -o errexit -o nounset -o pipefail

status=0
for script in "$@"; do
    fixed=$(grep -m1 '^readonly FIXED_ARGS=' "${script}") || {
        echo "FAIL: ${script} has no FIXED_ARGS line" >&2
        status=1
        continue
    }
    for flag in --signing-config --trusted-root; do
        # FIXED_ARGS holds repr()'d words: "--flag" "path".
        value=""
        pattern="[\"']${flag}[\"'] [\"']([^\"']+)[\"']"
        if [[ "${fixed}" =~ ${pattern} ]]; then
            value="${BASH_REMATCH[1]}"
        fi
        if [[ -z "${value}" ]]; then
            echo "FAIL: ${script} does not pass ${flag}" >&2
            status=1
        elif [[ ! -s "${value}" ]]; then
            echo "FAIL: ${script} passes ${flag} ${value}, which is not in its runfiles" >&2
            status=1
        fi
    done
done
exit "${status}"
