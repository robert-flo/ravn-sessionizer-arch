#!/usr/bin/env bash

# Fast, network-free contract tests for the upstream package automation.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
PACKAGE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
readonly PACKAGE_DIR
# shellcheck disable=SC2016 # Literal PKGBUILD line, expanded by makepkg.
readonly SOURCE_LINE='source=("${pkgname}-${pkgver}.tar.gz::${url}/archive/refs/tags/v${pkgver}.tar.gz")'

test_dir=""

die() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

assert_file_line() {
  local expected="$1"
  local path="$2"
  grep -Fxq "$expected" "$path" || die "missing '$expected' in $path"
}

setup() {
  test_dir="$(mktemp -d "${TMPDIR:-/tmp}/ravn-sessionizer-automation-test.XXXXXX")"
  trap 'rm -rf "$test_dir"' EXIT
  mkdir -p "$test_dir/bin"
  cp "$PACKAGE_DIR/PKGBUILD" "$test_dir/PKGBUILD"

  cat > "$test_dir/bin/gh" <<'MOCK_GH'
#!/usr/bin/env bash
# El contrato de la plantilla resuelve el tag estable con
# `gh api repos/<fuente>/tags --jq '.[].name'`: nada de releases/latest.
# Sin tags (o con el repo ausente) la lista sale vacía o el llamado falla y
# el script sale limpio con el aviso (issue #11).
if [[ -n ${MOCK_GH_REPO_MISSING:-} ]]; then
  printf 'gh: Not Found (HTTP 404)\n' >&2
  exit 1
fi
if [[ -n ${MOCK_GH_NO_RELEASES:-} ]]; then
  exit 0
fi
printf '%s\n' 'v9.8.7'
MOCK_GH

  cat > "$test_dir/bin/curl" <<'MOCK_CURL'
#!/usr/bin/env bash
set -Eeuo pipefail
output=""
while (($#)); do
  if [[ $1 == --output ]]; then
    output="$2"
    shift 2
  else
    shift
  fi
done
[[ -n $output ]]
printf '%s\n' 'deterministic upstream archive fixture' > "$output"
MOCK_CURL

  cat > "$test_dir/bin/jq" <<'MOCK_JQ'
#!/usr/bin/env bash
# Stub: check_upstream.sh lo exige con require_command y no lo llama (el
# --jq de gh api corre dentro de gh). El ci.yml generado no instala jq.
exit 0
MOCK_JQ
  chmod +x "$test_dir/bin/gh" "$test_dir/bin/curl" "$test_dir/bin/jq"
}

test_check_detects_release() {
  local output_file="$test_dir/check-output"
  local expected_checksum

  expected_checksum="$(printf '%s\n' 'deterministic upstream archive fixture' | sha256sum | awk '{print $1}')"
  PATH="$test_dir/bin:$PATH" \
    PKGBUILD_PATH="$test_dir/PKGBUILD" \
    GITHUB_OUTPUT="$output_file" \
    "$PACKAGE_DIR/scripts/check_upstream.sh" > /dev/null

  assert_file_line 'changed=true' "$output_file"
  assert_file_line 'upstream_tag=v9.8.7' "$output_file"
  assert_file_line 'upstream_version=9.8.7' "$output_file"
  assert_file_line "archive_sha256=$expected_checksum" "$output_file"
}

test_check_exits_clean_without_releases() {
  local output_file="$test_dir/no-releases-output"
  local log="$test_dir/no-releases.log"
  local status=0

  MOCK_GH_NO_RELEASES=1 \
    PATH="$test_dir/bin:$PATH" \
    PKGBUILD_PATH="$test_dir/PKGBUILD" \
    GITHUB_OUTPUT="$output_file" \
    "$PACKAGE_DIR/scripts/check_upstream.sh" >"$log" 2>&1 || status=$?

  [[ $status -eq 0 ]] \
    || die "an upstream without releases must exit 0 (got $status): $(cat "$log")"
  grep -q 'nada que actualizar' "$log" \
    || die "missing the no-releases report: $(cat "$log")"
  grep -qxF 'changed=false' "$output_file" \
    || die "a run without tags must record changed=false: $(cat "$output_file")"
  grep -qxF 'sin_tags=true' "$output_file" \
    || die "a run without tags must record sin_tags=true: $(cat "$output_file")"
}

test_check_survives_missing_upstream_repo() {
  local log="$test_dir/repo-missing.log"
  local status=0

  MOCK_GH_REPO_MISSING=1 \
    PATH="$test_dir/bin:$PATH" \
    PKGBUILD_PATH="$test_dir/PKGBUILD" \
    "$PACKAGE_DIR/scripts/check_upstream.sh" >"$log" 2>&1 || status=$?

  [[ $status -eq 0 ]] \
    || die "a missing upstream repo must not fail the run (issue #11): $(cat "$log")"
  grep -q 'nada que actualizar' "$log" \
    || die "missing the unreadable-source report: $(cat "$log")"
}

test_update_changes_version_and_resets_release() {
  local checksum
  checksum="$(printf '%s\n' 'deterministic upstream archive fixture' | sha256sum | awk '{print $1}')"

  PKGBUILD_PATH="$test_dir/PKGBUILD" \
    UPSTREAM_VERSION=9.8.7 \
    ARCHIVE_SHA256="$checksum" \
    "$PACKAGE_DIR/scripts/update_package.sh" > /dev/null

  assert_file_line 'pkgver=9.8.7' "$test_dir/PKGBUILD"
  assert_file_line 'pkgrel=1' "$test_dir/PKGBUILD"
  assert_file_line "  '$checksum'" "$test_dir/PKGBUILD"
  # The source stays the parametrized tag archive, so the bumped pkgver is
  # exactly what makepkg downloads (no vendored tarball to refresh).
  assert_file_line "$SOURCE_LINE" "$test_dir/PKGBUILD"
}

test_pkgbuild_uses_tag_archive() {
  assert_file_line "$SOURCE_LINE" "$PACKAGE_DIR/PKGBUILD"
  assert_file_line "url='https://github.com/robert-flo/ravn-sessionizer'" "$PACKAGE_DIR/PKGBUILD"
}

test_check_sees_matching_package() {
  local output_file="$test_dir/matching-output"

  PATH="$test_dir/bin:$PATH" \
    PKGBUILD_PATH="$test_dir/PKGBUILD" \
    GITHUB_OUTPUT="$output_file" \
    "$PACKAGE_DIR/scripts/check_upstream.sh" > /dev/null

  assert_file_line 'changed=false' "$output_file"
}

test_same_version_checksum_change_increments_release() {
  local checksum
  checksum="$(printf 'b%.0s' {1..64})"

  PKGBUILD_PATH="$test_dir/PKGBUILD" \
    UPSTREAM_VERSION=9.8.7 \
    ARCHIVE_SHA256="$checksum" \
    "$PACKAGE_DIR/scripts/update_package.sh" > /dev/null

  assert_file_line 'pkgver=9.8.7' "$test_dir/PKGBUILD"
  assert_file_line 'pkgrel=2' "$test_dir/PKGBUILD"
  assert_file_line "  '$checksum'" "$test_dir/PKGBUILD"
}

main() {
  setup
  test_pkgbuild_uses_tag_archive
  test_check_detects_release
  test_check_exits_clean_without_releases
  test_check_survives_missing_upstream_repo
  test_update_changes_version_and_resets_release
  test_check_sees_matching_package
  test_same_version_checksum_change_increments_release
  printf 'PASS: upstream automation contracts\n'
}

main "$@"
