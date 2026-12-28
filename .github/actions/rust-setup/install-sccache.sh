#!/bin/bash
set -euo pipefail
: "${VER:?}"
have=$(sccache --version 2>/dev/null | awk '{print $2}' || true)
if [ "$have" = "$VER" ]; then
  echo "sccache $VER present"
  exit 0
fi
case "$(uname -m)" in aarch64|arm64) arch=aarch64 ;; *) arch=x86_64 ;; esac
name="sccache-v${VER}-${arch}-unknown-linux-musl"
url="https://github.com/mozilla/sccache/releases/download/v${VER}/${name}.tar.gz"
dir="${RUNNER_TEMP:-/tmp}/sccache-v${VER}"
mkdir -p "$dir"
ok=false
for n in 1 2 3; do
  if curl -fsSL --retry 3 "$url" -o "$dir/s.tgz" && curl -fsSL --retry 3 "$url.sha256" -o "$dir/s.sha256"; then
    if [ "$(sha256sum "$dir/s.tgz" | cut -d' ' -f1)" = "$(tr -d ' \n' < "$dir/s.sha256" | cut -c1-64)" ]; then
      ok=true
      break
    fi
    echo "sccache $VER checksum mismatch (attempt $n)"
  fi
  sleep $((n * 5))
done
if [ "$ok" != true ]; then
  if [ -n "$have" ]; then
    echo "::warning title=sccache pin::could not fetch sccache $VER; keeping $have"
  else
    echo "::warning::sccache download failed; building without compiler cache"
  fi
  exit 0
fi
tar -xzf "$dir/s.tgz" -C "$dir"
echo "$dir/$name" >> "$GITHUB_PATH"
"$dir/$name/sccache" --version
