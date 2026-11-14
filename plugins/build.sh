#!/bin/sh
# Build Safire's built-in plugins: plugins/<id>/src/main.ts → plugins/<id>/main.js,
# a CommonJS file as Safire loads it (src/plugins/mod.rs embeds it), type-checked
# against the plugin API in docs/plugins/safire.d.ts.
set -e
cd "$(dirname "$0")"
for main in */src/main.ts; do
  id=${main%%/*}
  out=$(mktemp -d)
  npx -y -p typescript@5 tsc --target es2022 --module commonjs --lib es2022 --strict --noUnusedLocals \
    --rootDir "$id/src" --outDir "$out" ../docs/plugins/safire.d.ts "$main"
  { echo "// Built from src/main.ts by plugins/build.sh: edit that instead."; cat "$out/main.js"; } > "$id/main.js"
  rm -rf "$out"
  echo "built $id/main.js"
done
