#!/usr/bin/env bash
# Publishes a Web SDK release to Azure Blob, served by Front Door at cdn.linkrunner.io (LIN-5772).
# Called by .github/workflows/deploy-cdn.yml (job deploy-azure). Tests: test/azure-cdn/.
#
#   azure-cdn-publish.sh versioned <version> <dist-dir>
#       Write-once upload of web/v<version>/lr.js and lr.min.js. An existing blob with the same
#       bytes only gets its headers re-set; different bytes are refused.
#   azure-cdn-publish.sh alias <version> <dist-dir>
#       Moves web/v1/lr.js and web/v1/lr.min.js to <version>, never backward:
#       - The current alias's SDK version is read from its bytes (the _version the build embeds).
#         A newer alias is left alone (a retried older run is a no-op). The same version with the
#         same bytes is a no-op; the same version with different bytes is an error.
#       - Every write is conditional on the ETag that was read (If-Match, or If-None-Match: * when
#         the alias does not exist yet). If another run wrote in between, the alias is read again
#         and the decision is made again.
#       - If the second alias fails after the first was written, the first goes back to the bytes
#         it had, but only If-Match the ETag our own write returned. If someone wrote after us,
#         their (newer) write is kept.
#
# Environment:
#   AZ_CONTAINER                     container (lr-prod-cdn-linkrunner-io)
#   AZ_ACCOUNT                       storage account (lrprodpublic), signed in with az login (Entra)
#   AZURE_STORAGE_CONNECTION_STRING  used instead of Entra when set (tests against Azurite)
#   AZ_CDN_TEST_READ_HOOK            tests only: run as `$AZ_CDN_TEST_READ_HOOK <blob>` before each
#                                    read; a non-zero exit counts as a storage error on that read
#   AZ_CDN_TEST_HOOK                 tests only: run as `$AZ_CDN_TEST_HOOK before_write <blob>`
#                                    before each write; a non-zero exit counts as a failed write
set -Eeuo pipefail

die() {
  echo "::error::$*" >&2
  exit 1
}

usage() {
  echo "usage: $0 versioned|alias <version> <dist-dir>" >&2
  exit 2
}

[[ $# -eq 3 ]] || usage
CMD="$1"
VERSION="$2"
DIST="$3"
[[ "$CMD" == versioned || "$CMD" == alias ]] || usage
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must be x.y.z, got '$VERSION'"
: "${AZ_CONTAINER:?AZ_CONTAINER is required}"

if [[ -n "${AZURE_STORAGE_CONNECTION_STRING:-}" ]]; then
  AUTH=(--connection-string "$AZURE_STORAGE_CONNECTION_STRING")
else
  : "${AZ_ACCOUNT:?AZ_ACCOUNT is required}"
  AUTH=(--auth-mode login --account-name "$AZ_ACCOUNT")
fi

MAX_ATTEMPTS=5
FILES=(lr.js lr.min.js)
CONTENT_TYPE="application/javascript"
CACHE_IMMUTABLE="public,max-age=31536000,immutable"
CACHE_ALIAS="public,max-age=0,must-revalidate"

WORK="$(mktemp -d)"
# alias mode: any exit before both aliases are verified (including die on an unexpected storage
# error) first rolls back our own writes, so lr.js and lr.min.js are never left on different
# versions by this run. The rollback runs in a subshell so a die inside it cannot skip the cleanup.
ALIAS_STATE=idle # idle | writing | complete | rolled-back
on_exit() {
  local rc=$?
  if [[ "$ALIAS_STATE" == writing ]]; then
    echo "::error::alias publish stopped early (exit $rc); rolling back our writes" >&2
    (rollback_aliases) || true
    rc=1
  fi
  rm -rf "$WORK"
  exit "$rc"
}
trap on_exit EXIT
ERR="$WORK/stderr"

blob() {
  az storage blob "$@" "${AUTH[@]}" --container-name "$AZ_CONTAINER" --only-show-errors
}

sha() {
  sha256sum "$1" | cut -d' ' -f1
}

# The SDK version embedded in a built lr.js / lr.min.js, or "" if there is none.
sdk_version() {
  { grep -oE "_version[[:space:]]*=[[:space:]]*[\"'][^\"']+[\"']" "$1" || true; } |
    head -n1 | sed -E "s/.*[\"']([^\"']+)[\"']$/\1/"
}

# True if version $1 is strictly newer than $2.
newer_than() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

condition_failed() {
  grep -qE 'ConditionNotMet|BlobAlreadyExists' "$ERR"
}

run_hook() {
  [[ -z "${AZ_CDN_TEST_HOOK:-}" ]] || "$AZ_CDN_TEST_HOOK" "$@"
}

# read_blob <name> <out-file>: sets READ_ETAG and writes the bytes of exactly that ETag.
# Returns 0 found, 1 not found, 2 changed while reading (read again). Any other error exits.
read_blob() {
  local name="$1" out="$2"
  if [[ -n "${AZ_CDN_TEST_READ_HOOK:-}" ]] && ! "$AZ_CDN_TEST_READ_HOOK" "$name"; then
    die "could not read $name (test hook)"
  fi
  if READ_ETAG="$(blob show --name "$name" --query properties.etag -o tsv 2>"$ERR")"; then
    [[ -n "$READ_ETAG" ]] || die "no ETag for $name"
    if blob download --name "$name" --file "$out" --if-match "$READ_ETAG" --overwrite --no-progress -o none 2>"$ERR"; then
      return 0
    fi
    condition_failed && return 2
    cat "$ERR" >&2
    die "could not download $name"
  fi
  grep -q BlobNotFound "$ERR" && return 1
  cat "$ERR" >&2
  die "could not read $name"
}

# put <source> <name> <cache-control> <condition...>: sets PUT_ETAG to the ETag of our write.
# Returns 0 written, 2 the condition failed (someone else wrote), 1 any other error.
put() {
  local src="$1" name="$2" cache="$3"
  shift 3
  if PUT_ETAG="$(blob upload --name "$name" --file "$src" --overwrite \
    --content-type "$CONTENT_TYPE" --content-cache-control "$cache" "$@" \
    --no-progress --query etag -o tsv 2>"$ERR")"; then
    return 0
  fi
  condition_failed && return 2
  cat "$ERR" >&2
  return 1
}

for file in "${FILES[@]}"; do
  [[ -f "$DIST/$file" ]] || die "$DIST/$file is missing"
  [[ "$(sdk_version "$DIST/$file")" == "$VERSION" ]] || die "$DIST/$file does not contain SDK $VERSION"
done

publish_versioned() {
  local file name src expected attempt rc published
  for file in "${FILES[@]}"; do
    name="web/v${VERSION}/${file}"
    src="$DIST/$file"
    expected="$(sha "$src")"
    published=false
    for ((attempt = 1; attempt <= MAX_ATTEMPTS; attempt++)); do
      rc=0
      read_blob "$name" "$WORK/existing" || rc=$?
      if [[ $rc -eq 2 ]]; then
        continue
      elif [[ $rc -eq 0 ]]; then
        [[ "$(sha "$WORK/existing")" == "$expected" ]] || die "Refusing to overwrite immutable artifact $name"
        if blob update --name "$name" --content-type "$CONTENT_TYPE" \
          --content-cache-control "$CACHE_IMMUTABLE" --if-match "$READ_ETAG" -o none 2>"$ERR"; then
          echo "$name already contains the expected artifact; headers re-set"
          published=true
          break
        fi
        condition_failed && continue
        cat "$ERR" >&2
        die "could not update $name"
      fi
      run_hook before_write "$name" || die "write of $name failed (test hook)"
      rc=0
      put "$src" "$name" "$CACHE_IMMUTABLE" --if-none-match '*' || rc=$?
      if [[ $rc -eq 0 ]]; then
        echo "uploaded $name"
        published=true
        break
      fi
      [[ $rc -eq 2 ]] || die "could not upload $name"
    done
    [[ "$published" == true ]] || die "$name kept changing; gave up after $MAX_ATTEMPTS attempts"

    read_blob "$name" "$WORK/check" || die "$name is missing after upload"
    [[ "$(sha "$WORK/check")" == "$expected" ]] || die "$name does not hold the expected bytes"
  done
}

declare -A WROTE_ETAG=() HAD_PREVIOUS=()

# advance_alias <file>: returns 0 when the alias is at our version or newer, 1 on failure.
advance_alias() {
  local file="$1" name="web/v1/$1" src="$DIST/$1"
  local ours current attempt rc
  local previous="$WORK/$file.previous"
  local -a condition
  ours="$(sha "$src")"
  for ((attempt = 1; attempt <= MAX_ATTEMPTS; attempt++)); do
    current=""
    rc=0
    read_blob "$name" "$previous" || rc=$?
    if [[ $rc -eq 2 ]]; then
      echo "$name changed while reading; reading again"
      continue
    elif [[ $rc -eq 0 ]]; then
      current="$(sdk_version "$previous")"
      if [[ ! "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "::error::cannot read the SDK version of the current $name; refusing to guess" >&2
        return 1
      fi
      if [[ "$current" == "$VERSION" ]]; then
        if [[ "$(sha "$previous")" == "$ours" ]]; then
          echo "$name is already at $VERSION"
          return 0
        fi
        echo "::error::$name is at $VERSION but holds different bytes; inspect it before retrying" >&2
        return 1
      fi
      if newer_than "$current" "$VERSION"; then
        echo "::notice::$name is at newer $current; leaving it (this run publishes $VERSION)"
        return 0
      fi
      condition=(--if-match "$READ_ETAG")
      HAD_PREVIOUS[$file]=true
    else
      condition=(--if-none-match '*')
      HAD_PREVIOUS[$file]=false
    fi

    if ! run_hook before_write "$name"; then
      echo "::error::write of $name failed (test hook)" >&2
      return 1
    fi
    rc=0
    put "$src" "$name" "$CACHE_ALIAS" "${condition[@]}" || rc=$?
    if [[ $rc -eq 0 ]]; then
      WROTE_ETAG[$file]="$PUT_ETAG"
      echo "$name advanced to $VERSION${current:+ from $current}"
      return 0
    elif [[ $rc -eq 2 ]]; then
      echo "$name changed since it was read; reading again"
      continue
    fi
    echo "::error::could not write $name" >&2
    return 1
  done
  echo "::error::$name kept changing; gave up after $MAX_ATTEMPTS attempts" >&2
  return 1
}

# The alias must now be at our version (same bytes) or newer.
verify_alias() {
  local file="$1" name="web/v1/$1" current
  if ! read_blob "$name" "$WORK/$file.now"; then
    echo "::error::$name is missing after the update" >&2
    return 1
  fi
  current="$(sdk_version "$WORK/$file.now")"
  if [[ "$current" == "$VERSION" ]]; then
    [[ "$(sha "$WORK/$file.now")" == "$(sha "$DIST/$file")" ]] && return 0
    echo "::error::$name is at $VERSION but does not hold this build's bytes" >&2
    return 1
  fi
  [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && newer_than "$current" "$VERSION" && return 0
  echo "::error::$name is at '$current', older than $VERSION" >&2
  return 1
}

# Undo only our own writes, and only while they are still the current blob.
rollback_aliases() {
  local file name etag incomplete=false rc
  for file in lr.min.js lr.js; do
    etag="${WROTE_ETAG[$file]:-}"
    [[ -n "$etag" ]] || continue
    name="web/v1/$file"
    rc=0
    if [[ "${HAD_PREVIOUS[$file]}" == true ]]; then
      put "$WORK/$file.previous" "$name" "$CACHE_ALIAS" --if-match "$etag" || rc=$?
    else
      blob delete --name "$name" --if-match "$etag" 2>"$ERR" || { condition_failed && rc=2 || rc=1; }
    fi
    case $rc in
      0) echo "rolled back $name" ;;
      2) echo "::warning::$name changed after our write; keeping that newer write" ;;
      *)
        cat "$ERR" >&2
        incomplete=true
        ;;
    esac
  done
  if [[ "$incomplete" == true ]]; then
    echo "::error::Azure v1 alias rollback was incomplete; inspect both blobs before retrying" >&2
  fi
}

publish_alias() {
  ALIAS_STATE=writing
  if advance_alias lr.js && advance_alias lr.min.js && verify_alias lr.js && verify_alias lr.min.js; then
    ALIAS_STATE=complete
    return 0
  fi
  ALIAS_STATE=rolled-back
  rollback_aliases
  exit 1
}

case "$CMD" in
  versioned) publish_versioned ;;
  alias) publish_alias ;;
esac
