#!/usr/bin/env bash
# python-release-check.sh: validate the libo11y Python distribution as an
# external consumer installs and runs it.
#
# Usage: python-release-check.sh [VERSION] [--from-pypi] [--out-dir DIR]
#        python-release-check.sh --pep440 VERSION
#
# Defaults:
#   VERSION  v0.1.0 (leading v is optional; `make python-release-check` passes
#            $(PYTHON_RELEASE_VERSION)).
#
# With --pep440 VERSION:
#   Prints the PEP 440 normalized version (for example 0.2.0-rc.1 -> 0.2.0rc1)
#   used in wheel/sdist filenames, importlib.metadata, and PyPI URLs.
#
# Without --from-pypi:
#   Verifies python/pyproject.toml carries VERSION (after PEP 440 normalization)
#   and python/CHANGELOG.md has release notes for VERSION, builds sdist and
#   wheel with `uv build` (into --out-dir when given, else a throwaway
#   directory), verifies neither ships conformance/ or tests/ and that LICENSE
#   and py.typed are present, installs the wheel into a throwaway venv, and runs
#   a consumer smoke test against an in-process OTLPHTTPReceiver and
#   `python -m libo11y registry check`.
#
# With --from-pypi (used by the release workflow's pypi-smoke job):
#   Installs `libo11y==PEP440_VERSION` directly from PyPI into a throwaway venv
#   and runs the same consumer smoke test.
set -euo pipefail

pep440_normalize() {
	python3 - "$1" <<'PY'
import re
import sys

raw = sys.argv[1].strip()
if not raw:
    raise SystemExit("python-release-check: version must not be empty")

has_semver_prerelease = "-" in raw

try:
    from packaging.version import InvalidVersion, Version
except ImportError:
    Version = None  # type: ignore[assignment]
    InvalidVersion = ValueError  # type: ignore[assignment]

if Version is not None:
    try:
        parsed = Version(raw)
    except InvalidVersion as exc:
        raise SystemExit(f"python-release-check: invalid PEP 440 version {raw!r}: {exc}")
    if has_semver_prerelease and (not parsed.is_prerelease or parsed.is_postrelease):
        raise SystemExit(
            f"python-release-check: SemVer prerelease {raw!r} normalizes to {str(parsed)!r}, "
            "which does not preserve prerelease ordering "
            "(use -alpha.N, -beta.N, -rc.N, or -dev.N)"
        )
    print(str(parsed))
    raise SystemExit(0)

match = re.fullmatch(
    r"v?"
    r"(?:(?P<epoch>[0-9]+)!)?"
    r"(?P<release>[0-9]+(?:\.[0-9]+)*)"
    r"(?:[-_.]?(?P<pre_l>alpha|a|beta|b|preview|pre|c|rc)[-_.]?(?P<pre_n>[0-9]+)?)?"
    r"(?:(?:-(?P<post_n1>[0-9]+))|(?:[-_.]?(?P<post_l>post|rev|r)[-_.]?(?P<post_n2>[0-9]+)?))?"
    r"(?:[-_.]?(?P<dev_l>dev)[-_.]?(?P<dev_n>[0-9]+)?)?",
    raw,
    re.IGNORECASE,
)
if match is None:
    raise SystemExit(f"python-release-check: invalid PEP 440 version {raw!r}")

parts: list[str] = []
epoch = int(match.group("epoch") or 0)
if epoch:
    parts.append(f"{epoch}!")
parts.append(".".join(str(int(seg)) for seg in match.group("release").split(".")))
pre_l = match.group("pre_l")
is_pre = False
is_post = False
if pre_l:
    is_pre = True
    norm_pre = {
        "alpha": "a",
        "a": "a",
        "beta": "b",
        "b": "b",
        "c": "rc",
        "pre": "rc",
        "preview": "rc",
        "rc": "rc",
    }[pre_l.lower()]
    parts.append(f"{norm_pre}{int(match.group('pre_n') or 0)}")
if match.group("post_n1") is not None or match.group("post_l"):
    is_post = True
    post_n = match.group("post_n1") if match.group("post_n1") is not None else match.group("post_n2")
    parts.append(f".post{int(post_n or 0)}")
if match.group("dev_l"):
    is_pre = True
    parts.append(f".dev{int(match.group('dev_n') or 0)}")
normalized = "".join(parts)
if has_semver_prerelease and (not is_pre or is_post):
    raise SystemExit(
        f"python-release-check: SemVer prerelease {raw!r} normalizes to {normalized!r}, "
        "which does not preserve prerelease ordering "
        "(use -alpha.N, -beta.N, -rc.N, or -dev.N)"
    )
print(normalized)
PY
}

version="v0.1.0"
version_set=false
from_pypi=false
out_dir=""

while (($# > 0)); do
	case "$1" in
	--pep440)
		[[ $# -eq 2 ]] || {
			echo "usage: python-release-check.sh --pep440 VERSION" >&2
			exit 2
		}
		pep440_normalize "$2"
		exit 0
		;;
	--from-pypi)
		from_pypi=true
		shift
		;;
	--out-dir)
		[[ $# -ge 2 ]] || {
			echo "python-release-check: --out-dir requires a directory" >&2
			exit 2
		}
		out_dir="$2"
		shift 2
		;;
	-h | --help)
		echo "usage: python-release-check.sh [VERSION] [--from-pypi] [--out-dir DIR]" >&2
		echo "       python-release-check.sh --pep440 VERSION" >&2
		exit 0
		;;
	-*)
		echo "python-release-check: unknown option: $1" >&2
		exit 2
		;;
	*)
		if [[ "$version_set" == true ]]; then
			echo "usage: python-release-check.sh [VERSION] [--from-pypi] [--out-dir DIR]" >&2
			exit 2
		fi
		version="$1"
		version_set=true
		shift
		;;
	esac
done

plain="${version#v}"
if [[ -z "$plain" ]]; then
	echo "python-release-check: version must not be empty" >&2
	exit 1
fi
pep440="$(pep440_normalize "$plain")"

fail() {
	echo "python-release-check: $*" >&2
	exit 1
}

tmp="$(mktemp -d)"
cleanup() {
	rm -rf "$tmp"
}
trap cleanup EXIT

venv="$tmp/venv"
uv venv --quiet --python ">=3.12" "$venv"
venv_py="$venv/bin/python"

if [[ "$from_pypi" == true ]]; then
	uv pip install --quiet --python "$venv_py" "libo11y==$pep440"
	echo "python-release-check: installed libo11y==$pep440 from PyPI"
else
	repo_root="$(git rev-parse --show-toplevel)"
	got="$(sed -nE 's/^version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$repo_root/python/pyproject.toml" | head -n 1)"
	[[ -n "$got" ]] || fail "python/pyproject.toml is missing a version"
	got_pep440="$(pep440_normalize "$got")"
	[[ "$got_pep440" == "$pep440" ]] || fail "python/pyproject.toml is at version ${got} (PEP 440: ${got_pep440}), want $plain (PEP 440: $pep440)"

	"$repo_root/scripts/release-notes.sh" "$plain" "$repo_root/python/CHANGELOG.md" >/dev/null
	echo "python-release-check: python/pyproject.toml ($got) and python/CHANGELOG.md match $plain (PEP 440: $pep440)"

	if [[ -n "$out_dir" ]]; then
		mkdir -p "$out_dir"
		dist="$out_dir"
	else
		dist="$tmp/dist"
	fi
	uv build --quiet --out-dir "$dist" "$repo_root/python"

	wheel="$(find "$dist" -maxdepth 1 -name "libo11y-${pep440}-*.whl" | head -n 1)"
	sdist="$(find "$dist" -maxdepth 1 -name "libo11y-${pep440}.tar.gz" | head -n 1)"
	[[ -n "$wheel" ]] || fail "expected wheel libo11y-${pep440}-*.whl in $dist"
	[[ -n "$sdist" ]] || fail "expected sdist libo11y-${pep440}.tar.gz in $dist"

	"$venv_py" - "$wheel" "$sdist" <<'PY'
import sys, tarfile, zipfile

wheel_path, sdist_path = sys.argv[1], sys.argv[2]

with zipfile.ZipFile(wheel_path) as zf:
    names = zf.namelist()
    if "libo11y/py.typed" not in names:
        raise SystemExit("wheel missing libo11y/py.typed")
    if not any(n.endswith(".dist-info/licenses/LICENSE") for n in names):
        raise SystemExit("wheel missing .dist-info/licenses/LICENSE")
    if "_libo11y_pytest.py" not in names:
        raise SystemExit("wheel missing _libo11y_pytest.py")
    if "libo11y/__main__.py" not in names:
        raise SystemExit("wheel missing libo11y/__main__.py")
    for name in names:
        if name.startswith(("tests/", "conformance/")) or "/conformance/" in name:
            raise SystemExit(f"wheel unexpectedly contains {name}")

with tarfile.open(sdist_path, "r:gz") as tf:
    names = tf.getnames()
    if not any(n.endswith("/src/libo11y/py.typed") for n in names):
        raise SystemExit("sdist missing src/libo11y/py.typed")
    if not any(n.endswith("/LICENSE") for n in names):
        raise SystemExit("sdist missing LICENSE")
    for name in names:
        parts = name.split("/")
        if "conformance" in parts or "tests" in parts:
            raise SystemExit(f"sdist unexpectedly contains {name}")
PY
	echo "python-release-check: wheel and sdist include LICENSE and py.typed and exclude conformance/ and tests/"

	uv pip install --quiet --python "$venv_py" "$wheel"
fi

# Run consumer smoke test against an in-process OTLP/HTTP receiver outside the repository.
(
	cd "$tmp"
	"$venv_py" - "$pep440" <<'PY'
import importlib.metadata
import logging
import sys

import libo11y
from libo11y.testing.receivers import OTLPHTTPReceiver

want_version = sys.argv[1]
got_version = importlib.metadata.version("libo11y")
if got_version != want_version:
    raise SystemExit(f"version mismatch: got {got_version!r}, want {want_version!r}")

with OTLPHTTPReceiver() as rx:
    env = {
        "OTEL_EXPORTER_OTLP_ENDPOINT": rx.endpoint,
        "OTEL_EXPORTER_OTLP_PROTOCOL": "http/protobuf",
        "OTEL_TRACES_EXPORTER": "otlp",
        "OTEL_METRICS_EXPORTER": "otlp",
        "OTEL_LOGS_EXPORTER": "otlp",
    }
    tel = libo11y.init(
        env=env,
        service_name="python-release-smoke",
        version=want_version,
        environment="test",
        console_enabled=False,
        runtime_metrics=False,
    )
    tracer = tel.tracer_provider.get_tracer("smoke")
    meter = tel.meter_provider.get_meter("smoke")
    counter = meter.create_counter("smoke.requests", unit="{request}")
    lg = logging.getLogger("smoke.consumer")
    lg.setLevel(logging.INFO)
    lg.propagate = False
    lg.addHandler(tel.logging_handler())
    try:
        with tracer.start_as_current_span("smoke-op") as sp:
            sc = sp.get_span_context()
            counter.add(1, {"http.request.method": "GET"})
            lg.info("smoke-log", extra={"smoke.ok": True})
    finally:
        lg.removeHandler(tel.logging_handler())

    report = tel.shutdown(timeout=5.0)
    if not report.ok:
        raise SystemExit(f"shutdown failed: {report}")

    rec = rx.received()
    if "smoke-op" not in rec.span_names():
        raise SystemExit(f"missing smoke-op span: {rec.span_names()}")
    if "smoke.requests" not in rec.metric_names():
        raise SystemExit(f"missing smoke.requests metric: {rec.metric_names()}")
    if "smoke-log" not in rec.log_bodies():
        raise SystemExit(f"missing smoke-log record: {rec.log_bodies()}")

    lr = rec.log_requests[0].resource_logs[0].scope_logs[0].log_records[0]
    if lr.trace_id != sc.trace_id.to_bytes(16, "big") or lr.span_id != sc.span_id.to_bytes(8, "big"):
        raise SystemExit("log record trace/span correlation mismatch")
PY

	cat >"$tmp/registry.yaml" <<'EOF'
schema: libo11y.app-registry/v1
namespace: smoke
attributes:
  smoke.order.id: {type: string, sensitivity: internal, cardinality: unbounded}
EOF
	"$venv_py" -m libo11y registry check "$tmp/registry.yaml" >"$tmp/registry.out" || {
		cat "$tmp/registry.out" >&2
		fail "installed python -m libo11y registry check failed"
	}
	grep -qF "ok (1 attribute in namespace smoke)" "$tmp/registry.out" || fail "python -m libo11y registry check printed: $(cat "$tmp/registry.out")"

	cat >"$tmp/invalid.yaml" <<'EOF'
schema: libo11y.app-registry/v1
namespace: http
attributes:
  http.thing: {type: string, sensitivity: public, cardinality: bounded}
EOF
	rc=0
	"$venv_py" -m libo11y registry check "$tmp/invalid.yaml" >"$tmp/invalid.out" || rc=$?
	[[ "$rc" -eq 1 ]] || fail "expected exit 1 on reserved namespace, got $rc"
	grep -qF "libo11y_app_namespace_reserved" "$tmp/invalid.out" || fail "missing rule id in: $(cat "$tmp/invalid.out")"
)
echo "python-release-check: OK, libo11y v$plain installs, exports span, metric, and correlated log, and runs its CLI"
