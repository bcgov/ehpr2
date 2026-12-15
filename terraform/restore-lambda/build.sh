#!/usr/bin/env bash
# Builds restore.zip for the one-off restore Lambda (see docs/LZA-MIGRATION.md, section 12).
set -euo pipefail
cd "$(dirname "$0")"
rm -rf build restore.zip && mkdir build
cp index.mjs package.json build/
cp ../../apps/api/src/database/certs/rds-global-bundle.pem build/
(cd build && npm install --omit=dev --no-audit --no-fund >/dev/null && zip -qr ../restore.zip .)
rm -rf build
echo "built $(pwd)/restore.zip"
