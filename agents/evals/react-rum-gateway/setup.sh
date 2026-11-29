#!/usr/bin/env bash
set -euo pipefail

mkdir -p src
cat > package.json <<'EOF'
{
  "name": "shop-web",
  "private": true,
  "type": "module",
  "dependencies": {
    "react": "19.0.0",
    "react-dom": "19.0.0"
  }
}
EOF

cat > src/main.tsx <<'EOF'
import { createRoot } from "react-dom/client";
import { App } from "./App";

createRoot(document.getElementById("root")!).render(<App />);
EOF

cat > src/App.tsx <<'EOF'
export function App() {
  return <main><h1>Shop</h1></main>;
}
EOF

cat > o11yrum-gateway.yaml <<'EOF'
listen: ":8080"
environment: production
apps:
  - service_name: shop-web
    origins:
      - https://shop.example.test
EOF
