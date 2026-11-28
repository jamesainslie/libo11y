#!/usr/bin/env bash
# o11ymcp-release-check.sh: validate an o11ymcp release (tag
# go/o11ymcp/VERSION on HEAD) against a throwaway local remote. o11ymcp
# versions on its own line, so its go.mod may require any released parent
# go/ and go/o11yrum/ versions. The check requires both versions to be real
# tags and the module to have no replace directive (`go install` refuses
# one), then builds, vets and tests the module against those releases and
# installs libo11y-mcp at the tag to verify `-version`.
#
# Needs git, go and jq.
#
# Usage: o11ymcp-release-check.sh [VERSION]   (default v0.1.0; `make
# o11ymcp-release-check` and `make release-check` pass
# O11YMCP_RELEASE_VERSION).
set -euo pipefail

version="${1:-v0.1.0}"
module="github.com/jamesainslie/libo11y"

work="$(mktemp -d)"
cleanup() {
	rm -rf "$work"
}
trap cleanup EXIT

remote="$work/remote.git"
export GIT_CONFIG_GLOBAL="$work/gitconfig"
git config --file "$GIT_CONFIG_GLOBAL" "url.file://$remote.insteadOf" "https://$module"
git config --file "$GIT_CONFIG_GLOBAL" protocol.file.allow always
git config --file "$GIT_CONFIG_GLOBAL" gc.auto 0
git config --file "$GIT_CONFIG_GLOBAL" maintenance.auto false
export GIT_ALLOW_PROTOCOL="file:https:ssh"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -n "$(git -C "$repo_root" status --porcelain)" ]]; then
	echo "o11ymcp-release-check: commit or stash changes first; the check releases HEAD" >&2
	exit 1
fi
head="$(git -C "$repo_root" rev-parse HEAD)"

git clone --quiet --bare --no-local "$repo_root" "$remote"
git -C "$remote" tag -f "go/o11ymcp/$version" "$head" >/dev/null

real_cache="$(go env GOMODCACHE)"
export GOENV=off
export GOMODCACHE="$work/modcache"
export GOPROXY="file://$real_cache/cache/download,https://proxy.golang.org"
export GOPRIVATE="$module"
export GONOPROXY="$module"
export GONOSUMDB="$module"
export GOFLAGS="-mod=mod -modcacherw"
export GOWORK=off
export GOTOOLCHAIN=local

clone="$work/clone"
git -c advice.detachedHead=false clone --quiet --branch "go/o11ymcp/$version" "$remote" "$clone"
(
	cd "$clone/go/o11ymcp"
	if go mod edit -json | jq -e '(.Replace // []) | length > 0' >/dev/null; then
		echo "o11ymcp-release-check: go/o11ymcp/go.mod has a replace directive; go install of the command at a tag refuses one" >&2
		exit 1
	fi
	req_go="$(go mod edit -json | jq -r '.Require[] | select(.Path == "github.com/jamesainslie/libo11y/go") | .Version')"
	if [[ -z "$req_go" ]] || ! git -C "$repo_root" rev-parse --verify --quiet "refs/tags/go/$req_go^{commit}" >/dev/null; then
		echo "o11ymcp-release-check: go/o11ymcp/go.mod requires go at ${req_go:-nothing}, which has no go/ release tag" >&2
		exit 1
	fi
	req_rum="$(go mod edit -json | jq -r '.Require[] | select(.Path == "github.com/jamesainslie/libo11y/go/o11yrum") | .Version')"
	if [[ -z "$req_rum" ]] || ! git -C "$repo_root" rev-parse --verify --quiet "refs/tags/go/o11yrum/$req_rum^{commit}" >/dev/null; then
		echo "o11ymcp-release-check: go/o11ymcp/go.mod requires go/o11yrum at ${req_rum:-nothing}, which has no go/o11yrum/ release tag" >&2
		exit 1
	fi
	echo "$req_go $req_rum" >"$work/required"
	go mod tidy -diff
	go build ./...
	go vet ./...
	go test -count=1 -p 4 ./...
)
read -r req_go req_rum <"$work/required"

GOBIN="$work/bin" go install "$module/go/o11ymcp/cmd/libo11y-mcp@$version"
got="$("$work/bin/libo11y-mcp" -version)"
if [[ "$got" != "$version" ]]; then
	echo "o11ymcp-release-check: the installed libo11y-mcp reports \"$got\", not $version" >&2
	exit 1
fi

echo "o11ymcp-release-check: OK, go/o11ymcp/$version builds against go/$req_go and go/o11yrum/$req_rum"
