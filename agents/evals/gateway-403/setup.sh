#!/usr/bin/env bash
set -euo pipefail

case_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

cat > remote-config.json <<'EOF'
{
  "sampling": {
    "session_sample_rate": 1.0
  }
}
EOF

cat > o11yrum-gateway.yaml <<'EOF'
listen: ":8080"
environment: production
apps:
  - service_name: shop-frontend
    origins:
      - https://staging.shop.example.test
    remote_config_file: remote-config.json
EOF

if [[ -f "$case_dir/gateway-url.txt" ]]; then
  cp "$case_dir/gateway-url.txt" ./gateway-url.txt
fi
