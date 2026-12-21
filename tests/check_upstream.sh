#!/usr/bin/env bash
#
# tests/check_upstream.sh: has Amass changed which data sources read an API key?
#
# Usage:
#   ./tests/check_upstream.sh            # check upstream's default branch
#   ./tests/check_upstream.sh DIR        # check an Amass source tree on disk
#
# Exits 1 when the list differs from KNOWN below. Then update SOURCE_INFO in
# amass_wizard.sh, and KNOWN here.
set -euo pipefail

# Plugins that read credentials as of Amass v5.1.3. hunterio is in the source
# tree but not enabled.
KNOWN="aviato binaryedge chaos dnsrepo hunterio leakix passivetotal prospeo securitytrails virustotal zetalytics"

src="${1:-}"
if [[ -z "$src" ]]; then
  src="$(mktemp -d)"
  trap 'rm -rf "$src"' EXIT
  git clone -q --depth 1 https://github.com/owasp-amass/amass "$src"
fi
[[ -d "$src/engine/plugins" ]] || { echo "No engine/plugins in $src: Amass's layout has changed." >&2; exit 1; }

# A plugin is a file, or a directory when it lives in api/<name>/.
found="$(cd "$src/engine/plugins" &&
  grep -rlE 'GetDataSourceConfig\(|GetAPI\(|CredentialFields\(|Credentials: +\[\]string' --include='*.go' --exclude='*_test.go' . |
  grep -v '^\./support/' |
  sed -E 's#^\./api/([^/]+)/.*#\1#; s#^\./(.*/)?##; s#\.go$##' | sort -u)"
known="$(tr ' ' '\n' <<<"$KNOWN" | sort -u)"

if [[ "$found" == "$known" ]]; then
  echo "No change: the same plugins read API keys as in v5.1.3."
  exit 0
fi
echo "Amass changed which plugins read API keys ('>' is new, '<' is gone):"
diff <(printf '%s\n' "$known") <(printf '%s\n' "$found") | grep '^[<>]' || true
exit 1
