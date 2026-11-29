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
plain="${version#v}"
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

# Verify plugin, marketplace, .mcp.json, and @libo11y/mcp package versions track the release.
check_ver() {
	local file="$1" got_v="$2" want_v="$3"
	if [[ "$got_v" != "$want_v" ]]; then
		echo "o11ymcp-release-check: $file has $got_v, want $want_v" >&2
		exit 1
	fi
}
check_ver "agents/.claude-plugin/plugin.json" "$(jq -r .version "$clone/agents/.claude-plugin/plugin.json")" "$plain"
check_ver ".claude-plugin/marketplace.json" "$(jq -r '.plugins[] | select(.name == "libo11y") | .version' "$clone/.claude-plugin/marketplace.json")" "$plain"
check_ver "agents/.mcp.json" "$(jq -r '.mcpServers.libo11y.args[-1]' "$clone/agents/.mcp.json")" "@libo11y/mcp@$plain"
check_ver "ts/packages/mcp/package.json" "$(jq -r .version "$clone/ts/packages/mcp/package.json")" "$plain"
while IFS= read -r opt_ver; do
	check_ver "ts/packages/mcp/package.json optionalDependencies" "$opt_ver" "$plain"
done < <(jq -r '.optionalDependencies[]' "$clone/ts/packages/mcp/package.json")

# Verify @libo11y/mcp wrapper tests and host-platform tarball install when Node and npm are available.
if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
	node --test "$clone/ts/packages/mcp/wrapper.test.mjs"
	host_os="$(go env GOOS)"
	host_arch="$(go env GOARCH)"
	bin_name="libo11y-mcp"
	if [[ "$host_os" == "windows" ]]; then
		bin_name="libo11y-mcp.exe"
	fi
	mkdir -p "$work/mcp-bins/$host_os-$host_arch" "$work/mcp-packs" "$work/mcp-consumer"
	cp "$work/bin/$bin_name" "$work/mcp-bins/$host_os-$host_arch/$bin_name"
	mapfile -t mcp_tarballs < <(
		node "$clone/ts/packages/mcp/pack.mjs" \
			--only-host \
			--version "$plain" \
			--bin-dir "$work/mcp-bins" \
			--out-dir "$work/mcp-packs"
	)
	printf '{ "name": "libo11y-mcp-consumer", "private": true, "type": "module" }\n' >"$work/mcp-consumer/package.json"
	(
		cd "$work/mcp-consumer"
		npm install --no-audit --no-fund --ignore-scripts --loglevel=error "${mcp_tarballs[@]}"
		got_npm="$(npx --no-install libo11y-mcp -version)"
		if [[ "$got_npm" != "$version" ]]; then
			echo "o11ymcp-release-check: @libo11y/mcp reports \"$got_npm\", not $version" >&2
			exit 1
		fi
	)
fi

echo "o11ymcp-release-check: OK, go/o11ymcp/$version builds against go/$req_go and go/o11yrum/$req_rum"
