#!/usr/bin/env bash
# Whether Hex.pm already has a version of the package. Prints `on_hex=true` or
# `on_hex=false` for $GITHUB_OUTPUT on stdout; anything but a 200 or a 404 from Hex
# fails, so an outage never reads as "missing".
#
# Usage: hex-version-status.sh VERSION   (with or without the leading v)
#        HEX_PACKAGE=normandy (default)
set -euo pipefail

version="${1:?usage: hex-version-status.sh VERSION}"
version="${version#v}"
package="${HEX_PACKAGE:-normandy}"
url="https://hex.pm/api/packages/${package}/releases/${version}"

status="$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 30 "$url")" || {
  echo "Could not reach Hex.pm for ${package} ${version} (curl exit $?)." >&2
  exit 1
}

case "$status" in
  200)
    echo "on_hex=true"
    echo "Hex.pm has ${package} ${version}." >&2
    ;;
  404)
    echo "on_hex=false"
    echo "Hex.pm does not have ${package} ${version}." >&2
    ;;
  *)
    echo "Hex.pm answered ${status} for ${url}; expected 200 or 404." >&2
    exit 1
    ;;
esac
