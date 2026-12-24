#!/usr/bin/env bash
set -euo pipefail
set +x
if [ -z "${RELEASE_SIGNING_KEY:-}" ]; then
  echo "::warning title=unsigned release::no signing key; binaries are published without .minisig and orca will not roll this release out automatically"
  exit 0
fi
tool=$(mktemp -d -p "$RUNNER_TEMP")
tarball="$tool/minisign.tar.gz"
curl -fsSL --retry 5 --retry-connrefused -o "$tarball" \
  "https://github.com/jedisct1/minisign/releases/download/${MINISIGN_VERSION}/minisign-${MINISIGN_VERSION}-linux.tar.gz"
echo "${MINISIGN_SHA256}  $tarball" | sha256sum -c -
tar -xzf "$tarball" -C "$tool"
minisign="$tool/minisign-linux/$(uname -m)/minisign"
key=$(mktemp -p "$RUNNER_TEMP")
trap 'rm -f "$key"' EXIT
chmod 600 "$key"
printf '%s\n' "$RELEASE_SIGNING_KEY" > "$key"
targets_json="${TARGETS:?}"
IFS=, read -ra triples <<< "${targets_json//[][\"[:space:]]/}"
signed=0
for f in release-assets/*; do
  name=$(basename "$f")
  artifact=""
  for t in ${triples[@]+"${triples[@]}"}; do
    case "$name" in
      *-"${VERSION}-${t}") artifact=${name%-"${VERSION}-${t}"} ;;
      *-"${t}") artifact=${name%-"${t}"} ;;
    esac
  done
  [ -n "$artifact" ] || continue
  sha=$(sha256sum "$f" | cut -d' ' -f1)
  "$minisign" -S -s "$key" -m "$f" -x "$f.minisig" \
    -t "artifact=${artifact} version=${VERSION} sha256=${sha}" </dev/null
  "$minisign" -V -q -P "$RELEASE_SIGNING_PUBKEY" -m "$f" -x "$f.minisig" \
    || { echo "::error::$name signature does not verify against the published key"; exit 1; }
  echo "signed $name as ${artifact} ${VERSION}"
  signed=$((signed + 1))
done
[ "$signed" -gt 0 ] || { echo "::error::no release binary matched the requested targets"; exit 1; }
