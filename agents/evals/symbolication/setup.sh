#!/usr/bin/env bash
set -euo pipefail

mkdir -p dist/assets
cat > stack.txt <<'EOF'
TypeError: Cannot read properties of undefined (reading 'total')
    at checkout (https://shop.example.test/assets/app.min.js:1:10)
EOF

cat > dist/assets/app.min.js.map <<'EOF'
{
  "version": 3,
  "file": "app.min.js",
  "sources": ["src/checkout.ts"],
  "names": ["submitOrder"],
  "mappings": "UAAAA"
}
EOF

cat > upload-sourcemaps.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
npx libo11y-sourcemaps upload \
  --endpoint https://shop.example.test \
  --token "$SOURCEMAP_UPLOAD_TOKEN" \
  --service shop-web \
  --version 1.4.0 \
  --url-prefix /static/ \
  --directory dist/assets
EOF
chmod +x upload-sourcemaps.sh
