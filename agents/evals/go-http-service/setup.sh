#!/usr/bin/env bash
set -euo pipefail

cat > go.mod <<'EOF'
module example.com/orders

go 1.26.0
EOF

cat > main.go <<'EOF'
package main

import (
	"log"
	"net/http"
)

func newMux() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
	})
	mux.HandleFunc("GET /orders", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"orders":[]}` + "\n"))
	})
	return mux
}

func main() {
	log.Fatal(http.ListenAndServe(":8080", newMux()))
}
EOF
