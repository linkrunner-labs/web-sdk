#!/usr/bin/env bash
# Tests for scripts/azure-cdn-publish.sh against Azurite (LIN-5772).
# Needs AZURE_STORAGE_CONNECTION_STRING pointing at Azurite and the az CLI.
# Run locally with test/azure-cdn/run-local.sh, which starts and removes Azurite.
set -uo pipefail

: "${AZURE_STORAGE_CONNECTION_STRING:?point AZURE_STORAGE_CONNECTION_STRING at Azurite (see run-local.sh)}"
case "$AZURE_STORAGE_CONNECTION_STRING" in
  *devstoreaccount1*) ;;
  *) echo "refusing to run: the connection string is not Azurite's devstoreaccount1" >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/azure-cdn-publish.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export AZURE_STORAGE_CONNECTION_STRING
unset AZ_CDN_TEST_HOOK AZ_ACCOUNT

PASS=0
FAIL=0
FAILED=()

az_blob() {
  az storage blob "$@" --connection-string "$AZURE_STORAGE_CONNECTION_STRING" --container-name "$AZ_CONTAINER" --only-show-errors
}

# make_dist <dir> <version> [variant]: built lr.js / lr.min.js stand-ins.
make_dist() {
  mkdir -p "$1"
  printf '(function(){var _version = "%s"; /* lr.js %s */})();\n' "$2" "${3:-a}" > "$1/lr.js"
  printf '!function(){var _version="%s";/* min %s */}();\n' "$2" "${3:-a}" > "$1/lr.min.js"
}

# seed_alias <file> <version> [variant]: writes web/v1/<file> directly, like another run would.
seed_alias() {
  local d="$TMP/seed-$RANDOM$RANDOM"
  make_dist "$d" "$2" "${3:-a}"
  az_blob upload --name "web/v1/$1" --file "$d/$1" --overwrite --no-progress -o none
}

seed_aliases() {
  seed_alias lr.js "$@" && seed_alias lr.min.js "$@"
}

alias_body() {
  az_blob download --name "web/v1/$1" --file "$TMP/body" --overwrite --no-progress -o none && cat "$TMP/body"
}

alias_version() {
  alias_body "$1" | grep -oE '_version ?= ?"[^"]+"' | head -n1 | sed -E 's/.*"([^"]+)"/\1/'
}

etag_of() {
  az_blob show --name "$1" --query properties.etag -o tsv
}

new_container() {
  AZ_CONTAINER="t$(date +%s%N | tail -c 10)$RANDOM"
  export AZ_CONTAINER
  az storage container create --name "$AZ_CONTAINER" --connection-string "$AZURE_STORAGE_CONNECTION_STRING" --only-show-errors -o none
}

publish() {
  "$SCRIPT" "$@" > "$TMP/out" 2>&1
}

check() { # description, command...
  local what="$1"
  shift
  if "$@"; then return 0; fi
  echo "    assertion failed: $what" >&2
  return 1
}

run_test() {
  local name="$1"
  new_container
  unset AZ_CDN_TEST_HOOK AZ_CDN_TEST_READ_HOOK
  rm -f "$TMP/out" "$TMP/hook" "$TMP/hook-fired"
  local rc
  # A plain statement, not part of if/||: set -e must stay active inside the test.
  ( set -e; "$name" )
  rc=$?
  if [[ $rc -eq 0 ]]; then
    PASS=$((PASS + 1))
    echo "ok   $name"
  else
    FAIL=$((FAIL + 1))
    FAILED+=("$name")
    echo "FAIL $name"
    sed 's/^/    | /' "$TMP/out" 2>/dev/null || true
  fi
}

# --- alias ---------------------------------------------------------------------------------

test_fresh_create() {
  make_dist "$TMP/d101" 1.0.1
  publish alias 1.0.1 "$TMP/d101"
  check "lr.js at 1.0.1" test "$(alias_version lr.js)" = 1.0.1
  check "lr.min.js at 1.0.1" test "$(alias_version lr.min.js)" = 1.0.1
  check "alias cache-control" test "$(az_blob show --name web/v1/lr.js --query properties.contentSettings.cacheControl -o tsv)" = "public,max-age=0,must-revalidate"
  check "alias content-type" test "$(az_blob show --name web/v1/lr.min.js --query properties.contentSettings.contentType -o tsv)" = "application/javascript"
}

test_normal_advance() {
  seed_aliases 1.0.0
  make_dist "$TMP/d101" 1.0.1
  publish alias 1.0.1 "$TMP/d101"
  check "lr.js at 1.0.1" test "$(alias_version lr.js)" = 1.0.1
  check "lr.min.js at 1.0.1" test "$(alias_version lr.min.js)" = 1.0.1
  check "bytes are the build's" cmp -s <(alias_body lr.js) "$TMP/d101/lr.js"
}

test_older_retry_skips() {
  seed_aliases 1.0.2
  local before_js before_min
  before_js="$(etag_of web/v1/lr.js)"
  before_min="$(etag_of web/v1/lr.min.js)"
  make_dist "$TMP/d101" 1.0.1
  publish alias 1.0.1 "$TMP/d101"
  check "lr.js untouched" test "$(etag_of web/v1/lr.js)" = "$before_js"
  check "lr.min.js untouched" test "$(etag_of web/v1/lr.min.js)" = "$before_min"
  check "lr.js still 1.0.2" test "$(alias_version lr.js)" = 1.0.2
  check "skip logged" grep -q 'is at newer 1.0.2' "$TMP/out"
}

test_same_version_same_bytes_noop() {
  make_dist "$TMP/d101" 1.0.1
  seed_aliases 1.0.1
  local before
  before="$(etag_of web/v1/lr.js)"
  publish alias 1.0.1 "$TMP/d101"
  check "lr.js not rewritten" test "$(etag_of web/v1/lr.js)" = "$before"
  check "no-op logged" grep -q 'already at 1.0.1' "$TMP/out"
}

test_same_version_different_bytes_fails() {
  seed_aliases 1.0.1 other
  local before
  before="$(etag_of web/v1/lr.js)"
  make_dist "$TMP/d101" 1.0.1
  if publish alias 1.0.1 "$TMP/d101"; then
    echo "    expected a failure" >&2
    return 1
  fi
  check "lr.js unchanged" test "$(etag_of web/v1/lr.js)" = "$before"
  check "error logged" grep -q 'holds different bytes' "$TMP/out"
}

test_unreadable_current_version_fails() {
  printf 'not an sdk build\n' > "$TMP/junk"
  az_blob upload --name web/v1/lr.js --file "$TMP/junk" --overwrite --no-progress -o none
  seed_alias lr.min.js 1.0.0
  make_dist "$TMP/d101" 1.0.1
  if publish alias 1.0.1 "$TMP/d101"; then
    echo "    expected a failure" >&2
    return 1
  fi
  check "lr.js left as it was" cmp -s <(alias_body lr.js) "$TMP/junk"
  check "lr.min.js not advanced" test "$(alias_version lr.min.js)" = 1.0.0
}

# Another run publishes 2.0.0 between our read and our write: our If-Match fails (412), we read
# again, see the newer alias and leave it.
test_concurrent_newer_writer_kept() {
  seed_aliases 1.0.0
  make_dist "$TMP/d200" 2.0.0
  cat > "$TMP/hook" <<EOF
#!/usr/bin/env bash
if [[ "\$2" == web/v1/lr.js && ! -e "$TMP/hook-fired" ]]; then
  touch "$TMP/hook-fired"
  az storage blob upload --name web/v1/lr.js --file "$TMP/d200/lr.js" --overwrite --no-progress -o none \
    --connection-string "\$AZURE_STORAGE_CONNECTION_STRING" --container-name "\$AZ_CONTAINER" --only-show-errors
fi
EOF
  chmod +x "$TMP/hook"
  export AZ_CDN_TEST_HOOK="$TMP/hook"
  make_dist "$TMP/d101" 1.0.1
  publish alias 1.0.1 "$TMP/d101"
  check "hook fired" test -e "$TMP/hook-fired"
  check "412 path taken" grep -q 'changed since it was read' "$TMP/out"
  check "lr.js keeps the newer 2.0.0" test "$(alias_version lr.js)" = 2.0.0
  check "lr.min.js advanced to 1.0.1" test "$(alias_version lr.min.js)" = 1.0.1
}

test_rollback_restores_first_alias() {
  seed_aliases 1.0.0
  az_blob download --name web/v1/lr.js --file "$TMP/lr.js.seed" --overwrite --no-progress -o none
  cat > "$TMP/hook" <<'EOF'
#!/usr/bin/env bash
[[ "$2" != web/v1/lr.min.js ]]
EOF
  chmod +x "$TMP/hook"
  export AZ_CDN_TEST_HOOK="$TMP/hook"
  make_dist "$TMP/d101" 1.0.1
  if publish alias 1.0.1 "$TMP/d101"; then
    echo "    expected a failure" >&2
    return 1
  fi
  check "lr.js back to the previous bytes" cmp -s <(alias_body lr.js) "$TMP/lr.js.seed"
  check "lr.min.js still 1.0.0" test "$(alias_version lr.min.js)" = 1.0.0
  check "rollback logged" grep -q 'rolled back web/v1/lr.js' "$TMP/out"
}

# lr.js is advanced, then reading lr.min.js hits an unexpected storage error (the script dies).
# The EXIT trap must still roll lr.js back, so the pair is never split by this run.
test_rollback_on_unexpected_read_error() {
  seed_aliases 1.0.0
  az_blob download --name web/v1/lr.js --file "$TMP/lr.js.seed" --overwrite --no-progress -o none
  # shellcheck disable=SC2016 # $1 is for the hook script, not this shell
  printf '#!/usr/bin/env bash\n[[ "$1" != web/v1/lr.min.js ]]\n' > "$TMP/hook"
  chmod +x "$TMP/hook"
  export AZ_CDN_TEST_READ_HOOK="$TMP/hook"
  make_dist "$TMP/d101" 1.0.1
  if publish alias 1.0.1 "$TMP/d101"; then
    echo "    expected a failure" >&2
    return 1
  fi
  check "lr.js back to the previous bytes" cmp -s <(alias_body lr.js) "$TMP/lr.js.seed"
  check "lr.min.js still 1.0.0" test "$(alias_version lr.min.js)" = 1.0.0
  check "early stop logged" grep -q 'stopped early' "$TMP/out"
  check "rollback logged" grep -q 'rolled back web/v1/lr.js' "$TMP/out"
}

# After we advance lr.js, another run writes 2.0.0 to it, then our lr.min.js write fails. The
# rollback must not put 1.0.0 back over 2.0.0.
test_rollback_keeps_newer_write() {
  seed_aliases 1.0.0
  make_dist "$TMP/d200" 2.0.0
  cat > "$TMP/hook" <<EOF
#!/usr/bin/env bash
if [[ "\$2" == web/v1/lr.min.js ]]; then
  az storage blob upload --name web/v1/lr.js --file "$TMP/d200/lr.js" --overwrite --no-progress -o none \
    --connection-string "\$AZURE_STORAGE_CONNECTION_STRING" --container-name "\$AZ_CONTAINER" --only-show-errors
  exit 1
fi
EOF
  chmod +x "$TMP/hook"
  export AZ_CDN_TEST_HOOK="$TMP/hook"
  make_dist "$TMP/d101" 1.0.1
  if publish alias 1.0.1 "$TMP/d101"; then
    echo "    expected a failure" >&2
    return 1
  fi
  check "lr.js keeps the newer 2.0.0" test "$(alias_version lr.js)" = 2.0.0
  check "lr.min.js still 1.0.0" test "$(alias_version lr.min.js)" = 1.0.0
  check "warning logged" grep -q 'keeping that newer write' "$TMP/out"
}

# The first alias did not exist before this run: the rollback deletes it (If-Match our write).
test_rollback_deletes_new_alias() {
  cat > "$TMP/hook" <<'EOF'
#!/usr/bin/env bash
[[ "$2" != web/v1/lr.min.js ]]
EOF
  chmod +x "$TMP/hook"
  export AZ_CDN_TEST_HOOK="$TMP/hook"
  make_dist "$TMP/d101" 1.0.1
  if publish alias 1.0.1 "$TMP/d101"; then
    echo "    expected a failure" >&2
    return 1
  fi
  check "lr.js removed again" test "$(az_blob exists --name web/v1/lr.js --query exists -o tsv)" = false
}

# --- versioned -----------------------------------------------------------------------------

test_versioned_write_once() {
  make_dist "$TMP/d101" 1.0.1
  publish versioned 1.0.1 "$TMP/d101"
  check "lr.js uploaded" cmp -s <(az_blob download --name web/v1.0.1/lr.js --file "$TMP/v" --overwrite --no-progress -o none && cat "$TMP/v") "$TMP/d101/lr.js"
  check "immutable cache-control" test "$(az_blob show --name web/v1.0.1/lr.min.js --query properties.contentSettings.cacheControl -o tsv)" = "public,max-age=31536000,immutable"

  publish versioned 1.0.1 "$TMP/d101"
  check "same bytes accepted" grep -q 'already contains the expected artifact' "$TMP/out"

  local before
  before="$(etag_of web/v1.0.1/lr.js)"
  make_dist "$TMP/d101b" 1.0.1 other
  if publish versioned 1.0.1 "$TMP/d101b"; then
    echo "    expected different bytes to be refused" >&2
    return 1
  fi
  check "refusal logged" grep -q 'Refusing to overwrite immutable artifact' "$TMP/out"
  check "blob unchanged" test "$(etag_of web/v1.0.1/lr.js)" = "$before"
}

test_rejects_dist_of_another_version() {
  make_dist "$TMP/d100" 1.0.0
  if publish alias 1.0.1 "$TMP/d100"; then
    echo "    expected a failure" >&2
    return 1
  fi
  check "nothing written" test "$(az_blob exists --name web/v1/lr.js --query exists -o tsv)" = false
}

TESTS=(
  test_fresh_create
  test_normal_advance
  test_older_retry_skips
  test_same_version_same_bytes_noop
  test_same_version_different_bytes_fails
  test_unreadable_current_version_fails
  test_concurrent_newer_writer_kept
  test_rollback_restores_first_alias
  test_rollback_on_unexpected_read_error
  test_rollback_keeps_newer_write
  test_rollback_deletes_new_alias
  test_versioned_write_once
  test_rejects_dist_of_another_version
)

# ONLY="test_a test_b" runs a subset.
[[ -z "${ONLY:-}" ]] || read -r -a TESTS <<< "$ONLY"
for t in "${TESTS[@]}"; do
  run_test "$t"
done

echo
echo "$PASS passed, $FAIL failed"
if [[ $FAIL -gt 0 ]]; then
  printf '  %s\n' "${FAILED[@]}"
  exit 1
fi
