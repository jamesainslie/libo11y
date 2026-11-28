#!/usr/bin/env bash
# o11ymcp-image-check.sh: build the libo11y-mcp image for the local
# platform and verify its version, size budget, numeric non-root user,
# /healthz, /readyz and clean SIGTERM exit on a read-only root filesystem.
#
# Usage: o11ymcp-image-check.sh   (needs docker with buildx and curl)
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
version=v0.0.0-check
image="libo11y-mcp:check-$$"
max_bytes=$((40 << 20))
want_user=65532:65532

container=""
cleanup() {
	if [[ -n "$container" ]]; then
		docker rm -f "$container" >/dev/null 2>&1 || true
	fi
	docker image rm -f "$image" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() {
	echo "o11ymcp-image-check: $*" >&2
	exit 1
}

docker buildx build --load \
	-f "$root/go/o11ymcp/Dockerfile" \
	--build-arg "VERSION=$version" \
	-t "$image" \
	"$root/go/o11ymcp"

got="$(docker run --rm "$image" -version)"
[[ "$got" == "$version" ]] || fail "-version printed \"$got\", want $version"

size="$(docker image inspect --format '{{.Size}}' "$image")"
((size < max_bytes)) || fail "the image is $size bytes, over the $max_bytes byte budget"

user="$(docker image inspect --format '{{.Config.User}}' "$image")"
[[ "$user" == "$want_user" ]] || fail "the image runs as \"$user\", want $want_user"

container="$(docker run -d \
	--read-only --cap-drop ALL --security-opt no-new-privileges \
	-p 127.0.0.1::8080 \
	"$image")"
addr="$(docker port "$container" 8080/tcp | head -n 1)"
[[ -n "$addr" ]] || fail "the container published no port"

healthy=false
for _ in $(seq 1 50); do
	if curl -fsS -o /dev/null "http://$addr/healthz"; then
		healthy=true
		break
	fi
	sleep 0.2
done
if [[ "$healthy" != true ]]; then
	docker logs "$container" >&2 || true
	fail "/healthz did not answer 200 within 10s"
fi
curl -fsS -o /dev/null "http://$addr/readyz" || fail "/readyz did not answer 200"

docker stop -t 30 "$container" >/dev/null
code="$(docker inspect --format '{{.State.ExitCode}}' "$container")"
if [[ "$code" != 0 ]]; then
	docker logs "$container" >&2 || true
	fail "libo11y-mcp exited $code on SIGTERM, want 0"
fi

echo "o11ymcp-image-check: OK, $size bytes, user $user, healthy on a read-only root filesystem"
