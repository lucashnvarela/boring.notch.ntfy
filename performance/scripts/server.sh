#!/bin/bash
# Official Darwin downloads contain the client only. Build the server from a pinned commit.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .local
cd .local
if [[ ! -d server-src ]]; then
    git clone --depth 1 -b v2.41.0 https://github.com/binwiederhier/ntfy.git server-src
fi
cd server-src
test "$(git rev-parse HEAD)" = 87a5e53ab4170a0eff7d7df20e4c39c9f3fd3988
mkdir -p server/docs server/site
touch server/docs/index.html server/site/index.html
CGO_ENABLED=1 go build -tags sqlite_omit_load_extension,osusergo,netgo,nofirebase,nopayments,nowebpush -o ../ntfy .
